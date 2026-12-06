import SwiftUI

@main
struct TimeRampApp: App {
    @StateObject private var curve = SpeedCurve()
    @StateObject private var timeline = Timeline()
    @StateObject private var player = PlayerModel()
    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(curve)
                .environmentObject(timeline)
                .environmentObject(player)
                .preferredColorScheme(.dark)
                .onAppear { player.curve = curve; player.timeline = timeline }
        }
    }
}
