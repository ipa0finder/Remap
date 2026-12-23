import SwiftUI

@main
struct TimeRampApp: App {
    @AppStorage("lightMode") private var lightMode = false
    @ObservedObject private var curve = SpeedCurve.shared
    @ObservedObject private var timeline = Timeline.shared
    @StateObject private var player = PlayerModel()
    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(curve)
                .environmentObject(timeline)
                .environmentObject(player)
                .tint(.gray)
                .preferredColorScheme(lightMode ? .light : .dark)
                .onAppear { player.curve = curve; player.timeline = timeline }
        }
    }
}
