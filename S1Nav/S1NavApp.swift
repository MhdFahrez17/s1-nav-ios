import SwiftUI

@main
struct S1NavApp: App {
    @StateObject private var nav: NavigationManager
    @StateObject private var ble: BLEManager

    init() {
        let ble = BLEManager()
        let nav = NavigationManager()
        nav.ble = ble
        _ble = StateObject(wrappedValue: ble)
        _nav = StateObject(wrappedValue: nav)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(nav)
                .environmentObject(ble)
                .preferredColorScheme(.dark)
        }
    }
}
