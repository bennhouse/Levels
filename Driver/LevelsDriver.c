// LevelsDriver: an Audio Server plug-in with one device, "Levels".
//
// What apps play to the device comes back on the device's input, a few frames later: Levels reads
// it there, processes it, and plays it on the real output device. Compared with a process tap
// (which macOS hands over about 22 ms late), the trip through this device costs about two IO
// buffers.
//
// The device's clock follows the real output device: Levels measures that device's rate and sets
// it in the custom property 'lvrt' (frames per second, a CFNumber), with a small correction that
// keeps its own buffer between the two at a steady level. Without it the two clocks would drift
// apart by a few frames a second.
//
// Each app's volume is applied here, before the mix: Levels sets 'lvgn', a dictionary from process
// id (a string) to gain. The device's volume and mute controls (the volume keys, when it is the
// system output) apply no gain here: Levels carries them to the real device, so the volume stays
// where the user left it whichever way the sound goes.
//
// The device exists only while Levels runs: Levels publishes it by setting the plug-in's 'lvon' to
// its process id, and it goes away when Levels sets 0 or, within a second or two, when that
// process no longer exists (a crash). macOS then moves the sound to
// another device, and nothing is left playing into a device nobody reads.
//
// Written from the AudioServerPlugIn.h interface. Objects: the plug-in (1), the device (2), its
// input stream (3) and output stream (4), its volume (5) and mute (6) controls.

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <string.h>
#include <math.h>
#include <dispatch/dispatch.h>
#include <signal.h>
#include <errno.h>

#define kPlugIn         kAudioObjectPlugInObject
#define kDevice         2
#define kStreamIn       3
#define kStreamOut      4
#define kVolume         5
#define kMute           6

#define kDeviceUID      "local.levels.driver.device"
#define kModelUID       "local.levels.driver.model"
#define kChannels       2
#define kRingFrames     16384   // also the zero time stamp period (at least 10923)
#define kRateSelector   'lvrt'
#define kDiagSelector   'lvdg'   // IO counters, for tests
#define kGainSelector   'lvgn'   // per-process gains
#define kPublishSelector 'lvon'  // on the plug-in: the process id of Levels, 0 to remove the device
#define kMaxClients     128
#define kMinDB          (-96.0f)

// Bluetooth headsets drop to 16 or 24 kHz while their microphone is in use.
static const Float64 kRates[] = { 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000, 176400, 192000 };
#define kRateCount (sizeof(kRates) / sizeof(kRates[0]))

// MARK: State

static AudioServerPlugInHostRef gHost = NULL;
static _Atomic UInt32 gRefCount = 0;

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;   // everything below, and the ring
static Float64 gRate = 48000;           // nominal rate
static Float64 gPendingRate = 48000;    // waiting for a configuration change
static Float64 gClockRate = 48000;      // the rate the clock runs at: the real device's, as Levels measured it
static UInt32  gIORunning = 0;
static Float64 gTicksPerFrame = 0;
static Float64 gHostTicksPerSecond = 0;
// The clock: zero time stamps every kRingFrames frames from an anchor.
static UInt64  gAnchorHost = 0;
static Float64 gAnchorSample = 0;
static UInt64  gStampCount = 0;
static UInt64  gSeed = 1;
// The loopback ring, indexed by sample time.
static Float32 gRing[kRingFrames * kChannels];
static Float64 gWriteEnd = 0;           // end of the last write (sample time)
static Boolean gWritten = false;
// Published (see above), and by whom.
static Boolean gPublished = false;
static pid_t   gOwner = 0;
// Volume (0…1, the slider's position) and mute, for Levels to carry to the real device.
static Float32 gVolume = 1;
static UInt32  gMuted = 0;
// Clients (an app's connection to the device), with the gain applied to each last.
typedef struct { Boolean used; UInt32 client; pid_t pid; Float32 gain; } Client;
static Client  gClients[kMaxClients];
// Gains by process, as Levels set them.
typedef struct { pid_t pid; Float32 gain; } ProcessGain;
static ProcessGain gGains[kMaxClients];
static UInt32  gGainCount = 0;
// Diagnostics.
static UInt64  gClientAdds = 0, gClientRemoves = 0;
static UInt64  gWrites = 0, gReads = 0, gOtherOps = 0;
static Float64 gLastWriteStart = 0, gLastReadStart = 0;
static Float32 gWritePeak = 0, gReadPeak = 0;

// MARK: Helpers

static void UpdateTicks(void) {
    gTicksPerFrame = gHostTicksPerSecond / gClockRate;
}

