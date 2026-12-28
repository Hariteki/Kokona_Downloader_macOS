import SwiftUI
import AppKit
import KokonaCore

/// 主题配色：深色原色，加浅色模式专用的加深强调色与填充色（保证浅底可读）。
struct AppThemeDefinition: Identifiable {
    let id: String
    let name: String
    let accentHex: String
    let lightAccentHex: String
    let lightFillHex: String
}

enum AppThemes {
    static let builtIn: [AppThemeDefinition] = [
        AppThemeDefinition(id: "system", name: "跟随系统", accentHex: "0078D4", lightAccentHex: "0F63B8", lightFillHex: "0F63B8"),
        AppThemeDefinition(id: "orchid", name: "星岚紫", accentHex: "8B7CF7", lightAccentHex: "5947D6", lightFillHex: "5947D6"),
        AppThemeDefinition(id: "ocean", name: "海雾青", accentHex: "35BCCB", lightAccentHex: "0B6B7A", lightFillHex: "0B6B7A"),
        AppThemeDefinition(id: "sakura", name: "樱花粉", accentHex: "F472B6", lightAccentHex: "B02563", lightFillHex: "B02563"),
        AppThemeDefinition(id: "sunset", name: "落日橙", accentHex: "F97316", lightAccentHex: "A83E08", lightFillHex: "A83E08"),
        AppThemeDefinition(id: "forest", name: "松翠绿", accentHex: "2FBF8F", lightAccentHex: "0B6E4C", lightFillHex: "0B6E4C"),
        AppThemeDefinition(id: "crimson", name: "绯红", accentHex: "EF4444", lightAccentHex: "B82A2A", lightFillHex: "B82A2A"),
        AppThemeDefinition(id: "amber", name: "琥珀金", accentHex: "F5B944", lightAccentHex: "8A5206", lightFillHex: "8A5206")
    ]

    static func find(_ id: String?) -> AppThemeDefinition {
        guard let id, let hit = builtIn.first(where: { $0.id.lowercased() == id.lowercased() }) else {
            return builtIn[0]
        }
        return hit
    }

    static func accentBaseColor(id: String?) -> Color {
        let def = find(id)
        if def.id == "system" { return Color(nsColor: .controlAccentColor) }
        return Color(hex: def.accentHex)
    }

    /// 强调色：文字/图标/进度条/选中态；浅色模式返回更深色值。
    static func accentColor(id: String?, scheme: ColorScheme) -> Color {
        let def = find(id)
        if scheme == .dark {
            if def.id == "system" { return Color(nsColor: .controlAccentColor) }
            return Color(hex: def.accentHex)
        }
        return Color(hex: def.lightAccentHex)
    }

    static func accentFillColor(id: String?, scheme: ColorScheme) -> Color {
        let def = find(id)
        if scheme == .dark {
            if def.id == "system" { return Color(nsColor: .controlAccentColor) }
            return Color(hex: def.accentHex)
        }
        return Color(hex: def.lightFillHex)
    }

    static func swatchColor(_ def: AppThemeDefinition) -> Color {
        if def.id == "system" { return Color(nsColor: .controlAccentColor) }
        return Color(hex: def.accentHex)
    }

    /// 放在主题色实底上的文字颜色：取黑/白里对比度更高的一个。
    static func onAccentColor(id: String?, scheme: ColorScheme) -> Color {
        let def = find(id)
        let hex = scheme == .dark ? def.accentHex : def.lightFillHex
        if def.id == "system" { return .white }
        guard let rgb = rgbComponents(hex) else { return .white }
        let lum = relativeLuminance(rgb)
        let onWhite = 1.05 / (lum + 0.05)
        let onBlack = (lum + 0.05) / 0.05
        return onBlack > onWhite ? Color.black.opacity(0.88) : .white
    }

