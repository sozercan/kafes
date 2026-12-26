import CKafes
import Foundation

// What the core reports about windows. The iOS app compiles this file too.

struct RemoteWindowInfo: Codable, Equatable {
    static let showMinimized = UInt32(KAFES_SHOW_MINIMIZED)

    var id: UInt32
    var ownerID: UInt32
    var style: UInt32
    var extendedStyle: UInt32
    var showState: UInt32
    var title: String
    var frame: KafesRect
    /// The part to show; `nil` while the window is hidden or minimized.
    var visible: KafesRect?

    var isMinimized: Bool { showState == Self.showMinimized && !isTransient }

    var isMaximized: Bool { showState == UInt32(KAFES_SHOW_MAXIMIZED) }
    var canMinimize: Bool { style & 0x0002_0000 != 0 } // WS_MINIMIZEBOX
    var canMaximize: Bool { style & 0x0001_0000 != 0 } // WS_MAXIMIZEBOX
    var canResize: Bool { style & 0x0004_0000 != 0 } // WS_THICKFRAME

    /// Menus, tooltips and dropdowns: shown above everything and never focused.
    var isTransient: Bool {
        let popup: UInt32 = 0x8000_0000
        let caption: UInt32 = 0x00C0_0000
        let toolWindow: UInt32 = 0x0000_0080
        let noActivate: UInt32 = 0x0800_0000
        let hasCaption = style & caption == caption
        let ownedPopup = style & popup != 0 && ownerID != 0
        return extendedStyle & noActivate != 0 || (!hasCaption && (extendedStyle & toolWindow != 0 || ownedPopup))
    }
}

enum RemoteCursor: Codable, Equatable {
    case standard
    case hidden
    case bitmap(width: Int, height: Int, hotspotX: Int, hotspotY: Int, rgba: Data)

    init?(_ cursor: KafesCursor) {
        switch Int(cursor.kind) {
        case KAFES_CURSOR_HIDDEN: self = .hidden
        case KAFES_CURSOR_BITMAP:
            guard let rgba = cursor.rgba else { return nil }
            self = .bitmap(width: Int(cursor.width), height: Int(cursor.height),
                           hotspotX: Int(cursor.hotspot_x), hotspotY: Int(cursor.hotspot_y),
                           rgba: Data(bytes: rgba, count: cursor.rgba_len))
        default: self = .standard
        }
    }
}

extension KafesRect: @retroactive Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.x == rhs.x && lhs.y == rhs.y && lhs.width == rhs.width && lhs.height == rhs.height
    }
}

extension KafesRect: @retroactive Codable {
    private enum CodingKeys: String, CodingKey {
        case x, y, width, height
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            x: try container.decode(Int32.self, forKey: .x),
            y: try container.decode(Int32.self, forKey: .y),
            width: try container.decode(UInt32.self, forKey: .width),
            height: try container.decode(UInt32.self, forKey: .height)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
    }
}
