import SwiftUI

@main
struct S1NavApp: App {
    @StateObject private var nav = NavigationManager()
    @StateObject private var ble = BLEManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(nav)
                .environmentObject(ble)
                .preferredColorScheme(.dark)
        }
    }
}
