import SwiftUI
import UIKit

@MainActor
final class StudioAppearance: ObservableObject {
    static let shared = StudioAppearance()
    private let defaults = UserDefaults.standard

    @Published var preset: String { didSet { defaults.set(preset, forKey: "studio.ui.preset") } }
    @Published var mode: String { didSet { defaults.set(mode, forKey: "studio.ui.mode") } }
    @Published var layoutStyle: String { didSet { defaults.set(layoutStyle, forKey: "studio.ui.layoutStyle") } }
    @Published var accentHex: String { didSet { defaults.set(accentHex, forKey: "studio.ui.accent") } }
    @Published var backgroundHex: String { didSet { defaults.set(backgroundHex, forKey: "studio.ui.background") } }
    @Published var surfaceHex: String { didSet { defaults.set(surfaceHex, forKey: "studio.ui.surface") } }
    @Published var textHex: String { didSet { defaults.set(textHex, forKey: "studio.ui.text") } }
    @Published var fontScale: Double { didSet { defaults.set(fontScale, forKey: "studio.ui.fontScale") } }
    @Published var cornerRadius: Double { didSet { defaults.set(cornerRadius, forKey: "studio.ui.cornerRadius") } }
    @Published var spacing: String { didSet { defaults.set(spacing, forKey: "studio.ui.spacing") } }
    @Published var reduceMotion: Bool { didSet { defaults.set(reduceMotion, forKey: "studio.ui.reduceMotion") } }
    @Published var haptics: Bool { didSet { defaults.set(haptics, forKey: "studio.ui.haptics") } }

    private init() {
        preset = defaults.string(forKey: "studio.ui.preset") ?? "Neon"
        mode = defaults.string(forKey: "studio.ui.mode") ?? "Dark"
        layoutStyle = defaults.string(forKey: "studio.ui.layoutStyle") ?? "Cards"
        accentHex = defaults.string(forKey: "studio.ui.accent") ?? "#28D7F2"
        backgroundHex = defaults.string(forKey: "studio.ui.background") ?? "#090D16"
        surfaceHex = defaults.string(forKey: "studio.ui.surface") ?? "#172033"
        textHex = defaults.string(forKey: "studio.ui.text") ?? "#F5F7FB"
        fontScale = defaults.object(forKey: "studio.ui.fontScale") as? Double ?? 1.0
        cornerRadius = defaults.object(forKey: "studio.ui.cornerRadius") as? Double ?? 16
        spacing = defaults.string(forKey: "studio.ui.spacing") ?? "Comfortable"
        reduceMotion = defaults.object(forKey: "studio.ui.reduceMotion") as? Bool ?? false
        haptics = defaults.object(forKey: "studio.ui.haptics") as? Bool ?? true
    }

    var accentColor: Color { Color(hex: accentHex) }
    var backgroundColor: Color { Color(hex: backgroundHex) }
    var surfaceColor: Color { Color(hex: surfaceHex) }
    var textColor: Color { Color(hex: textHex) }
    var colorScheme: ColorScheme? { mode == "System" ? nil : (mode == "Light" ? .light : .dark) }
    var itemSpacing: CGFloat { spacing == "Compact" ? 8 : (spacing == "Spacious" ? 22 : 14) }
    var cardRadius: CGFloat { layoutStyle == "Sharp" ? 4 : (layoutStyle == "Pill" ? 28 : CGFloat(cornerRadius)) }
    var fontMultiplier: CGFloat { CGFloat(fontScale) }

    func applyPreset(_ value: String) {
        preset = value
        switch value {
        case "Ocean": accentHex = "#35A7FF"; backgroundHex = "#071522"; surfaceHex = "#102A3D"; textHex = "#EAF7FF"
        case "Violet": accentHex = "#B58CFF"; backgroundHex = "#120D1D"; surfaceHex = "#241A35"; textHex = "#F7F0FF"
        case "Crimson": accentHex = "#FF5268"; backgroundHex = "#180B10"; surfaceHex = "#30151E"; textHex = "#FFF0F2"
        case "Forest": accentHex = "#64D99A"; backgroundHex = "#09150F"; surfaceHex = "#17291F"; textHex = "#EFFBF3"
        case "Paper": accentHex = "#246BCE"; backgroundHex = "#F1F3F7"; surfaceHex = "#FFFFFF"; textHex = "#172033"
        case "Mono": accentHex = "#B9C0CC"; backgroundHex = "#101114"; surfaceHex = "#24262B"; textHex = "#F4F4F5"
        default: accentHex = "#28D7F2"; backgroundHex = "#090D16"; surfaceHex = "#172033"; textHex = "#F5F7FB"
        }
    }

    func reset() {
        applyPreset("Neon"); mode = "Dark"; fontScale = 1; cornerRadius = 16
        spacing = "Comfortable"; layoutStyle = "Cards"; reduceMotion = false; haptics = true
    }
}

