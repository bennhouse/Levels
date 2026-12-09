import AppKit

/// `Levels --selftest-rows`: checks that changing an app while the panel is open leaves every row
/// where it is, and that the changed app moves to the top only the next time the panel opens.
enum RowsTest {
    static func run() -> Int32 {
        func app(_ name: String) -> AppEntry {
            AppEntry(key: name, name: name, icon: NSImage(), setting: AppSetting())
        }
        let devices = DeviceController(live: false)
        let a = app("Alpha"), b = app("Bravo"), c = app("Charlie")
        let mixer = Mixer(mock: [(a, true), (b, true), (c, true)], devices: devices, showAll: true)
        func order() -> String { mixer.rows.map(\.name).joined(separator: ",") }
        var ok = true
        func check(_ label: String, _ expected: String) {
            let got = order()
            print("\(got == expected ? "ok  " : "FAIL") \(label): \(got)")
            ok = ok && got == expected
        }
        mixer.setPanelVisible(true)
        check("opened", "Alpha,Bravo,Charlie")
        mixer.set(c) { $0.volume = 0.4 }
        check("Charlie changed, panel open", "Alpha,Bravo,Charlie")
        mixer.reset(c)
        check("Charlie reset, panel open", "Alpha,Bravo,Charlie")
        mixer.set(c) { $0.volume = 0.4 }
        mixer.setPanelVisible(false)
        mixer.setPanelVisible(true)
        check("reopened", "Charlie,Alpha,Bravo")
        mixer.showAll = false
        check("collapsed", "Charlie")
        mixer.reset(c)
        check("Charlie reset while collapsed", "Charlie")
        mixer.showAll = true
        check("expanded", "Charlie,Alpha,Bravo")
        return ok ? 0 : 1
    }
}
