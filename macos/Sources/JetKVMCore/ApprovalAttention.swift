import Foundation

/// Whether the user is looking at the remote computer that asks: its window
/// is full screen, has the keyboard and is on the Space in view, and they
/// used this Mac a moment ago. The prompt is then in front of them, and the
/// approval panel on top would only cover it: the window shows a hint.
public struct ApprovalAttention: Equatable {
    /// Without input for this long, the user may have left the desk.
    public static let idleLimit: TimeInterval = 30

    public var fullScreen: Bool
    /// The window (or its hint) is the key window.
    public var key: Bool
    public var onActiveSpace: Bool
    public var appActive: Bool
    /// Seconds since the last key press or pointer move on this Mac.
    public var idle: TimeInterval

    public init(fullScreen: Bool, key: Bool, onActiveSpace: Bool, appActive: Bool, idle: TimeInterval) {
        self.fullScreen = fullScreen
        self.key = key
        self.onActiveSpace = onActiveSpace
        self.appActive = appActive
        self.idle = idle
    }

    public var isWatching: Bool {
        fullScreen && key && onActiveSpace && appActive && idle < Self.idleLimit
    }
}
