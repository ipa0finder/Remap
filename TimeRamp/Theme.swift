import SwiftUI
import UIKit

enum Theme {
    static let cyan = Color(red: 0.361, green: 0.882, blue: 0.902)
    static let blue = Color(red: 0.22, green: 0.714, blue: 1.0)
    static let card = Color(UIColor { UIColor(white: $0.userInterfaceStyle == .dark ? 0.12 : 1, alpha: 0.6) })
    static let grad = LinearGradient(colors: [cyan, blue], startPoint: .topLeading, endPoint: .bottomTrailing)
}

enum Haptic {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let sel = UISelectionFeedbackGenerator()
    static func tap() { light.impactOccurred() }
    static func thud() { medium.impactOccurred() }
    static func tick() { sel.selectionChanged() }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .brightness(configuration.isPressed ? -0.04 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.68), value: configuration.isPressed)
    }
}
