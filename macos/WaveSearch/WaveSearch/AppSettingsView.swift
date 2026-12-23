import SwiftUI

struct AppSettingsView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        TabView {
            RefinementSettingsView(settings: store.settings)
                .tabItem { Label("General", systemImage: "gearshape") }
            AppearanceSettingsView()
                .tabItem { Label("Appearance", systemImage: "paintpalette") }
            RecoverySettingsView(recovery: store.recovery)
                .tabItem { Label("Storage & Recovery", systemImage: "externaldrive") }
        }
        .frame(width: 620, height: 650)
    }
}

private struct AppearanceSettingsView: View {
    @Bindable private var appearance = AppearancePreferences.shared

    var body: some View {
        Form {
            Section("App appearance") {
                Picker("Appearance", selection: $appearance.mode) {
                    ForEach(AppAppearanceMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
            }
            Section("Color theme") {
                HStack(spacing: 14) {
                    ForEach(ColorTheme.allCases) { theme in
                        ThemeSwatch(theme: theme, isSelected: appearance.theme == theme) {
                            appearance.theme = theme
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                WaveformColorPreview()
                    .frame(height: 90)
                    .accessibilityLabel("Waveform color preview: played portion on the left")
            }
        }
        .formStyle(.grouped)
        .padding(12)
    }
}

/// One preset: accent ring around the two waveform colors.
private struct ThemeSwatch: View {
    let theme: ColorTheme
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().fill(theme.accent)
                    HStack(spacing: 0) {
                        Rectangle().fill(theme.played)
                        Rectangle().fill(theme.waveform)
                    }
                    .clipShape(Circle())
                    .padding(7)
                }
                .frame(width: 40, height: 40)
                .overlay {
                    Circle()
                        .strokeBorder(isSelected ? Color.primary : Color.clear, lineWidth: 2)
                        .padding(-4)
                }
                Text(theme.title)
                    .font(.caption)
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(theme.title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct WaveformColorPreview: View {
    var body: some View {
        let waveform = AppTheme.waveform
        let played = AppTheme.waveformPlayed
        Canvas { context, size in
            let barCount: CGFloat = 80
            let barWidth: CGFloat = max(1, size.width / barCount - 2)
            let maxBarHeight: CGFloat = size.height - 20
            for index in 0..<80 {
                let phase = Double(index)
                let amplitude = CGFloat(abs(sin(phase * 0.47) * cos(phase * 0.13)))
                let x: CGFloat = CGFloat(index) / barCount * size.width
                let height: CGFloat = 12 + amplitude * maxBarHeight
                let y: CGFloat = (size.height - height) / 2
                let rect = CGRect(x: x, y: y, width: barWidth, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(index < 28 ? played : waveform))
            }
        }
        .padding(10)
        .background(AppTheme.panelSunken, in: RoundedRectangle(cornerRadius: 8))
    }
}