extension Color {
    init(hex: String) {
        let value = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let number = UInt64(value, radix: 16) ?? 0x28D7F2
        self.init(.sRGB, red: Double((number >> 16) & 0xFF) / 255,
                  green: Double((number >> 8) & 0xFF) / 255,
                  blue: Double(number & 0xFF) / 255, opacity: 1)
    }

    var studioHex: String {
        let c = UIColor(self).resolvedColor(with: .current)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

struct AppearanceSettingsView: View {
    @EnvironmentObject private var appearance: StudioAppearance
    @Environment(\.dismiss) private var dismiss
    private let presets = ["Neon", "Ocean", "Violet", "Crimson", "Forest", "Paper", "Mono"]

    var body: some View {
        NavigationStack {
            Form {
                Section("Complete UI styles") {
                    Picker("Style preset", selection: Binding(get: { appearance.preset }, set: { appearance.applyPreset($0) })) {
                        ForEach(presets, id: \.self) { Text($0).tag($0) }
                    }
                    Picker("Layout style", selection: $appearance.layoutStyle) {
                        Text("Cards").tag("Cards"); Text("Flat / Minimal").tag("Flat"); Text("Glass panels").tag("Glass"); Text("Terminal").tag("Terminal"); Text("Sharp corners").tag("Sharp"); Text("Pill / Rounded").tag("Pill")
                    }
                    Picker("Appearance", selection: $appearance.mode) {
                        Text("System").tag("System"); Text("Dark").tag("Dark"); Text("Light").tag("Light")
                    }
                    Text("Style presets and layout modes change the workbench presentation. Custom colors below override individual colors.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Custom color palette") {
                    colorControl("Accent / buttons", hex: $appearance.accentHex)
                    colorControl("Background", hex: $appearance.backgroundHex)
                    colorControl("Cards / panels", hex: $appearance.surfaceHex)
                    colorControl("Main text", hex: $appearance.textHex)
                    HStack {
                        Text("Live preview")
                        Spacer()
                        Image("StudioLogo").resizable().scaledToFit().frame(height: 44)
                            .padding(10).background(appearance.surfaceColor, in: RoundedRectangle(cornerRadius: appearance.cardRadius))
                    }
                    Button("Reset palette to selected style") { appearance.applyPreset(appearance.preset) }
                }
                ProcessingSettingsSection()
                Section("Layout and readability") {
                    VStack(alignment: .leading) {
                        HStack { Text("Text size"); Spacer(); Text("\(Int(appearance.fontScale * 100))%") }
                        Slider(value: $appearance.fontScale, in: 0.8...1.35, step: 0.05)
                    }
                    VStack(alignment: .leading) {
                        HStack { Text("Corner roundness"); Spacer(); Text("\(Int(appearance.cornerRadius)) pt") }
                        Slider(value: $appearance.cornerRadius, in: 4...28, step: 1)
                    }
                    Picker("Content spacing", selection: $appearance.spacing) {
                        Text("Compact").tag("Compact"); Text("Comfortable").tag("Comfortable"); Text("Spacious").tag("Spacious")
                    }
                }
                Section("Behavior") {
                    Toggle("Reduce animations", isOn: $appearance.reduceMotion)
                    Toggle("Haptic feedback preference", isOn: $appearance.haptics)
                }
                Section {
                    Button("Reset every customization", role: .destructive) { appearance.reset() }
                } footer: { Text("Settings are saved on this device and apply across the workbench. Some system-provided controls retain Apple's native styling.") }
            }
            .scrollContentBackground(.hidden)
            .background(appearance.backgroundColor)
            .navigationTitle("Customize Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(appearance.accentColor)
        .preferredColorScheme(appearance.colorScheme)
    }

    private func colorControl(_ title: String, hex: Binding<String>) -> some View {
        ColorPicker(title, selection: Binding(get: { Color(hex: hex.wrappedValue) }, set: { hex.wrappedValue = $0.studioHex }), supportsOpacity: false)
    }
}

struct CharacterSamplePackView: View {
    let onSelect: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    private let files: [(String, String, String)] = [
        ("michael_de_santa.ydr", "Drawable / character model", "cube.transparent"),
        ("michael_de_santa.ytd", "Texture dictionary", "photo"),
        ("michael_de_santa.ybn", "Collision resource", "square.3.layers.3d"),
        ("michael_de_santa.ytyp", "Archetype definitions", "shippingbox")
    ]
    var body: some View {
        NavigationStack {
            List {
                Section("Michael De Santa • supplied character files") {
                    ForEach(files, id: \.0) { item in
                        Button {
                            if let url = Bundle.main.url(forResource: item.0, withExtension: nil, subdirectory: "Michael_De_Santa_Character") {
                                onSelect(url); dismiss()
                            }
                        } label: {
                            Label { VStack(alignment: .leading) { Text(item.0).font(.body.bold()); Text(item.1).font(.caption).foregroundStyle(.secondary) } } icon: { Image(systemName: item.2) }
                        }
                    }
                }
            }
            .navigationTitle("Character Sample Pack")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