    private static func rgbComponents(_ hex: String) -> (Double, Double, Double)? {
        var value: UInt64 = 0
        guard Scanner(string: hex).scanHexInt64(&value), hex.count == 6 else { return nil }
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    private static func relativeLuminance(_ rgb: (Double, Double, Double)) -> Double {
        func channel(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * channel(rgb.0) + 0.7152 * channel(rgb.1) + 0.0722 * channel(rgb.2)
    }
}

enum AppSemanticColors {
    static func warning(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .orange : Color(hex: "A14A0A")
    }
    static func success(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .green : Color(hex: "0B7A4B")
    }
    static func danger(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .red : Color(hex: "B3261E")
    }
    static func info(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .blue : Color(hex: "0B63B5")
    }
    static func muted(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .secondary : Color(hex: "5A6472")
    }
}

/// 文字层级色：浅色下 .secondary 对比不足，用加深的半透明黑保证 ≥4.5:1。
enum AppTextColors {
    static func secondary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.secondary : Color.black.opacity(0.72)
    }
    static func tertiary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.56) : Color.black.opacity(0.52)
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        var value: UInt64 = 0
        Scanner(string: s).scanHexInt64(&value)
        let r, g, b: Double
        if s.count == 6 {
            r = Double((value >> 16) & 0xFF) / 255.0
            g = Double((value >> 8) & 0xFF) / 255.0
            b = Double(value & 0xFF) / 255.0
        } else {
            r = 0.5; g = 0.5; b = 0.5
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }

    init(light: String, dark: String, scheme: ColorScheme) {
        self.init(hex: scheme == .dark ? dark : light)
    }
}

struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

enum AppWindowMetrics {
    static let width: CGFloat = 620
    static let height: CGFloat = 440
}

/// 应用背景：标准材质 + 主题色氛围光，供顶层玻璃控件折射。
struct AppBackdrop: View {
    let accent: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            if scheme == .light {
                LinearGradient(colors: [Color(hex: "F2EFF4"), Color(hex: "E4DFE8")],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [accent.opacity(0.16), .clear],
                               center: .topLeading, startRadius: 20, endRadius: 560)
                RadialGradient(colors: [accent.opacity(0.10), .clear],
                               center: .bottomTrailing, startRadius: 30, endRadius: 600)
                LinearGradient(colors: [Color.black.opacity(0.03), Color.black.opacity(0.0)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                VisualEffectBackground(material: .underWindowBackground, blendingMode: .behindWindow)
                RadialGradient(colors: [accent.opacity(0.24), .clear],
                               center: .topLeading, startRadius: 30, endRadius: 560)
                RadialGradient(colors: [accent.opacity(0.12), .clear],
                               center: .bottomTrailing, startRadius: 40, endRadius: 600)
                LinearGradient(colors: [Color.black.opacity(0.30), Color.black.opacity(0.12)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Liquid Glass 兼容封装（macOS 26+ 真 Liquid Glass，旧系统回退标准材质）

/// 把多个 Liquid Glass 效果放进同一容器，获得正确混合与形变（macOS 26+）。
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing, content: content)
        } else {
            content()
        }
    }
}

struct GlassPillModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var tint: Color? = nil
    var interactive: Bool = false
    var fallbackFill: Color? = nil
    var fallbackStroke: Color? = nil

    @available(macOS 26.0, *)
    private func resolvedGlass() -> Glass {
        var glass: Glass = .regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(resolvedGlass(), in: Capsule())
        } else {
            content
                .background(Capsule().fill(fallbackFill ?? tint ?? Color.primary.opacity(scheme == .dark ? 0.14 : 0.06)))
                .overlay(Capsule().strokeBorder(fallbackStroke ?? Color.primary.opacity(scheme == .dark ? 0.14 : 0.08), lineWidth: 1))
        }
    }
}

struct GlassRoundedModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat = 16
    var tint: Color? = nil
    var interactive: Bool = false
    var fallbackFill: Color? = nil

    @available(macOS 26.0, *)
    private func resolvedGlass() -> Glass {
        var glass: Glass = .regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(resolvedGlass(), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            content
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(.regularMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.14 : 0.08), lineWidth: 1)
                )
        }
    }
}

extension View {
    func glassPill(tint: Color? = nil, interactive: Bool = false,
                   fallbackFill: Color? = nil, fallbackStroke: Color? = nil) -> some View {
        modifier(GlassPillModifier(tint: tint, interactive: interactive,
                                   fallbackFill: fallbackFill, fallbackStroke: fallbackStroke))
    }

    func glassRounded(radius: CGFloat = 16, tint: Color? = nil, interactive: Bool = false,
                      fallbackFill: Color? = nil) -> some View {
        modifier(GlassRoundedModifier(radius: radius, tint: tint, interactive: interactive, fallbackFill: fallbackFill))
    }

    /// 主操作按钮（实心主题色胶囊）；foreground 传 nil 时自动挑选对比度更高的黑/白墨色。
    func primaryActionStyle(color: Color, foreground: Color? = nil) -> some View {
        modifier(PrimaryActionButtonModifier(color: color, foregroundOverride: foreground))
    }