static void ZeroRing(Float64 from, Float64 to) {
    if (to - from > kRingFrames) from = to - kRingFrames;
    for (SInt64 f = (SInt64)from; f < (SInt64)to; f++) {
        UInt64 i = ((UInt64)f % kRingFrames) * kChannels;
        for (UInt32 c = 0; c < kChannels; c++) gRing[i + c] = 0;
    }
}

static AudioStreamBasicDescription Format(Float64 rate) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 4 * kChannels;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = 4 * kChannels;
    f.mChannelsPerFrame = kChannels;
    f.mBitsPerChannel = 32;
    return f;
}

// The volume slider is cubic in amplitude: half way is -18 dB.
static Float32 VolumeToDB(Float32 v) {
    if (v <= 0) return kMinDB;
    Float32 db = 60.0f * log10f(v);
    return db < kMinDB ? kMinDB : (db > 0 ? 0 : db);
}

static Float32 DBToVolume(Float32 db) {
    if (db <= kMinDB) return 0;
    if (db >= 0) return 1;
    return powf(10.0f, db / 60.0f);
}

static Float32 ProcessGainFor(pid_t pid) {
    for (UInt32 i = 0; i < gGainCount; i++) if (gGains[i].pid == pid) return gGains[i].gain;
    return 1;
}

// Applies a gain that moves from `from` to `to` across the buffer, so changes never click.
static void Ramp(Float32 *buffer, UInt32 frames, Float32 from, Float32 to) {
    if (from == 1 && to == 1) return;
    Float32 step = frames ? (to - from) / (Float32)frames : 0;
    Float32 g = from;
    for (UInt32 f = 0; f < frames; f++) {
        g += step;
        for (UInt32 c = 0; c < kChannels; c++) buffer[f * kChannels + c] *= g;
    }
}

static void Notify(AudioObjectID object, AudioObjectPropertySelector s1, AudioObjectPropertySelector s2) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        AudioObjectPropertyAddress a[2] = {
            { s1, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            { s2, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        };
        if (gHost) gHost->PropertiesChanged(gHost, object, s2 ? 2 : 1, a);
    });
}

static void NotifyDeviceList(void) {
    Notify(kPlugIn, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyOwnedObjects);
}

static void Unpublish(pid_t owner) {
    os_unfair_lock_lock(&gLock);
    Boolean remove = gPublished && gOwner == owner;
    if (remove) { gPublished = false; gOwner = 0; gGainCount = 0; }
    os_unfair_lock_unlock(&gLock);
    if (remove) NotifyDeviceList();
}

// Every second while published: is Levels still there?
static dispatch_source_t gWatch = NULL;
static int gWatchErrno = 0;   // what the last check answered, for tests
static void WatchOwner(void) {
    if (gWatch) return;
    gWatch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(gWatch, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(gWatch, ^{
        os_unfair_lock_lock(&gLock);
        pid_t owner = gPublished ? gOwner : 0;
        os_unfair_lock_unlock(&gLock);
        // Only "no such process" counts: a sandbox may refuse the question for a live one.
        if (!owner) return;
        int err = kill(owner, 0) == -1 ? errno : 0;
        gWatchErrno = err;
        if (err == ESRCH) Unpublish(owner);
    });
    dispatch_resume(gWatch);
}

#define NEED(size) do { if (inDataSize < (size)) return kAudioHardwareBadPropertySizeError; } while (0)
#define RETURN_VALUE(type, value) do { NEED(sizeof(type)); *(type *)outData = (value); *outDataSize = sizeof(type); return 0; } while (0)
#define RETURN_STRING(s) do { NEED(sizeof(CFStringRef)); *(CFStringRef *)outData = CFSTR(s); *outDataSize = sizeof(CFStringRef); return 0; } while (0)

// MARK: COM

static HRESULT QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG AddRef(void *inDriver);
static ULONG Release(void *inDriver);
static OSStatus Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus CreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo *, AudioObjectID *);
static OSStatus DestroyDevice(AudioServerPlugInDriverRef, AudioObjectID);
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
static Boolean HasProperty(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *);
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, Boolean *);
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
static OSStatus GetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, UInt32 *, void *);
static OSStatus SetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
static OSStatus StartIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus StopIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64 *, UInt64 *, UInt64 *);
static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, Boolean *, Boolean *);
static OSStatus BeginIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);
static OSStatus DoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *, void *, void *);
static OSStatus EndIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, AddDeviceClient,
    RemoveDeviceClient, PerformDeviceConfigurationChange, AbortDeviceConfigurationChange, HasProperty,
    IsPropertySettable, GetPropertyDataSize, GetPropertyData, SetPropertyData, StartIO, StopIO,
    GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriver = &gInterfacePtr;

