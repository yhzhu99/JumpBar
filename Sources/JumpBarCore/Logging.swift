import Foundation
import os

/// Shared structured `os.Logger` categories for JumpBar diagnostics.
///
/// Logs concise operational metadata (error codes, timings, fallback decisions) without
/// exposing sensitive user file contents.
public enum JumpBarLog {
    public static let subsystem = "com.yhzhu99.JumpBar"

    public static let app = Logger(subsystem: subsystem, category: "AppDelegate")
    public static let pathInjector = Logger(subsystem: subsystem, category: "PathInjector")
    public static let accessibility = Logger(subsystem: subsystem, category: "AccessibilityMonitor")
    public static let tinycast = Logger(subsystem: subsystem, category: "TinycastIndex")
    public static let finder = Logger(subsystem: subsystem, category: "FinderBridge")
    public static let zoxide = Logger(subsystem: subsystem, category: "ZoxideLoader")
    public static let hotkey = Logger(subsystem: subsystem, category: "HotkeyManager")
    public static let config = Logger(subsystem: subsystem, category: "ConfigStore")
}