    func secondaryActionStyle(color: Color? = nil) -> some View {
        modifier(SecondaryActionButtonModifier(color: color))
    }

    /// 常规胶囊小按钮：扁平着色底 + 描边，不使用液态玻璃材质（用于设置页行内操作）。
    func compactCapsuleButtonStyle(color: Color) -> some View {
        self.buttonStyle(CompactCapsuleButtonStyle(color: color))
    }

    func glassIconButtonStyle(tint: Color? = nil, size: CGFloat = 30) -> some View {
        self.buttonStyle(GlassIconButtonStyle(tint: tint, size: size))
    }

    /// 内容层卡片：macOS 26+ 用标准材质（HIG 不建议内容层用 Liquid Glass），旧系统用纯色填充。
    func cardStyle(radius: CGFloat = 14, emphasized: Bool = false, accent: Color = .accentColor, showShadow: Bool = true) -> some View {
        modifier(CardBackground(radius: radius, emphasized: emphasized, accent: accent, showShadow: showShadow))
    }
}

struct CardBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat = 14
    var emphasized: Bool = false
    var accent: Color = .accentColor
    var showShadow: Bool = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(.thinMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(emphasized ? accent.opacity(0.88)
                                                 : (scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)),
                                      lineWidth: emphasized ? 1.4 : 1)
                )
                .shadow(color: showShadow ? Color.black.opacity(scheme == .dark ? 0.18 : 0.06) : .clear,
                        radius: showShadow ? 10 : 0, x: 0, y: showShadow ? 4 : 0)
        } else {
            content
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(scheme == .dark ? Color.white.opacity(emphasized ? 0.09 : 0.055)
                                              : Color.white.opacity(emphasized ? 0.92 : 0.72))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(emphasized ? accent.opacity(0.75)
                                                 : (scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)),
                                      lineWidth: emphasized ? 1.2 : 1)
                )
        }
    }
}

// MARK: - 回退按钮样式（macOS 13–15）

// MARK: - 系统 Liquid Glass 按钮样式（macOS 26+）

/// 深色模式提亮有色按钮前景（与白色混合），避免和有色玻璃底混在一起。
private func brightenedGlassForeground(_ color: Color, scheme: ColorScheme, amount: CGFloat = 0.36) -> Color {
    guard scheme == .dark, let ns = NSColor(color).usingColorSpace(.sRGB) else { return color }
    let r = ns.redComponent + (1 - ns.redComponent) * amount
    let g = ns.greenComponent + (1 - ns.greenComponent) * amount
    let b = ns.blueComponent + (1 - ns.blueComponent) * amount
    return Color(.sRGB, red: r, green: g, blue: b, opacity: ns.alphaComponent)
}

@available(macOS 26.0, *)
private struct GlassTintedCapsuleButtonStyle: ButtonStyle {
    let color: Color
    let weight: Font.Weight
    var tintOpacity: Double = 0.12
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: weight))
            .foregroundStyle(brightenedGlassForeground(color, scheme: scheme, amount: 0.58))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .glassEffect(.regular.tint(color.opacity(tintOpacity)).interactive(), in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1.0) : (scheme == .dark ? 0.50 : 0.42))
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

/// 主操作按钮：实心主题色胶囊 + 自动对比的墨色文字，和次按钮一眼可分。
private struct PrimaryActionButtonStyle: ButtonStyle {
    let fill: Color
    let foreground: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(fill.opacity(configuration.isPressed ? 0.84 : 1.0))
                    .overlay(Capsule().strokeBorder(foreground.opacity(0.10), lineWidth: 1))
            )
            .opacity(isEnabled ? 1.0 : (scheme == .dark ? 0.50 : 0.42))
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

private struct PrimaryActionButtonModifier: ViewModifier {
    let color: Color
    var foregroundOverride: Color? = nil
    @Environment(\.colorScheme) private var scheme

    private var ink: Color {
        if let foregroundOverride { return foregroundOverride }
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return .white }
        func channel(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let lum = 0.2126 * channel(ns.redComponent) + 0.7152 * channel(ns.greenComponent) + 0.0722 * channel(ns.blueComponent)
        let onWhite = 1.05 / (lum + 0.05)
        let onBlack = (lum + 0.05) / 0.05
        return onBlack > onWhite ? Color.black.opacity(0.88) : .white
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        content.buttonStyle(PrimaryActionButtonStyle(fill: color, foreground: ink))
    }
}