void *LevelsDriver_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID);
void *LevelsDriver_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID) {
    (void)allocator;
    if (!CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriver;
}

static HRESULT QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != gDriver || !outInterface) return kAudioHardwareIllegalOperationError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gRefCount, 1);
        *outInterface = gDriver;
        result = 0;
    }
    CFRelease(requested);
    return result;
}

static ULONG AddRef(void *inDriver) {
    if (inDriver != gDriver) return 0;
    return atomic_fetch_add(&gRefCount, 1) + 1;
}

static ULONG Release(void *inDriver) {
    if (inDriver != gDriver) return 0;
    UInt32 n = atomic_load(&gRefCount);
    if (n > 0) n = atomic_fetch_sub(&gRefCount, 1) - 1;
    return n;
}

static OSStatus Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriver) return kAudioHardwareBadObjectError;
    gHost = inHost;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    gHostTicksPerSecond = 1e9 * (Float64)tb.denom / (Float64)tb.numer;
    // The last nominal rate, kept across restarts.
    CFPropertyListRef stored = NULL;
    if (gHost->CopyFromStorage(gHost, CFSTR("rate"), &stored) == 0 && stored) {
        Float64 r = 0;
        if (CFGetTypeID(stored) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)stored, kCFNumberFloat64Type, &r);
        for (UInt32 i = 0; i < kRateCount; i++) if (kRates[i] == r) { gRate = gPendingRate = gClockRate = r; }
        CFRelease(stored);
    }
    UpdateTicks();
    return 0;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *c, AudioObjectID *o) {
    (void)d; (void)desc; (void)c; (void)o;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) {
    (void)d; (void)id;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) {
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    if (!c) return 0;
    os_unfair_lock_lock(&gLock);
    for (UInt32 i = 0; i < kMaxClients; i++) {
        if (!gClients[i].used) {
            gClients[i] = (Client){ true, c->mClientID, c->mProcessID, ProcessGainFor(c->mProcessID) };
            break;
        }
    }
    gClientAdds++;
    os_unfair_lock_unlock(&gLock);
    return 0;
}

static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) {
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    if (!c) return 0;
    os_unfair_lock_lock(&gLock);
    for (UInt32 i = 0; i < kMaxClients; i++) if (gClients[i].used && gClients[i].client == c->mClientID) gClients[i].used = false;
    gClientRemoves++;
    os_unfair_lock_unlock(&gLock);
    return 0;
}

static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 action, void *info) {
    (void)action; (void)info;
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    gRate = gPendingRate;
    gClockRate = gRate;
    UpdateTicks();
    os_unfair_lock_unlock(&gLock);
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberFloat64Type, &gRate);
    gHost->WriteToStorage(gHost, CFSTR("rate"), n);
    CFRelease(n);
    return 0;
}

static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 action, void *info) {
    (void)action; (void)info;
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    gPendingRate = gRate;
    os_unfair_lock_unlock(&gLock);
    return 0;
}

// MARK: Properties

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a) {
    UInt32 size = 0;
    return d == gDriver && a && GetPropertyDataSize(d, id, pid, a, 0, NULL, &size) == 0;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (d != gDriver || !a || !out) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus err = GetPropertyDataSize(d, id, pid, a, 0, NULL, &size);
    if (err) return err;
    *out = false;
    if (id == kDevice && (a->mSelector == kAudioDevicePropertyNominalSampleRate || a->mSelector == kRateSelector ||
                          a->mSelector == kGainSelector)) *out = true;
    if (id == kPlugIn && a->mSelector == kPublishSelector) *out = true;
    if (id == kVolume && (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue)) *out = true;
    if (id == kMute && a->mSelector == kAudioBooleanControlPropertyValue) *out = true;
    if ((id == kStreamIn || id == kStreamOut) && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) *out = true;
    return 0;
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a,
                                    UInt32 qs, const void *q, UInt32 *out) {
    // Sizes come from GetPropertyData itself, into a scratch buffer large enough for any of them.
    UInt8 scratch[4096];
    UInt32 size = 0;
    OSStatus err = GetPropertyData(d, id, pid, a, qs, q, sizeof(scratch), &size, scratch);
    if (err) return err;
    // CFStrings returned into the scratch buffer are constants: nothing to release, except the
    // clock rate, which is created.
    if ((id == kDevice && (a->mSelector == kRateSelector || a->mSelector == kDiagSelector || a->mSelector == kGainSelector)) ||
        (id == kPlugIn && a->mSelector == kPublishSelector)) CFRelease(*(CFTypeRef *)scratch);
    *out = size;
    return 0;
}

