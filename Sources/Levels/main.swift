import AppKit

if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), index + 1 < CommandLine.arguments.count {
    MainActor.assumeIsolated { Snapshot.render(to: CommandLine.arguments[index + 1], dark: CommandLine.arguments.contains("--dark")) }
    exit(0)
}
if CommandLine.arguments.contains("--selftest-rows") {
    exit(RowsTest.run())
}
if let index = CommandLine.arguments.firstIndex(of: "--driver-test") {
    exit(DriverTest.run(arguments: Array(CommandLine.arguments[(index + 1)...])))
}
if CommandLine.arguments.contains("--driver-crash-test") { exit(DriverCrashTest.run()) }
if CommandLine.arguments.contains("--driver-state") { exit(DriverCrashTest.state()) }
if let index = CommandLine.arguments.firstIndex(of: "--tap-test") {
    exit(TapTest.run(arguments: Array(CommandLine.arguments[(index + 1)...])))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
