//
//  Log.swift
//  DropNest
//
//  统一日志门面。替代散落的 print/NSLog。
//

import Foundation
import os

/// 日志分类，对应业务模块。便于在 Console.app 或
/// `log stream --predicate 'subsystem == "com.dropnest.app" && category == "shelf"'`
/// 中只看某个模块。
enum LogCategory: String, CaseIterable {
    case app
    case shelf
    case clipboard
    case hud
    case media
    case battery
    case xpc
    case ui
}

/// 统一日志门面。
///
/// 为什么不再用 print：GUI app 的 stdout 只有从终端启动时才可见，用户机器上
/// 拿不到任何日志，也没有级别与子系统可过滤；NSLog 同理且每次调用都有格式化开销。
/// 统一走 `os.Logger` 后：可按 subsystem/category 过滤、自动带时间戳与进程信息、
/// 且日志写入由系统统一节流。
///
/// 消息统一以 `privacy: .public` 输出——这些日志不含用户内容（多为路径、错误描述、
/// 计数），设为 private 会导致 Console 里只剩 `<private>`，失去排查价值。
///
/// 用法：
/// ```swift
/// Log.error(.shelf, "save failed: \(error.localizedDescription)")
/// Log.debug(.ui, "hover changed: \(hovering)")
/// ```
enum Log {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.dropnest.app"

    private static let appLogger = Logger(subsystem: subsystem, category: LogCategory.app.rawValue)
    private static let shelfLogger = Logger(subsystem: subsystem, category: LogCategory.shelf.rawValue)
    private static let clipboardLogger = Logger(subsystem: subsystem, category: LogCategory.clipboard.rawValue)
    private static let hudLogger = Logger(subsystem: subsystem, category: LogCategory.hud.rawValue)
    private static let mediaLogger = Logger(subsystem: subsystem, category: LogCategory.media.rawValue)
    private static let batteryLogger = Logger(subsystem: subsystem, category: LogCategory.battery.rawValue)
    private static let xpcLogger = Logger(subsystem: subsystem, category: LogCategory.xpc.rawValue)
    private static let uiLogger = Logger(subsystem: subsystem, category: LogCategory.ui.rawValue)

    private static func logger(_ category: LogCategory) -> Logger {
        switch category {
        case .app: return appLogger
        case .shelf: return shelfLogger
        case .clipboard: return clipboardLogger
        case .hud: return hudLogger
        case .media: return mediaLogger
        case .battery: return batteryLogger
        case .xpc: return xpcLogger
        case .ui: return uiLogger
        }
    }

    /// 开发期诊断信息，release 下默认不落盘。
    @inline(__always)
    static func debug(_ category: LogCategory, _ message: @autoclosure () -> String) {
        // 立即求值：non-escaping autoclosure 不能直接交给 Logger 的 escaping 插值；
        // 求值成局部常量后捕获是安全的，调用点也无需写 self.。
        let text = message()
        logger(category).debug("\(text, privacy: .public)")
    }

    /// 正常流程中的关键节点。
    @inline(__always)
    static func info(_ category: LogCategory, _ message: @autoclosure () -> String) {
        let text = message()
        logger(category).info("\(text, privacy: .public)")
    }

    /// 异常但可自愈（降级、重试成功、清理失败等）。
    @inline(__always)
    static func notice(_ category: LogCategory, _ message: @autoclosure () -> String) {
        let text = message()
        logger(category).notice("\(text, privacy: .public)")
    }

    /// 操作失败（用户可见功能受影响，但不至于崩溃）。
    @inline(__always)
    static func error(_ category: LogCategory, _ message: @autoclosure () -> String) {
        let text = message()
        logger(category).error("\(text, privacy: .public)")
    }

    /// 数据损坏、不变量被破坏等需要立刻关注的问题。
    @inline(__always)
    static func fault(_ category: LogCategory, _ message: @autoclosure () -> String) {
        let text = message()
        logger(category).fault("\(text, privacy: .public)")
    }
}