static OSStatus StreamProperty(AudioObjectID id, const AudioObjectPropertyAddress *a, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kDevice);
        case kAudioObjectPropertyOwnedObjects: *outDataSize = 0; return 0;
        case kAudioStreamPropertyIsActive: RETURN_VALUE(UInt32, 1);
        case kAudioStreamPropertyDirection: RETURN_VALUE(UInt32, id == kStreamIn ? 1 : 0);
        case kAudioStreamPropertyTerminalType:
            RETURN_VALUE(UInt32, id == kStreamIn ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: RETURN_VALUE(UInt32, 1);
        case kAudioStreamPropertyLatency: RETURN_VALUE(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            os_unfair_lock_lock(&gLock);
            Float64 rate = gRate;
            os_unfair_lock_unlock(&gLock);
            RETURN_VALUE(AudioStreamBasicDescription, Format(rate));
        }
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            UInt32 n = (UInt32)kRateCount;
            if (inDataSize / sizeof(AudioStreamRangedDescription) < n) n = inDataSize / sizeof(AudioStreamRangedDescription);
            AudioStreamRangedDescription *list = outData;
            for (UInt32 i = 0; i < n; i++) {
                list[i].mFormat = Format(kRates[i]);
                list[i].mSampleRateRange.mMinimum = kRates[i];
                list[i].mSampleRateRange.mMaximum = kRates[i];
            }
            *outDataSize = n * sizeof(AudioStreamRangedDescription);
            return 0;
        }
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus DeviceProperty(const AudioObjectPropertyAddress *a, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    Boolean input = a->mScope == kAudioObjectPropertyScopeInput;
    Boolean output = a->mScope == kAudioObjectPropertyScopeOutput;
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kPlugIn);
        case kAudioObjectPropertyName: RETURN_STRING("Levels");
        case kAudioObjectPropertyManufacturer: RETURN_STRING("Levels");
        case kAudioDevicePropertyDeviceUID: RETURN_STRING(kDeviceUID);
        case kAudioDevicePropertyModelUID: RETURN_STRING(kModelUID);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            AudioObjectID ids[4];
            UInt32 n = 0;
            if (!output) ids[n++] = kStreamIn;
            if (!input) ids[n++] = kStreamOut;
            if (a->mSelector == kAudioObjectPropertyOwnedObjects && !input) { ids[n++] = kVolume; ids[n++] = kMute; }
            if (inDataSize / sizeof(AudioObjectID) < n) n = inDataSize / sizeof(AudioObjectID);
            memcpy(outData, ids, n * sizeof(AudioObjectID));
            *outDataSize = n * sizeof(AudioObjectID);
            return 0;
        }
        case kAudioObjectPropertyControlList: {
            AudioObjectID ids[2] = { kVolume, kMute };
            UInt32 n = inDataSize / sizeof(AudioObjectID) < 2 ? inDataSize / sizeof(AudioObjectID) : 2;
            memcpy(outData, ids, n * sizeof(AudioObjectID));
            *outDataSize = n * sizeof(AudioObjectID);
            return 0;
        }
        case kAudioDevicePropertyTransportType: RETURN_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: RETURN_VALUE(AudioObjectID, kDevice);
        case kAudioDevicePropertyClockDomain: RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive: RETURN_VALUE(UInt32, gPublished);
        case kAudioDevicePropertyDeviceIsRunning: {
            os_unfair_lock_lock(&gLock);
            UInt32 running = gIORunning > 0;
            os_unfair_lock_unlock(&gLock);
            RETURN_VALUE(UInt32, running);
        }
        // An output only: its input is for Levels, never a microphone to pick.
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: RETURN_VALUE(UInt32, !input);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RETURN_VALUE(UInt32, !input);
        case kAudioDevicePropertyLatency: RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertySafetyOffset: RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertyNominalSampleRate: {
            os_unfair_lock_lock(&gLock);
            Float64 rate = gRate;
            os_unfair_lock_unlock(&gLock);
            RETURN_VALUE(Float64, rate);
        }
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            UInt32 n = (UInt32)kRateCount;
            if (inDataSize / sizeof(AudioValueRange) < n) n = inDataSize / sizeof(AudioValueRange);
            AudioValueRange *list = outData;
            for (UInt32 i = 0; i < n; i++) list[i].mMinimum = list[i].mMaximum = kRates[i];
            *outDataSize = n * sizeof(AudioValueRange);
            return 0;
        }
        case kAudioDevicePropertyIsHidden: RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            NEED(2 * sizeof(UInt32));
            ((UInt32 *)outData)[0] = 1;
            ((UInt32 *)outData)[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return 0;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 size = offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription);
            NEED(size);
            AudioChannelLayout *layout = outData;
            memset(layout, 0, size);
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout->mNumberChannelDescriptions = kChannels;
            layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
            layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            *outDataSize = size;
            return 0;
        }
        case kAudioDevicePropertyZeroTimeStampPeriod: RETURN_VALUE(UInt32, kRingFrames);
        case kAudioDevicePropertyClockIsStable: RETURN_VALUE(UInt32, 1);
        case kAudioObjectPropertyCustomPropertyInfoList: {
            NEED(sizeof(AudioServerPlugInCustomPropertyInfo));
            AudioServerPlugInCustomPropertyInfo *info = outData;
            UInt32 n = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
            if (n > 3) n = 3;
            AudioObjectPropertySelector selectors[3] = { kRateSelector, kDiagSelector, kGainSelector };
            for (UInt32 i = 0; i < n; i++) {
                info[i].mSelector = selectors[i];
                info[i].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
                info[i].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            }
            *outDataSize = n * sizeof(AudioServerPlugInCustomPropertyInfo);
            return 0;
        }
        case kRateSelector: {
            NEED(sizeof(CFPropertyListRef));
            os_unfair_lock_lock(&gLock);
            Float64 rate = gClockRate;
            os_unfair_lock_unlock(&gLock);
            *(CFPropertyListRef *)outData = CFNumberCreate(NULL, kCFNumberFloat64Type, &rate);
            *outDataSize = sizeof(CFPropertyListRef);
            return 0;
        }
        case kDiagSelector: {
            NEED(sizeof(CFPropertyListRef));
            os_unfair_lock_lock(&gLock);
            UInt32 clients = 0;
            for (UInt32 i = 0; i < kMaxClients; i++) if (gClients[i].used) clients++;
            Float64 values[] = { (Float64)gWrites, (Float64)gReads, (Float64)gOtherOps, gLastWriteStart, gLastReadStart,
                                 gWriteEnd, gWritePeak, gReadPeak, (Float64)gIORunning, (Float64)clients,
                                 (Float64)gClientAdds, (Float64)gClientRemoves, (Float64)gOwner, (Float64)gGainCount, (Float64)gWatchErrno };
            gWritePeak = gReadPeak = 0;
            os_unfair_lock_unlock(&gLock);
            CFStringRef keys[] = { CFSTR("writes"), CFSTR("reads"), CFSTR("other"), CFSTR("lastWrite"), CFSTR("lastRead"),
                                   CFSTR("writeEnd"), CFSTR("writePeak"), CFSTR("readPeak"), CFSTR("running"), CFSTR("clients"),
                                   CFSTR("clientAdds"), CFSTR("clientRemoves"), CFSTR("owner"), CFSTR("gains"), CFSTR("watchErrno") };
            enum { kDiagCount = sizeof(values) / sizeof(values[0]) };
            CFNumberRef numbers[kDiagCount];
            for (int i = 0; i < kDiagCount; i++) numbers[i] = CFNumberCreate(NULL, kCFNumberFloat64Type, &values[i]);
            *(CFPropertyListRef *)outData = CFDictionaryCreate(NULL, (const void **)keys, (const void **)numbers, kDiagCount,
                                                               &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            for (int i = 0; i < kDiagCount; i++) CFRelease(numbers[i]);
            *outDataSize = sizeof(CFPropertyListRef);
            return 0;
        }
        case kGainSelector: {
            NEED(sizeof(CFPropertyListRef));
            CFMutableDictionaryRef dict = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            os_unfair_lock_lock(&gLock);
            for (UInt32 i = 0; i < gGainCount; i++) {
                CFStringRef key = CFStringCreateWithFormat(NULL, NULL, CFSTR("%d"), gGains[i].pid);
                CFNumberRef value = CFNumberCreate(NULL, kCFNumberFloat32Type, &gGains[i].gain);
                CFDictionarySetValue(dict, key, value);
                CFRelease(key);
                CFRelease(value);
            }
            os_unfair_lock_unlock(&gLock);
            *(CFPropertyListRef *)outData = dict;
            *outDataSize = sizeof(CFPropertyListRef);
            return 0;
        }
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus ControlProperty(AudioObjectID id, const AudioObjectPropertyAddress *a, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, id == kVolume ? kAudioLevelControlClassID : kAudioBooleanControlClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, id == kVolume ? kAudioVolumeControlClassID : kAudioMuteControlClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kDevice);
        case kAudioObjectPropertyOwnedObjects: *outDataSize = 0; return 0;
        case kAudioControlPropertyScope: RETURN_VALUE(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement: RETURN_VALUE(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
        default: break;
    }
    if (id == kVolume) {
        switch (a->mSelector) {
            case kAudioLevelControlPropertyScalarValue: {
                os_unfair_lock_lock(&gLock);
                Float32 v = gVolume;
                os_unfair_lock_unlock(&gLock);
                RETURN_VALUE(Float32, v);
            }
            case kAudioLevelControlPropertyDecibelValue: {
                os_unfair_lock_lock(&gLock);
                Float32 v = gVolume;
                os_unfair_lock_unlock(&gLock);
                RETURN_VALUE(Float32, VolumeToDB(v));
            }
            case kAudioLevelControlPropertyDecibelRange: {
                AudioValueRange range = { kMinDB, 0 };
                RETURN_VALUE(AudioValueRange, range);
            }
            // These two read their argument from the buffer they answer in.
            case kAudioLevelControlPropertyConvertScalarToDecibels: {
                NEED(sizeof(Float32));
                Float32 v = *(Float32 *)outData;
                RETURN_VALUE(Float32, VolumeToDB(v < 0 ? 0 : (v > 1 ? 1 : v)));
            }
            case kAudioLevelControlPropertyConvertDecibelsToScalar: {
                NEED(sizeof(Float32));
                RETURN_VALUE(Float32, DBToVolume(*(Float32 *)outData));
            }
            default: return kAudioHardwareUnknownPropertyError;
        }
    }
    if (a->mSelector == kAudioBooleanControlPropertyValue) {
        os_unfair_lock_lock(&gLock);
        UInt32 m = gMuted;
        os_unfair_lock_unlock(&gLock);
        RETURN_VALUE(UInt32, m);
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus PlugInProperty(const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: RETURN_STRING("Levels");
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            os_unfair_lock_lock(&gLock);
            Boolean published = gPublished;
            os_unfair_lock_unlock(&gLock);
            if (!published || inDataSize < sizeof(AudioObjectID)) { *outDataSize = 0; return 0; }
            RETURN_VALUE(AudioObjectID, kDevice);
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            NEED(sizeof(AudioObjectID));
            AudioObjectID result = kAudioObjectUnknown;
            if (gPublished && qs == sizeof(CFStringRef) && q && CFEqual(*(CFStringRef *)q, CFSTR(kDeviceUID))) result = kDevice;
            RETURN_VALUE(AudioObjectID, result);
        }
        case kAudioObjectPropertyCustomPropertyInfoList: {
            NEED(sizeof(AudioServerPlugInCustomPropertyInfo));
            AudioServerPlugInCustomPropertyInfo *info = outData;
            info->mSelector = kPublishSelector;
            info->mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
            info->mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            *outDataSize = sizeof(AudioServerPlugInCustomPropertyInfo);
            return 0;
        }
        case kPublishSelector: {
            NEED(sizeof(CFPropertyListRef));
            os_unfair_lock_lock(&gLock);
            SInt32 owner = gPublished ? gOwner : 0;
            os_unfair_lock_unlock(&gLock);
            *(CFPropertyListRef *)outData = CFNumberCreate(NULL, kCFNumberSInt32Type, &owner);
            *outDataSize = sizeof(CFPropertyListRef);
            return 0;
        }
        case kAudioPlugInPropertyResourceBundle: RETURN_VALUE(CFStringRef, CFSTR(""));
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a,
                                UInt32 qs, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)pid;
    if (d != gDriver || !a || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;
    switch (id) {
        case kPlugIn: return PlugInProperty(a, qs, q, inDataSize, outDataSize, outData);
        case kDevice: return DeviceProperty(a, inDataSize, outDataSize, outData);
        case kStreamIn:
        case kStreamOut: return StreamProperty(id, a, inDataSize, outDataSize, outData);
        case kVolume:
        case kMute: return ControlProperty(id, a, inDataSize, outDataSize, outData);
        default: return kAudioHardwareBadObjectError;
    }
}

static OSStatus RequestRate(Float64 rate) {
    Boolean known = false;
    for (UInt32 i = 0; i < kRateCount; i++) if (kRates[i] == rate) known = true;
    if (!known) return kAudioHardwareIllegalOperationError;
    os_unfair_lock_lock(&gLock);
    Boolean change = rate != gRate;
    gPendingRate = rate;
    os_unfair_lock_unlock(&gLock);
    if (change) gHost->RequestDeviceConfigurationChange(gHost, kDevice, 0, NULL);
    return 0;
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a,
                                UInt32 qs, const void *q, UInt32 inDataSize, const void *inData) {
    (void)pid; (void)qs; (void)q;
    if (d != gDriver || !a || !inData) return kAudioHardwareIllegalOperationError;
    if (id == kDevice && a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        return RequestRate(*(const Float64 *)inData);
    }
    if ((id == kStreamIn || id == kStreamOut) &&
        (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *f = inData;
        if (f->mFormatID != kAudioFormatLinearPCM || f->mChannelsPerFrame != kChannels) return kAudioDeviceUnsupportedFormatError;
        return RequestRate(f->mSampleRate);
    }
    if (id == kDevice && a->mSelector == kRateSelector) {
        if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFPropertyListRef value = *(const CFPropertyListRef *)inData;
        Float64 rate = 0;
        if (!value || CFGetTypeID(value) != CFNumberGetTypeID() || !CFNumberGetValue((CFNumberRef)value, kCFNumberFloat64Type, &rate))
            return kAudioHardwareIllegalOperationError;
        os_unfair_lock_lock(&gLock);
        // Within 1% of the nominal rate: anything else is a mistake.
        if (rate > gRate * 0.99 && rate < gRate * 1.01) {
            // Re-anchor at the current zero time stamp, so the time line stays continuous.
            gAnchorHost += (UInt64)((Float64)gStampCount * gTicksPerFrame * kRingFrames);
            gAnchorSample += (Float64)gStampCount * kRingFrames;
            gStampCount = 0;
            gClockRate = rate;
            UpdateTicks();
        }
        os_unfair_lock_unlock(&gLock);
        return 0;
    }
    if (id == kDevice && a->mSelector == kGainSelector) {
        if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFPropertyListRef value = *(const CFPropertyListRef *)inData;
        if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
        CFIndex n = CFDictionaryGetCount(value);
        if (n > kMaxClients) n = kMaxClients;
        const void *keys[kMaxClients], *values[kMaxClients];
        CFDictionaryGetKeysAndValues(value, keys, values);
        ProcessGain gains[kMaxClients];
        UInt32 count = 0;
        for (CFIndex i = 0; i < n; i++) {
            if (CFGetTypeID(keys[i]) != CFStringGetTypeID() || CFGetTypeID(values[i]) != CFNumberGetTypeID()) continue;
            Float32 g = 1;
            CFNumberGetValue(values[i], kCFNumberFloat32Type, &g);
            gains[count++] = (ProcessGain){ (pid_t)CFStringGetIntValue(keys[i]), g < 0 ? 0 : (g > 4 ? 4 : g) };
        }
        os_unfair_lock_lock(&gLock);
        memcpy(gGains, gains, count * sizeof(ProcessGain));
        gGainCount = count;
        os_unfair_lock_unlock(&gLock);
        return 0;
    }
    if (id == kPlugIn && a->mSelector == kPublishSelector) {
        if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFPropertyListRef value = *(const CFPropertyListRef *)inData;
        SInt32 owner = 0;
        if (!value || CFGetTypeID(value) != CFNumberGetTypeID() || !CFNumberGetValue(value, kCFNumberSInt32Type, &owner))
            return kAudioHardwareIllegalOperationError;
        os_unfair_lock_lock(&gLock);
        Boolean was = gPublished;
        gPublished = owner > 0;
        gOwner = owner > 0 ? owner : 0;
        if (!gPublished) gGainCount = 0;
        os_unfair_lock_unlock(&gLock);
        if (was != (owner > 0)) NotifyDeviceList();
        if (owner > 0) WatchOwner();
        return 0;
    }
    if (id == kVolume && (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue)) {
        if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 v = *(const Float32 *)inData;
        if (a->mSelector == kAudioLevelControlPropertyDecibelValue) v = DBToVolume(v);
        v = v < 0 ? 0 : (v > 1 ? 1 : v);
        os_unfair_lock_lock(&gLock);
        Boolean changed = v != gVolume;
        gVolume = v;
        os_unfair_lock_unlock(&gLock);
        if (changed) Notify(kVolume, kAudioLevelControlPropertyScalarValue, kAudioLevelControlPropertyDecibelValue);
        return 0;
    }
    if (id == kMute && a->mSelector == kAudioBooleanControlPropertyValue) {
        if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        UInt32 m = *(const UInt32 *)inData ? 1 : 0;
        os_unfair_lock_lock(&gLock);
        Boolean changed = m != gMuted;
        gMuted = m;
        os_unfair_lock_unlock(&gLock);
        if (changed) Notify(kMute, kAudioBooleanControlPropertyValue, 0);
        return 0;
    }
    return kAudioHardwareUnknownPropertyError;
}

// MARK: IO

static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client) {
    (void)client;
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    if (gIORunning++ == 0) {
        gAnchorHost = mach_absolute_time();
        gAnchorSample = 0;
        gStampCount = 0;
        gSeed++;
        gWriteEnd = 0;
        gWritten = false;
        memset(gRing, 0, sizeof(gRing));
    }
    os_unfair_lock_unlock(&gLock);
    return 0;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client) {
    (void)client;
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    if (gIORunning > 0) gIORunning--;
    os_unfair_lock_unlock(&gLock);
    return 0;
}

static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, Float64 *outSample, UInt64 *outHost, UInt64 *outSeed) {
    (void)client;
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    UInt64 now = mach_absolute_time();
    Float64 ticksPerRing = gTicksPerFrame * kRingFrames;
    UInt64 next = gAnchorHost + (UInt64)((Float64)(gStampCount + 1) * ticksPerRing);
    while (now >= next) {
        gStampCount++;
        next = gAnchorHost + (UInt64)((Float64)(gStampCount + 1) * ticksPerRing);
    }
    *outSample = gAnchorSample + (Float64)gStampCount * kRingFrames;
    *outHost = gAnchorHost + (UInt64)((Float64)gStampCount * ticksPerRing);
    *outSeed = gSeed;
    os_unfair_lock_unlock(&gLock);
    return 0;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, UInt32 op, Boolean *willDo, Boolean *inPlace) {
    (void)client;
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    if (willDo) *willDo = op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix ||
                          op == kAudioServerPlugInIOOperationProcessOutput;
    if (inPlace) *inPlace = true;
    return 0;
}

static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *info) {
    (void)c; (void)op; (void)n; (void)info;
    return (d == gDriver && id == kDevice) ? 0 : kAudioHardwareBadObjectError;
}