/// 常规胶囊小按钮：扁平着色底 + 细描边，不使用液态玻璃材质。
struct CompactCapsuleButtonStyle: ButtonStyle {
    let color: Color
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let foreground = brightenedGlassForeground(color, scheme: scheme, amount: 0.42)
        return configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(color.opacity(configuration.isPressed ? 0.26 : 0.14))
            )
            .overlay(
                Capsule().strokeBorder(color.opacity(0.30), lineWidth: 1)
            )
            .opacity(isEnabled ? 1.0 : (scheme == .dark ? 0.45 : 0.40))
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

private struct SecondaryActionButtonModifier: ViewModifier {
    let color: Color?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if let color {
                content.buttonStyle(GlassTintedCapsuleButtonStyle(color: color, weight: .medium))
            } else {
                content.buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .font(.system(size: 13, weight: .medium))
            }
        } else {
            content.buttonStyle(SoftButtonStyle(color: color))
        }
    }
}

struct AccentButtonStyle: ButtonStyle {
    var color: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(brightenedGlassForeground(color, scheme: scheme, amount: 0.58))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Capsule().fill(color.opacity(configuration.isPressed ? 0.18 : 0.10))
                    )
                    .overlay(
                        Capsule().strokeBorder(color.opacity(0.22), lineWidth: 1)
                    )
            )
            .opacity(isEnabled ? 1.0 : 0.42)
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

struct SoftButtonStyle: ButtonStyle {
    var color: Color? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let foreground = color.map { brightenedGlassForeground($0, scheme: scheme, amount: 0.58) }
            ?? (scheme == .dark ? Color.primary.opacity(1.0) : Color.black)
        return configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(foreground.opacity(isEnabled ? 1.0 : (scheme == .dark ? 0.55 : 0.42)))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background {
                if let color {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay(
                            Capsule().fill(color.opacity(configuration.isPressed ? 0.16 : 0.08))
                        )
                        .overlay(
                            Capsule().strokeBorder(color.opacity(0.18), lineWidth: 1)
                        )
                } else {
                    Capsule()
                        .fill(scheme == .dark
                              ? Color.white.opacity(configuration.isPressed ? 0.16 : 0.09)
                              : Color.black.opacity(configuration.isPressed ? 0.12 : 0.06))
                }
            }
            .opacity(isEnabled ? 1.0 : (scheme == .dark ? 0.50 : 0.42))
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

struct IconButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    var tint: Color?
    var size: CGFloat = 30

    func makeBody(configuration: Configuration) -> some View {
        let foreground = tint.map { brightenedGlassForeground($0, scheme: scheme) }
            ?? (scheme == .dark ? Color.primary.opacity(0.95) : Color.black)
        return configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(foreground)
            .frame(width: size, height: size)
            .opacity(isEnabled ? 1.0 : (scheme == .dark ? 0.50 : 0.42))
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.72), value: configuration.isPressed)
            .background(
                Circle().fill(tint.map { $0.opacity(configuration.isPressed ? 0.22 : 0.12) }
                              ?? (scheme == .dark
                                  ? Color.white.opacity(configuration.isPressed ? 0.18 : 0.08)
                                  : Color.black.opacity(configuration.isPressed ? 0.12 : 0.05)))
            )
            .contentShape(Circle())
    }
}

/// 圆形图标按钮：macOS 26+ 用交互式玻璃，旧系统回退圆形浅底。
struct GlassIconButtonStyle: ButtonStyle {
    var tint: Color? = nil
    var size: CGFloat = 30
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    @available(macOS 26.0, *)
    private func resolvedGlass() -> Glass {
        var glass: Glass = .regular
        if let tint { glass = glass.tint(tint.opacity(0.20)) }
        return glass.interactive()
    }

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if #available(macOS 26.0, *) {
            let foreground = tint.map { brightenedGlassForeground($0, scheme: scheme) }
                ?? (scheme == .dark ? Color.primary.opacity(0.96) : Color.black)
            configuration.label
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .glassEffect(resolvedGlass(), in: Circle())
                .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1.0) : (scheme == .dark ? 0.50 : 0.42))
                .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
                .animation(.spring(response: 0.25, dampingFraction: 0.72), value: configuration.isPressed)
        } else {
            IconButtonStyle(tint: tint, size: size).makeBody(configuration: configuration)
        }
    }
}
