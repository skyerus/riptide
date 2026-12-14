import CoreGraphics
import Foundation

public struct RemoteBrowserViewport: Codable, Equatable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let scale: Double?

    public init(width: Int, height: Int, scale: Double? = nil) {
        self.width = width
        self.height = height
        self.scale = scale
    }

    public static func contentRect(for size: CGSize, in bounds: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, !bounds.isEmpty else { return bounds }
        let ratio = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * ratio, height = size.height * ratio
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }
}

public struct RemoteBrowserTab: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let index: Int
    public let title: String
    public let url: String
    public let active: Bool

    public init(id: String, index: Int, title: String, url: String, active: Bool) {
        self.id = id
        self.index = index
        self.title = title
        self.url = url
        self.active = active
    }

    public var displayHost: String {
        RemoteBrowserAddressFormatter.displayHost(for: url) ?? title
    }
}

public struct RemoteBrowserFocusedInput: Codable, Equatable, Hashable, Sendable {
    public let kind: String
    public let label: String

    public let token: String?

    public init(kind: String, label: String = "", token: String? = nil) {
        self.token = token
        self.kind = kind
        self.label = label
    }

    public var isPassword: Bool {
        kind.lowercased() == "password"
    }

    public var isEmail: Bool {
        kind.lowercased() == "email"
    }

    public var isURL: Bool {
        kind.lowercased() == "url"
    }

    public var isNumeric: Bool {
        let lower = kind.lowercased()
        return lower == "number" || lower == "tel"
    }
}

public struct RemoteBrowserPageState: Codable, Equatable, Hashable, Sendable {
    public var url: String
    public var title: String
    public var canGoBack: Bool
    public var canGoForward: Bool
    public var tabs: [RemoteBrowserTab]
    public var focusedInput: RemoteBrowserFocusedInput?

    private enum CodingKeys: String, CodingKey {
        case url
        case title
        case canGoBack = "can_go_back"
        case canGoForward = "can_go_forward"
        case tabs
        case focusedInput = "focused_input"
    }

    public init(
        url: String = "",
        title: String = "VPS Browser",
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        tabs: [RemoteBrowserTab] = [],
        focusedInput: RemoteBrowserFocusedInput? = nil
    ) {
        self.url = url
        self.title = title
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.tabs = tabs
        self.focusedInput = focusedInput
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? "VPS Browser"
        self.canGoBack = try container.decodeIfPresent(Bool.self, forKey: .canGoBack) ?? false
        self.canGoForward = try container.decodeIfPresent(Bool.self, forKey: .canGoForward) ?? false
        self.tabs = try container.decodeIfPresent([RemoteBrowserTab].self, forKey: .tabs) ?? []
        self.focusedInput = try container.decodeIfPresent(RemoteBrowserFocusedInput.self, forKey: .focusedInput)
    }

    public var displayHost: String {
        RemoteBrowserAddressFormatter.displayHost(for: url) ?? (title.isEmpty ? "VPS Browser" : title)
    }

    public var isSecure: Bool {
        url.lowercased().hasPrefix("https://")
    }
}

public struct RemoteBrowserTouch: Codable, Sendable, Equatable {
    public let id: Int
    public let x: Double
    public let y: Double

    public init(id: Int, x: Double, y: Double) {
        self.id = id
        self.x = min(max(x, 0), 1)
        self.y = min(max(y, 0), 1)
    }
}

public struct RemoteBrowserFramePatch: Codable, Sendable, Equatable {
    public let x: Int
    public let y: Int
    public let w: Int
    public let h: Int
    public let data: String

    public init(x: Int, y: Int, w: Int, h: Int, data: String) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.data = data
    }
}

public struct RemoteBrowserCookie: Codable, Sendable, Equatable {
    public let name: String
    public let value: String
    public let domain: String
    public let path: String
    public let secure: Bool
    public let httpOnly: Bool
    public let expires: Double?
    public let sameSite: String?

    private enum CodingKeys: String, CodingKey {
        case name, value, domain, path, secure, expires
        case httpOnly = "http_only"
        case sameSite = "same_site"
    }

    public init(
        name: String,
        value: String,
        domain: String,
        path: String = "/",
        secure: Bool = false,
        httpOnly: Bool = false,
        expires: Double? = nil,
        sameSite: String? = nil
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.secure = secure
        self.httpOnly = httpOnly
        self.expires = expires
        self.sameSite = sameSite
    }
}

public struct RemoteBrowserCommand: Encodable, Sendable {
    public let command: String
    public var mode: String?
    public var layout: String?
    public var viewport: RemoteBrowserViewport?
    public var url: String?
    public var sdp: String?
    public var x: Double?
    public var y: Double?
    public var dx: Double?
    public var dy: Double?
    public var fromX: Double?
    public var fromY: Double?
    public var toX: Double?
    public var toY: Double?
    public var text: String?
    public var sensitive: Bool?
    public var key: String?
    public var count: Int?
    public var modifiers: [String]?
    public var tabID: String?
    public var index: Int?
    public var direction: String?
    public var touchVersion: Int?
    public var frameEncoding: String?
    public var frameID: Int?
    public var focusToken: String?
    public var phase: String?
    public var points: [RemoteBrowserTouch]?
    public var elapsed: Double?
    public var dialogID: String?
    public var accept: Bool?
    public var urls: [String]?
    public var cookies: [RemoteBrowserCookie]?