static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *info) {
    (void)c; (void)op; (void)n; (void)info;
    return (d == gDriver && id == kDevice) ? 0 : kAudioHardwareBadObjectError;
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, AudioObjectID stream, UInt32 client, UInt32 op,
                              UInt32 frames, const AudioServerPlugInIOCycleInfo *info, void *main, void *secondary) {
    (void)stream; (void)secondary;
    if (d != gDriver || id != kDevice) return kAudioHardwareBadObjectError;
    if (!main || !info) return 0;
    Float32 *buffer = main;
    os_unfair_lock_lock(&gLock);
    if (op == kAudioServerPlugInIOOperationProcessOutput) {
        // One app's sound, before the mix: its volume.
        for (UInt32 i = 0; i < kMaxClients; i++) {
            if (!gClients[i].used || gClients[i].client != client) continue;
            Float32 target = ProcessGainFor(gClients[i].pid);
            Ramp(buffer, frames, gClients[i].gain, target);
            gClients[i].gain = target;
            break;
        }
    } else if (op == kAudioServerPlugInIOOperationWriteMix) {
        Float64 start = info->mOutputTime.mSampleTime;
        // A gap since the last write (nothing played for a while): silence, not what was there a lap ago.
        if (!gWritten) ZeroRing(start - kRingFrames, start);
        else if (start > gWriteEnd) ZeroRing(gWriteEnd, start);
        for (UInt32 f = 0; f < frames; f++) {
            UInt64 i = ((UInt64)(SInt64)(start + f) % kRingFrames) * kChannels;
            for (UInt32 c = 0; c < kChannels; c++) gRing[i + c] = buffer[f * kChannels + c];
        }
        if (!gWritten || start + frames > gWriteEnd) gWriteEnd = start + frames;
        gWritten = true;
        gWrites++;
        gLastWriteStart = start;
        for (UInt32 k = 0; k < frames * kChannels; k++) if (fabsf(buffer[k]) > gWritePeak) gWritePeak = fabsf(buffer[k]);
    } else if (op == kAudioServerPlugInIOOperationReadInput) {
        Float64 start = info->mInputTime.mSampleTime;
        for (UInt32 f = 0; f < frames; f++) {
            Float64 t = start + f;
            // Only what was written in the last lap of the ring, up to the last write.
            Boolean valid = gWritten && t < gWriteEnd && t >= gWriteEnd - kRingFrames;
            UInt64 i = ((UInt64)(SInt64)t % kRingFrames) * kChannels;
            for (UInt32 c = 0; c < kChannels; c++) buffer[f * kChannels + c] = valid ? gRing[i + c] : 0;
        }
        gReads++;
        gLastReadStart = start;
        for (UInt32 k = 0; k < frames * kChannels; k++) if (fabsf(buffer[k]) > gReadPeak) gReadPeak = fabsf(buffer[k]);
    } else {
        gOtherOps++;
    }
    os_unfair_lock_unlock(&gLock);
    return 0;
}
