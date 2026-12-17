import SwiftUI

@main
struct TimeRampApp: App {
    @ObservedObject private var curve = SpeedCurve.shared
    @ObservedObject private var timeline = Timeline.shared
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
