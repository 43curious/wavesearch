import SwiftUI
import AppKit
import Observation
import Combine

enum AppAppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: String(localized: "System")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension View {
    func appAppearance() -> some View { modifier(AppAppearanceModifier()) }
}

private struct AppAppearanceModifier: ViewModifier {
    @State private var systemScheme = scheme(for: NSApplication.shared.effectiveAppearance)

    func body(content: Content) -> some View {
        // Clearing preferredColorScheme to nil resets native window chrome but
        // can leave a hosted Settings Form in its previous scheme. Resolve
        // System explicitly and observe the app's unoverridden OS appearance.
        content
            .tint(AppTheme.accent)
            .preferredColorScheme(AppearancePreferences.shared.mode.colorScheme ?? systemScheme)
            .onReceive(NSApplication.shared.publisher(for: \.effectiveAppearance)) { appearance in
                systemScheme = Self.scheme(for: appearance)
            }
    }

    private static func scheme(for appearance: NSAppearance) -> ColorScheme {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

/// A preset palette applied to the whole interface at once: control tint,
/// selections and both waveform layers.
enum ColorTheme: String, CaseIterable, Identifiable {
    case ocean, forest, ember, rose, violet
    /// Also the AccentColor asset, which native selections use whatever the theme.
    static let `default` = ColorTheme.rose
    var id: String { rawValue }

    var title: String {
        switch self {
        case .ocean: String(localized: "Ocean")
        case .forest: String(localized: "Forest")
        case .ember: String(localized: "Ember")
        case .rose: String(localized: "Rose")
        case .violet: String(localized: "Violet")
        }
    }

    var accent: Color {
        switch self {
        case .ocean: Color(red: 0.20, green: 0.62, blue: 1.00)
        case .forest: Color(red: 0.20, green: 0.70, blue: 0.42)
        case .ember: Color(red: 0.98, green: 0.52, blue: 0.14)
        case .rose: Color(red: 0.93, green: 0.33, blue: 0.53)
        case .violet: Color(red: 0.55, green: 0.40, blue: 1.00)
        }
    }

    var waveform: Color {
        switch self {
        case .ocean: Color(red: 0.30, green: 0.78, blue: 0.96)
        case .forest: Color(red: 0.42, green: 0.78, blue: 0.52)
        case .ember: Color(red: 0.98, green: 0.70, blue: 0.30)
        case .rose: Color(red: 0.96, green: 0.55, blue: 0.68)
        case .violet: Color(red: 0.66, green: 0.56, blue: 1.00)
        }
    }

    var played: Color {
        switch self {
        case .ocean: Color(red: 0.25, green: 0.86, blue: 0.55)
        case .forest: Color(red: 0.82, green: 0.86, blue: 0.30)
        case .ember: Color(red: 0.96, green: 0.36, blue: 0.24)
        case .rose: Color(red: 0.72, green: 0.44, blue: 0.98)
        case .violet: Color(red: 0.34, green: 0.82, blue: 0.94)
        }
    }
}

/// Observable reads through AppTheme also invalidate the views using its colors.
@MainActor @Observable
final class AppearancePreferences {
    static let shared = AppearancePreferences()

    @ObservationIgnored private let preferences: UserDefaults
    var mode: AppAppearanceMode { didSet { preferences.set(mode.rawValue, forKey: "ws_appearance_v1") } }
    var theme: ColorTheme { didSet { preferences.set(theme.rawValue, forKey: "ws_color_theme_v1") } }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        mode = AppAppearanceMode(rawValue: preferences.string(forKey: "ws_appearance_v1") ?? "") ?? .system
        theme = ColorTheme(rawValue: preferences.string(forKey: "ws_color_theme_v1") ?? "") ?? .default
    }
}
