// Exercises LevelsDriver.c in-process with a fake host: properties, the clock, the loopback ring.
//   clang -framework CoreAudio -framework CoreFoundation Driver/Tests/DriverTest.c -o /tmp/dt && /tmp/dt
#include "../LevelsDriver.c"
#include <stdio.h>
#include <unistd.h>
#include <sys/wait.h>

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL %s:%d ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static _Atomic UInt32 listChanges = 0;
static OSStatus FakeChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a) {
    (void)h; (void)n;
    if (o == kPlugIn && a[0].mSelector == kAudioPlugInPropertyDeviceList) listChanges++;
    return 0;
}
static OSStatus FakeCopy(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef *o) { (void)h; (void)k; *o = NULL; return 0; }
static OSStatus FakeWrite(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef d) { (void)h; (void)k; (void)d; return 0; }
static OSStatus FakeDelete(AudioServerPlugInHostRef h, CFStringRef k) { (void)h; (void)k; return 0; }
static int configRequests = 0;
static OSStatus FakeRequest(AudioServerPlugInHostRef h, AudioObjectID o, UInt64 a, void *i) { (void)h; (void)o; (void)a; (void)i; configRequests++; return 0; }
static AudioServerPlugInHostInterface host;

static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s, AudioObjectPropertyScope sc) {
    AudioObjectPropertyAddress a = { s, sc, kAudioObjectPropertyElementMain };
    return a;
}

static void Publish(AudioServerPlugInDriverRef d, pid_t pid) {
    SInt32 n = pid;
    CFNumberRef value = CFNumberCreate(NULL, kCFNumberSInt32Type, &n);
    AudioObjectPropertyAddress a = addr(kPublishSelector, kAudioObjectPropertyScopeGlobal);
    (*d)->SetPropertyData(d, kPlugIn, 0, &a, 0, NULL, sizeof(value), &value);
    CFRelease(value);
    usleep(100000);   // notifications are asynchronous
}

