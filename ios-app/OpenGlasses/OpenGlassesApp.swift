import SwiftUI

@main
struct OpenGlassesApp: App {
    @StateObject private var ble = FlowLiteBLEManager()
    @StateObject private var bridge = AntigravityBridgeClient()
    @StateObject private var voice = VoiceEngine()
    @StateObject private var media = LocalMediaStore.shared
    @StateObject private var proStore = ProUnlockStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ble)
                .environmentObject(bridge)
                .environmentObject(voice)
                .environmentObject(media)
                .environmentObject(proStore)
        }
    }
}
