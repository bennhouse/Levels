import AppKit
import CoreAudio
import Darwin

/// A process Core Audio knows about (it has opened an audio connection).
struct AudioProcess: Equatable {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let isRunningOutput: Bool

    var executablePath: String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    var executableName: String? { executablePath.map { ($0 as NSString).lastPathComponent } }
}

enum ProcessList {
    static func read() -> [AudioProcess] {
        HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self).compactMap { id in
            let pid: pid_t = HAL.get(id, HAL.address(kAudioProcessPropertyPID), default: -1)
            guard pid > 0 else { return nil }
            let running: UInt32 = HAL.get(id, HAL.address(kAudioProcessPropertyIsRunningOutput), default: 0)
            return AudioProcess(objectID: id, pid: pid,
                                bundleID: HAL.string(id, HAL.address(kAudioProcessPropertyBundleID)),
                                isRunningOutput: running != 0)
        }
    }
}

/// The app a process plays for: browsers and many apps play from helper processes (Safari's
/// WebKit processes, Chrome's helpers), which belong in the row of the app itself.
struct AppOwner: Equatable {
    let key: String          // bundle identifier, or the executable path
    let name: String
    let path: String?        // the .app, for the icon
    let pid: pid_t

    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    private static let responsible: Responsible? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: Responsible.self) }

    /// Nil for processes with no app behind them (system daemons, Levels itself): those are not listed.
    static func of(_ process: AudioProcess) -> AppOwner? {
        // The process responsible for this one: Safari or a Safari web app for WebKit's
        // processes, Chrome for its helpers, the terminal app for a command line player.
        var responsiblePID = process.pid
        if let responsible, case let r = responsible(process.pid), r > 0 { responsiblePID = r }
        // A running app's own bundle first: a Safari web app runs a shared executable, but its
        // bundle (and name and icon) is the one in ~/Applications.
        let appBundle = NSRunningApplication(processIdentifier: responsiblePID)?.bundleURL?.path
        guard let outer = appBundle.flatMap({ outermostApp($0 + "/") })
                ?? executablePath(responsiblePID).flatMap(outermostApp)
                ?? process.executablePath.flatMap(outermostApp) else {
            return nil
        }
        // Background parts of macOS (Control Center's volume feedback, the charging chime).
        if outer.hasPrefix("/System/Library/CoreServices/") && !outer.hasSuffix("/Finder.app") { return nil }
        let key = Bundle(path: outer)?.bundleIdentifier ?? outer
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: key).first
        let name = running?.localizedName
            ?? (FileManager.default.displayName(atPath: outer) as NSString).deletingPathExtension
        return AppOwner(key: key, name: name, path: outer, pid: running?.processIdentifier ?? responsiblePID)
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// "/Applications/Google Chrome.app" for anything inside it, helpers included.
    private static func outermostApp(_ path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }
}

