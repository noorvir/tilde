import SwiftUI

/// The app's own surfaces and buttons, which the onboarding's views are built from, so that
/// they look like the rest of the app and this module needs none of its code.
public struct OnboardingChrome {
    public struct Button {
        /// The label, which is also the accessible name; nil for a symbol alone.
        public let title: String?
        /// An SF Symbol before the title.
        public let symbol: String?
        /// What it does: the accessible name of a button with no title.
        public let help: String
        /// The main action of its surface.
        public let isPrimary: Bool
    }

    /// The colour of the offer's dot.
    let accent: Color
    /// A small bar around a row of controls, for the offer.
    let bar: (AnyView) -> AnyView
    /// A card of the coach mark's shape around its content.
    let card: (CoachMarkShape, AnyView) -> AnyView
    let button: (Button, @escaping () -> Void) -> AnyView
    /// A key or a shortcut, as the app shows keys.
    let key: (String) -> AnyView

    public init(
        accent: Color, bar: @escaping (AnyView) -> AnyView, card: @escaping (CoachMarkShape, AnyView) -> AnyView,
        button: @escaping (Button, @escaping () -> Void) -> AnyView, key: @escaping (String) -> AnyView = { AnyView(Text($0)) }
    ) {
        self.accent = accent
        self.bar = bar
        self.card = card
        self.button = button
        self.key = key
    }

    func button(_ title: String? = nil, symbol: String? = nil, help: String, isPrimary: Bool = false, action: @escaping () -> Void) -> AnyView {
        button(Button(title: title, symbol: symbol, help: help, isPrimary: isPrimary), action)
    }
}