int main(void) {
    host.PropertiesChanged = FakeChanged;
    host.CopyFromStorage = FakeCopy;
    host.WriteToStorage = FakeWrite;
    host.DeleteFromStorage = FakeDelete;
    host.RequestDeviceConfigurationChange = FakeRequest;
    CFUUIDRef type = kAudioServerPlugInTypeUUID;
    AudioServerPlugInDriverRef d = LevelsDriver_Create(NULL, type);
    CHECK(d != NULL, "create");
    CHECK((*d)->Initialize(d, &host) == 0, "init");

    // Every property the device and streams claim must have a size and data.
    AudioObjectPropertySelector dev[] = { kAudioObjectPropertyBaseClass, kAudioObjectPropertyClass, kAudioObjectPropertyOwner,
        kAudioObjectPropertyName, kAudioObjectPropertyManufacturer, kAudioDevicePropertyDeviceUID, kAudioDevicePropertyModelUID,
        kAudioObjectPropertyOwnedObjects, kAudioDevicePropertyStreams, kAudioObjectPropertyControlList, kAudioDevicePropertyTransportType,
        kAudioDevicePropertyRelatedDevices, kAudioDevicePropertyClockDomain, kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceIsRunning,
        kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioDevicePropertyLatency,
        kAudioDevicePropertySafetyOffset, kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyAvailableNominalSampleRates,
        kAudioDevicePropertyIsHidden, kAudioDevicePropertyPreferredChannelsForStereo, kAudioDevicePropertyPreferredChannelLayout,
        kAudioDevicePropertyZeroTimeStampPeriod, kAudioDevicePropertyClockIsStable, kAudioObjectPropertyCustomPropertyInfoList, kRateSelector, kDiagSelector };
    for (size_t i = 0; i < sizeof(dev) / sizeof(dev[0]); i++) {
        AudioObjectPropertyAddress a = addr(dev[i], kAudioObjectPropertyScopeGlobal);
        CHECK((*d)->HasProperty(d, kDevice, 0, &a), "device has %.4s", (char *)&dev[i]);
    }
    UInt32 size = 0;
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
    (*d)->GetPropertyDataSize(d, kDevice, 0, &a, 0, NULL, &size);
    CHECK(size == 4, "input streams size %u", size);
    a = addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal);
    (*d)->GetPropertyDataSize(d, kDevice, 0, &a, 0, NULL, &size);
    CHECK(size == 8, "streams size %u", size);
    a = addr(kAudioStreamPropertyAvailableVirtualFormats, kAudioObjectPropertyScopeGlobal);
    (*d)->GetPropertyDataSize(d, kStreamOut, 0, &a, 0, NULL, &size);
    CHECK(size == kRateCount * sizeof(AudioStreamRangedDescription), "formats size %u", size);
    // Unpublished until Levels says so.
    a = addr(kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal);
    (*d)->GetPropertyDataSize(d, kPlugIn, 0, &a, 0, NULL, &size);
    CHECK(size == 0, "no device before publishing");
    a = addr(kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal);
    CFStringRef uid = CFSTR(kDeviceUID);
    AudioObjectID found = 0;
    (*d)->GetPropertyData(d, kPlugIn, 0, &a, sizeof(uid), &uid, sizeof(found), &size, &found);
    CHECK(found == kAudioObjectUnknown, "no uid before publishing");
    Publish(d, getpid());
    a = addr(kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal);
    (*d)->GetPropertyDataSize(d, kPlugIn, 0, &a, 0, NULL, &size);
    CHECK(size == 4 && listChanges == 1, "device after publishing");
    a = addr(kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal);
    (*d)->GetPropertyData(d, kPlugIn, 0, &a, sizeof(uid), &uid, sizeof(found), &size, &found);
    CHECK(found == kDevice, "translate uid");

    // Controls.
    AudioObjectPropertySelector ctl[] = { kAudioObjectPropertyBaseClass, kAudioObjectPropertyClass, kAudioObjectPropertyOwner,
        kAudioControlPropertyScope, kAudioControlPropertyElement };
    for (size_t i = 0; i < sizeof(ctl) / sizeof(ctl[0]); i++) {
        AudioObjectPropertyAddress c = addr(ctl[i], kAudioObjectPropertyScopeGlobal);
        CHECK((*d)->HasProperty(d, kVolume, 0, &c) && (*d)->HasProperty(d, kMute, 0, &c), "controls have %.4s", (char *)&ctl[i]);
    }
    a = addr(kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal);
    (*d)->GetPropertyDataSize(d, kDevice, 0, &a, 0, NULL, &size);
    CHECK(size == 8, "control list");
    Float32 db = -18, v = 0;
    a = addr(kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal);
    (*d)->SetPropertyData(d, kVolume, 0, &a, 0, NULL, sizeof(db), &db);
    a = addr(kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal);
    (*d)->GetPropertyData(d, kVolume, 0, &a, 0, NULL, sizeof(v), &size, &v);
    CHECK(fabsf(v - 0.5f) < 0.01f, "-18 dB is half way: %f", v);
    v = 1;
    (*d)->SetPropertyData(d, kVolume, 0, &a, 0, NULL, sizeof(v), &v);

    // Rate change goes through a configuration change.
    Float64 rate = 44100;
    a = addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
    CHECK((*d)->SetPropertyData(d, kDevice, 0, &a, 0, NULL, sizeof(rate), &rate) == 0 && configRequests == 1, "rate request");
    (*d)->PerformDeviceConfigurationChange(d, kDevice, 0, NULL);
    Float64 got = 0;
    (*d)->GetPropertyData(d, kDevice, 0, &a, 0, NULL, sizeof(got), &size, &got);
    CHECK(got == 44100, "rate now %f", got);
    rate = 48000;
    (*d)->SetPropertyData(d, kDevice, 0, &a, 0, NULL, sizeof(rate), &rate);
    (*d)->PerformDeviceConfigurationChange(d, kDevice, 0, NULL);

    // The clock: zero time stamps every kRingFrames frames at the clock rate.
    (*d)->StartIO(d, kDevice, 1);
    Float64 s0; UInt64 h0, seed;
    (*d)->GetZeroTimeStamp(d, kDevice, 1, &s0, &h0, &seed);
    CHECK(s0 == 0, "first stamp %f", s0);
    usleep(700000);   // two periods at 48 kHz (341 ms each)
    Float64 s1; UInt64 h1;
    (*d)->GetZeroTimeStamp(d, kDevice, 1, &s1, &h1, &seed);
    Float64 secs = (Float64)(h1 - h0) / gHostTicksPerSecond;
    CHECK(s1 == 2 * kRingFrames, "stamp after 0.7 s %f", s1);
    CHECK(fabs(secs - s1 / 48000) < 1e-6, "stamp host time %f vs %f", secs, s1 / 48000);
    // Setting the clock rate keeps the time line continuous.
    Float64 clock = 48000.5;
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberFloat64Type, &clock);
    a = addr(kRateSelector, kAudioObjectPropertyScopeGlobal);
    CHECK((*d)->SetPropertyData(d, kDevice, 0, &a, 0, NULL, sizeof(n), &n) == 0, "set clock");
    CFRelease(n);
    Float64 s2; UInt64 h2;
    (*d)->GetZeroTimeStamp(d, kDevice, 1, &s2, &h2, &seed);
    CHECK(s2 == s1 && h2 == h1, "continuous after rate change %f %llu / %f %llu", s2, h2, s1, h1);
    usleep(400000);
    Float64 s3; UInt64 h3;
    (*d)->GetZeroTimeStamp(d, kDevice, 1, &s3, &h3, &seed);
    CHECK(s3 == s1 + kRingFrames && fabs((Float64)(h3 - h1) / gHostTicksPerSecond - kRingFrames / 48000.5) < 1e-6, "period at new rate");

    // The loopback: written at output time, read at input time; silence where nothing was written.
    Float32 out[64 * 2], in[64 * 2];
    for (int f = 0; f < 64; f++) { out[f * 2] = f + 1; out[f * 2 + 1] = -(f + 1); }
    AudioServerPlugInIOCycleInfo info = {0};
    info.mOutputTime.mSampleTime = 100000;
    (*d)->DoIOOperation(d, kDevice, kStreamOut, 1, kAudioServerPlugInIOOperationWriteMix, 64, &info, out, NULL);
    info.mInputTime.mSampleTime = 100000 - 32;
    (*d)->DoIOOperation(d, kDevice, kStreamIn, 2, kAudioServerPlugInIOOperationReadInput, 64, &info, in, NULL);
    CHECK(in[0] == 0 && in[31 * 2] == 0 && in[32 * 2] == 1 && in[32 * 2 + 1] == -1 && in[63 * 2] == 32, "loopback %f %f %f", in[0], in[64], in[126]);
    info.mInputTime.mSampleTime = 100000 + 32;   // half not written yet
    (*d)->DoIOOperation(d, kDevice, kStreamIn, 2, kAudioServerPlugInIOOperationReadInput, 64, &info, in, NULL);
    CHECK(in[0] == 33 && in[31 * 2] == 64 && in[32 * 2] == 0, "unwritten is silent");
    // A later write after a gap: the gap reads as silence, not old data a lap back.
    info.mOutputTime.mSampleTime = 100000 + kRingFrames + 200;
    (*d)->DoIOOperation(d, kDevice, kStreamOut, 1, kAudioServerPlugInIOOperationWriteMix, 64, &info, out, NULL);
    info.mInputTime.mSampleTime = 100000 + kRingFrames;
    (*d)->DoIOOperation(d, kDevice, kStreamIn, 2, kAudioServerPlugInIOOperationReadInput, 64, &info, in, NULL);
    CHECK(in[0] == 0 && in[63 * 2] == 0, "gap is silent %f", in[0]);

    // Per-app gain, before the mix: glides from the last gain to the new one.
    AudioServerPlugInClientInfo client = { 7, 4242, false, NULL };
    (*d)->AddDeviceClient(d, kDevice, &client);
    CFStringRef key = CFSTR("4242");
    Float32 half = 0.5f;
    CFNumberRef value = CFNumberCreate(NULL, kCFNumberFloat32Type, &half);
    CFDictionaryRef gains = CFDictionaryCreate(NULL, (const void **)&key, (const void **)&value, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    a = addr(kGainSelector, kAudioObjectPropertyScopeGlobal);
    CHECK((*d)->SetPropertyData(d, kDevice, 0, &a, 0, NULL, sizeof(gains), &gains) == 0, "set gains");
    for (int k = 0; k < 128; k++) out[k] = 1;
    (*d)->DoIOOperation(d, kDevice, kStreamOut, 7, kAudioServerPlugInIOOperationProcessOutput, 64, &info, out, NULL);
    CHECK(out[0] < 1 && out[0] > 0.98f && fabsf(out[126] - 0.5f) < 1e-4f, "gain glides %f %f", out[0], out[126]);
    for (int k = 0; k < 128; k++) out[k] = 1;
    (*d)->DoIOOperation(d, kDevice, kStreamOut, 7, kAudioServerPlugInIOOperationProcessOutput, 64, &info, out, NULL);
    CHECK(fabsf(out[0] - 0.5f) < 1e-4f && fabsf(out[127] - 0.5f) < 1e-4f, "gain holds %f", out[0]);
    for (int k = 0; k < 128; k++) out[k] = 1;
    client.mClientID = 8; client.mProcessID = 999;
    (*d)->AddDeviceClient(d, kDevice, &client);
    (*d)->DoIOOperation(d, kDevice, kStreamOut, 8, kAudioServerPlugInIOOperationProcessOutput, 64, &info, out, NULL);
    CHECK(out[0] == 1 && out[127] == 1, "other apps untouched");
    CFRelease(gains); CFRelease(value);

    // Mute is stored for Levels, not applied.
    UInt32 mute = 1, gotMute = 0;
    a = addr(kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal);
    (*d)->SetPropertyData(d, kMute, 0, &a, 0, NULL, sizeof(mute), &mute);
    (*d)->GetPropertyData(d, kMute, 0, &a, 0, NULL, sizeof(gotMute), &size, &gotMute);
    for (int k = 0; k < 128; k++) out[k] = 1;
    info.mOutputTime.mSampleTime = 200000;
    (*d)->DoIOOperation(d, kDevice, kStreamOut, 1, kAudioServerPlugInIOOperationWriteMix, 64, &info, out, NULL);
    CHECK(gotMute == 1 && out[126] == 1, "mute stored, sound untouched");
    mute = 0;
    (*d)->SetPropertyData(d, kMute, 0, &a, 0, NULL, sizeof(mute), &mute);
    (*d)->StopIO(d, kDevice, 1);

    // Levels quits: the device goes.
    Publish(d, 0);
    a = addr(kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal);
    (*d)->GetPropertyDataSize(d, kPlugIn, 0, &a, 0, NULL, &size);
    CHECK(size == 0 && listChanges == 2, "device gone after unpublishing");
    // Levels crashes: its pid is gone.
    pid_t child = fork();
    if (child == 0) _exit(0);
    waitpid(child, NULL, 0);
    Publish(d, child);
    usleep(1600000);
    (*d)->GetPropertyDataSize(d, kPlugIn, 0, &a, 0, NULL, &size);
    CHECK(size == 0 && listChanges == 4, "device gone when its owner died (%u changes)", listChanges);

    printf(failures ? "%d FAILED\n" : "ALL PASS\n", failures);
    return failures != 0;
}
