import SwiftUI

// The content is plain and has the colors of the system. Only controls that float above it are glass.

extension View {
    /// Liquid Glass, or a material before iOS 26.
    @ViewBuilder func glass(in shape: some Shape, tint: Color? = nil, isInteractive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.tint(tint).interactive(isInteractive), in: shape)
        } else {
            background(tint ?? .clear, in: shape).background(.ultraThinMaterial, in: shape)
        }
    }

    @ViewBuilder func glassButton() -> some View {
        if #available(iOS 26, *) { buttonStyle(.glass) } else { buttonStyle(.bordered) }
    }

    @ViewBuilder func prominentGlassButton() -> some View {
        if #available(iOS 26, *) { buttonStyle(.glassProminent) } else { buttonStyle(.borderedProminent) }
    }

    /// Controls below a list, which fades out before it gets to them. Glass would show what is left of it.
    func floatingBelow<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        mask(BottomFade()).safeAreaInset(edge: .bottom, content: bar)
    }
}

extension Color {
    /// Keeps white signs readable on glass above a white Windows app.
    static let glassShade = Color.black.opacity(0.45)
    /// Behind lists and icons.
    static let page = Color(.systemGroupedBackground)
    static let tile = Color(.secondarySystemGroupedBackground)
}

private struct BottomFade: View {
    /// Less than the list keeps free there, so that its last line is never dimmed.
    private let length: CGFloat = 14

    var body: some View {
        GeometryReader { proxy in
            // The controls are a part of the safe area.
            let bottom = proxy.safeAreaInsets.bottom
            VStack(spacing: 0) {
                Color.black
                LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .clear, location: length / (bottom + length))],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: bottom + length)
            }
            .ignoresSafeArea()
        }
    }
}

/// Gives way a little under the finger.
struct PressedTile: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}
