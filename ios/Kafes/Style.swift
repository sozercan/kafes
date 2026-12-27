import SwiftUI

// The look of Kafes comes from its icon: panes of glass in blue light, one of them mint and tilted.

extension Color {
    fileprivate init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    static let sky = Color(hex: 0x24B8EF)
    static let azure = Color(hex: 0x1275EB)
    static let indigoGlass = Color(hex: 0x2535B9)
    static let aqua = Color(hex: 0x3DE9E8)
    static let mintGlass = Color(hex: 0x68FFDF)
    /// Keeps white signs readable on glass, also above a white Windows app.
    static let nightGlass = Color(hex: 0x0B1440)
}

/// The light behind everything, which gives the glass above it something to bend.
struct Backdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let isDark = scheme == .dark
        GeometryReader { proxy in
            let length = max(proxy.size.width, proxy.size.height)
            ZStack {
                LinearGradient(colors: isDark ? [Color(hex: 0x0B1440), Color(hex: 0x050818)] : [Color(hex: 0xF4FAFF), Color(hex: 0xD9E9FF)],
                               startPoint: .top, endPoint: .bottom)
                glow(.azure, isDark ? 0.55 : 0.22, at: UnitPoint(x: 0, y: 0.05), length * 0.6)
                glow(.aqua, isDark ? 0.3 : 0.38, at: UnitPoint(x: 1, y: -0.05), length * 0.5)
                glow(.indigoGlass, isDark ? 0.5 : 0.12, at: UnitPoint(x: 0.9, y: 1.05), length * 0.6)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func glow(_ color: Color, _ strength: Double, at center: UnitPoint, _ radius: CGFloat) -> some View {
        RadialGradient(colors: [color.opacity(strength), color.opacity(0)], center: center, startRadius: 0, endRadius: radius)
    }
}

/// The four panes of the icon. The mint one turns while Kafes works on something.
struct PaneMark: View {
    let size: CGFloat
    var isWorking = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var turns = false

    var body: some View {
        let side = size * 0.44
        let far = size - side
        ZStack(alignment: .topLeading) {
            pane(side)
            pane(side).offset(y: far)
            pane(side).offset(x: far, y: far)
            RoundedRectangle(cornerRadius: side * 0.24, style: .continuous)
                .fill(Color.mintGlass)
                .frame(width: side, height: side)
                // A square looks the same after a quarter turn, so this goes on without a jump.
                .rotationEffect(.degrees(turns ? 102 : 12))
                .animation(turns ? .easeInOut(duration: 1.2).repeatForever(autoreverses: false) : .default, value: turns)
                .offset(x: far, y: 0)
        }
        .frame(width: size, height: size, alignment: .topLeading)
        .onAppear { turns = isWorking && !reducesMotion }
        .onChange(of: isWorking && !reducesMotion) { _, turns in self.turns = turns }
        .accessibilityHidden(true)
    }

    private func pane(_ side: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: side * 0.24, style: .continuous).fill(.white).frame(width: side, height: side)
    }
}

extension View {
    /// Liquid Glass, or a material before iOS 26. For what floats above the content, not for the content.
    @ViewBuilder func glass(in shape: some Shape, tint: Color? = nil, isInteractive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.tint(tint).interactive(isInteractive), in: shape)
        } else {
            background(tint ?? .clear, in: shape).background(.ultraThinMaterial, in: shape).overlay(shape.stroke(.white.opacity(0.25), lineWidth: 0.5))
        }
    }

    /// For the one thing to do next.
    @ViewBuilder func prominentGlassButton() -> some View {
        if #available(iOS 26, *) { buttonStyle(.glassProminent) } else { buttonStyle(.borderedProminent) }
    }

    /// Controls at an edge of a list, which fades out before it gets to them. While there are none, it
    /// goes on to the edge of the screen.
    func floating<Bar: View>(at edge: VerticalEdge, isShown: Bool = true, @ViewBuilder _ bar: () -> Bar) -> some View {
        mask(EdgeFade(covered: isShown ? edge : nil).animation(.snappy, value: isShown)).safeAreaInset(edge: edge, content: bar)
    }

    @ViewBuilder func glassButton() -> some View {
        if #available(iOS 26, *) { buttonStyle(.glass) } else { buttonStyle(.bordered) }
    }
}

/// Hides a list bit by bit at both ends.
private struct EdgeFade: View {
    /// Where controls are, which are a part of the safe area. Glass would show what is left of the list.
    let covered: VerticalEdge?
    /// Less than the lists keep free there, so that their first and last lines are never dimmed.
    private let lengths: (top: CGFloat, bottom: CGFloat) = (14, 8)

    var body: some View {
        GeometryReader { proxy in
            let (top, bottom) = (proxy.safeAreaInsets.top, proxy.safeAreaInsets.bottom)
            VStack(spacing: 0) {
                fade(top, covered == .top ? lengths.top : nil)
                Color.black
                fade(bottom, covered == .bottom ? lengths.bottom : nil).scaleEffect(y: -1)
            }
            .ignoresSafeArea()
        }
    }

    /// From nothing to all of the list, over `length` before the controls, or else up to the edge.
    private func fade(_ inset: CGFloat, _ length: CGFloat?) -> some View {
        let height = inset + (length ?? 0)
        let start = length == nil ? 0.4 : inset / max(height, 1)
        return LinearGradient(stops: [.init(color: .clear, location: start), .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom)
            .frame(height: height)
    }
}
