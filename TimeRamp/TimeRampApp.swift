import SwiftUI

@main
struct TimeRampApp: App {
    @StateObject private var curve = SpeedCurve()
    @StateObject private var player = PlayerModel()
    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(curve)
                .environmentObject(player)
                .preferredColorScheme(.dark)
                .onAppear { player.curve = curve }
        }
    }
}
