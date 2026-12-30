import SwiftUI

/// One scene, with up to two independent Windows apps. Changing posture changes
/// the frames, never the identity of the canvases or their first responder.
struct WorkspaceView: View {
    @ObservedObject var appWindow: AppWindow
    let layout: SessionLayout
    let size: CGSize
    @EnvironmentObject private var connection: Connection
    @Environment(\.displayScale) private var scale
    @State private var fraction: CGFloat = 0.5
    @GestureState private var translation: CGFloat = 0
    @State private var thumbPad = false

    private var canSplit: Bool {
        !connection.isDesktop && (appWindow.companion != nil || connection.appWindows.count == 1)
    }

    var body: some View {
        let other = appWindow.companion
        let active = other.flatMap { $0 === connection.focused ? $0 : nil } ?? appWindow
        let available = layout.split(at: fraction + translation / max(1, layout.canvas.width))
        let split = other != nil && !appWindow.expanded ? available : nil
        let thumb = layout.trackpad == nil && layout.canvas.width < 560 && layout.canvas.height > 400
        let pad = thumb && thumbPad ? layout.canvas.divided(atDistance: min(220, layout.canvas.height * 0.32), from: .maxYEdge).slice : layout.trackpad
        let single = thumb && thumbPad ? CGRect(x: layout.canvas.minX, y: layout.canvas.minY, width: layout.canvas.width,
                                               height: layout.canvas.height - (pad?.height ?? 0)) : layout.canvas
        ZStack(alignment: .topLeading) {
            Color.black
            pane(appWindow, in: split?.left ?? single, visible: split != nil || active === appWindow,
                 split: split != nil, canSplit: available != nil && canSplit, pad: pad, thumb: thumb)
            if let other {
                pane(other, in: split?.right ?? single, visible: split != nil || active === other,
                     split: split != nil, canSplit: available != nil && canSplit, pad: pad, thumb: thumb)
                    .id(other.id)
            }
            if let split { divider(split.divider) }
        }
        .frame(width: size.width, height: size.height)
        .onChange(of: layout.crease != nil && canSplit && connection.phase == .connected, initial: true) { _, book in
            if book && appWindow.companion == nil { connection.split(appWindow) }
        }
        .onChange(of: layout) { _, _ in
            // A drag must not land in a different window after the coordinate system changes.
            appWindow.canvas?.releaseInput()
            other?.canvas?.releaseInput()
        }
    }

    private func pane(_ window: AppWindow, in frame: CGRect, visible: Bool, split: Bool,
                      canSplit: Bool, pad: CGRect?, thumb: Bool) -> some View {
        let pixels = PixelSize(width: frame.width * scale, height: frame.height * scale)
        let bounds = split ? CGRect(origin: .zero, size: frame.size) : frame
        return SessionView(appWindow: window, frame: bounds, size: split ? frame.size : size,
                           pad: pad, split: split, canSplit: canSplit, thumbPad: thumb ? $thumbPad : nil,
                           visible: visible)
            .overlay {
                if split && connection.focused === window {
                    Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
                }
            }
            .clipped()
            .offset(x: split ? frame.minX : 0, y: split ? frame.minY : 0)
            .opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible)
            .onChange(of: visible ? pixels : nil, initial: true) { _, value in
                if let value { connection.resize(window, to: value) }
            }
    }

    private func divider(_ frame: CGRect) -> some View {
        Capsule().fill(.secondary).frame(width: 4, height: 44)
            .frame(width: max(36, frame.width), height: 88).contentShape(Rectangle())
            .onTapGesture(count: 2) { appWindow.expanded = true }
            .gesture(DragGesture().updating($translation) { drag, offset, _ in
                if layout.crease == nil { offset = drag.translation.width }
            }.onEnded { drag in
                guard layout.crease == nil, let new = layout.split(at: fraction + drag.translation.width / layout.canvas.width) else { return }
                fraction = (new.divider.midX - layout.canvas.minX) / layout.canvas.width
            })
            .position(x: frame.midX, y: frame.midY)
            .accessibilityLabel("Expand focused app").accessibilityAddTraits(.isButton)
            .accessibilityAction { appWindow.expanded = true }
    }
}