    private enum CodingKeys: String, CodingKey {
        case command, mode, layout, viewport, url, sdp, x, y, dx, dy
        case fromX = "from_x"
        case fromY = "from_y"
        case toX = "to_x"
        case toY = "to_y"
        case text, sensitive, key, count, modifiers
        case tabID = "tab_id"
        case index, direction, phase, points, elapsed
        case touchVersion = "touch_version"
        case frameEncoding = "frame_encoding"
        case frameID = "frame_id"
        case focusToken = "focus_token"
        case dialogID = "dialog_id"
        case accept, urls, cookies
    }

    public init(
        command: String,
        mode: String? = nil,
        layout: String? = nil,
        viewport: RemoteBrowserViewport? = nil,
        url: String? = nil,
        sdp: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        dx: Double? = nil,
        dy: Double? = nil,
        fromX: Double? = nil,
        fromY: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        text: String? = nil,
        sensitive: Bool? = nil,
        key: String? = nil,
        count: Int? = nil,
        modifiers: [String]? = nil,
        tabID: String? = nil,
        index: Int? = nil,
        direction: String? = nil,
        touchVersion: Int? = nil,
        frameEncoding: String? = nil,
        frameID: Int? = nil,
        focusToken: String? = nil,
        phase: String? = nil,
        points: [RemoteBrowserTouch]? = nil,
        elapsed: Double? = nil
    ) {
        self.command = command
        self.mode = mode
        self.layout = layout
        self.viewport = viewport
        self.url = url
        self.sdp = sdp
        self.x = x
        self.y = y
        self.dx = dx
        self.dy = dy
        self.fromX = fromX
        self.fromY = fromY
        self.toX = toX
        self.toY = toY
        self.text = text
        self.sensitive = sensitive
        self.key = key
        self.count = count
        self.modifiers = modifiers
        self.tabID = tabID
        self.index = index
        self.direction = direction
        self.touchVersion = touchVersion
        self.frameEncoding = frameEncoding
        self.frameID = frameID
        self.focusToken = focusToken
        self.phase = phase
        self.points = points
        self.elapsed = elapsed
    }
}

public struct RemoteBrowserDialog: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let kind: String
    public let host: String
    public let message: String
    public let initial: String

    public var title: String { host.isEmpty ? "Website message" : host }
}

public struct RemoteBrowserEvent: Decodable, Sendable {
    public let dialog: RemoteBrowserDialog?
    public let event: String
    public let frameID: Int?
    public let tabID: String?
    public let mode: String?
    public let data: String?
    public let cached: Bool?
    public let srcW: Int?
    public let srcH: Int?
    public let scrollDX: Int?
    public let scrollDY: Int?
    public let scrollTop: Int?
    public let scrollBottom: Int?
    public let patches: [RemoteBrowserFramePatch]?
    public let sdp: String?
    public let state: String?
    public let held: Bool?
    public let inUse: Bool?
    public let browserVisible: Bool?
    public let webrtcSupported: Bool?
    public let fallbackSupported: Bool?
    public let viewport: RemoteBrowserViewport?
    public let width: Int?
    public let height: Int?
    public let page: RemoteBrowserPageState?
    public let url: String?
    public let message: String?
    public let cookies: [RemoteBrowserCookie]?

    private enum CodingKeys: String, CodingKey {
        case event, mode, data, cached, patches, sdp, state, held, dialog, cookies
        case frameID = "frame_id"
        case tabID = "tab_id"
        case srcW = "src_w"
        case srcH = "src_h"
        case scrollDX = "scroll_dx"
        case scrollDY = "scroll_dy"
        case scrollTop = "scroll_top"
        case scrollBottom = "scroll_bottom"
        case inUse = "in_use"
        case browserVisible = "browser_visible"
        case webrtcSupported = "webrtc_supported"
        case fallbackSupported = "fallback_supported"
        case viewport, width, height, page, url, message
    }
}

public enum RemoteBrowserAddressFormatter {
    public static func displayHost(for rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed), let host = components.host, !host.isEmpty else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public static func normalizedInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return trimmed
        }
        if !trimmed.contains(" ") && (lower.hasPrefix("localhost") || lower.hasPrefix("127.0.0.1")) {
            return "http://\(trimmed)"
        }
        if !trimmed.contains(" ") && trimmed.contains(".") {
            return "https://\(trimmed)"
        }
        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return components?.url?.absoluteString
    }
}

public enum RemoteBrowserToolDetector {
    private static let browserToolMarkers = [
        "cua_browser",
        "cua_observe",
        "browser_navigate",
        "browser_click",
        "browser_type",
        "browser_prepare",
        "get_browser_state",
        "computer_use",
        "chrome_input",
    ]

    /// Inspects structured tool activity only (never message prose) to determine if a turn used the VPS browser.
    public static func hasBrowserActivity(in tools: [ToolActivity]) -> Bool {
        tools.contains { (tool: ToolActivity) in
            let title = tool.title?.lowercased() ?? ""
            return browserToolMarkers.contains { marker in
                title.contains(marker)
            }
        }
    }
}
