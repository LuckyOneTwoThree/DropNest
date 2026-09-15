//
//  NSScreen+UUID.swift
//  DropNest
//
//  Created by Alexander on 2025-11-21.
//

import AppKit
import CoreGraphics

extension NSScreen {
    /// Returns a persistent UUID for this display
    var displayUUID: String? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let displayID = CGDirectDisplayID(number.uint32Value)
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) else {
            return nil
        }
        let uuidString = CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
        return uuidString
    }

    /// 当前屏幕的 CGDirectDisplayID（取自 deviceDescription["NSScreenNumber"]）。
    /// 用于亮度调节等需要 displayID 的 XPC 调用，避免每次都从 UUID 反查。
    var displayID: CGDirectDisplayID {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return CGMainDisplayID()
        }
        return CGDirectDisplayID(number.uint32Value)
    }
    
    /// 当前屏幕是否具备物理硬件刘海（MacBook Pro / MacBook Air 刘海屏）
    var hasHardwareNotch: Bool {
        return safeAreaInsets.top > 0
    }

    /// 当前屏幕是否为内置屏幕（MacBook 自带显示屏）
    var isBuiltIn: Bool {
        return CGDisplayIsBuiltin(displayID) != 0
    }

    /// 当前屏幕是否为外接显示器
    var isExternal: Bool {
        return CGDisplayIsBuiltin(displayID) == 0
    }

    /// 当前屏幕是否处于镜像模式（CGDisplayIsInMirrorSet）
    var isMirrored: Bool {
        return CGDisplayIsInMirrorSet(displayID) != 0
    }

    /// 当前屏幕是否为主镜像源（非副镜像显示器）
    var isMirrorMaster: Bool {
        guard isMirrored else { return false }
        return CGDisplayMirrorsDisplay(displayID) == kCGNullDirectDisplayID
    }

    /// 智能寻找最合适的刘海屏幕：
    /// 1. 若处于镜像模式或只有单个屏幕，必须展示在当前主逻辑屏幕上；
    /// 2. 扩展模式下：优先物理硬件刘海屏 -> 其次内置屏 -> 再次主屏幕。
    @MainActor static var defaultNotchScreen: NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        if screens.first?.isMirrored == true || screens.count == 1 {
            return NSScreen.main ?? screens.first
        }

        return screens.first(where: { $0.hasHardwareNotch })
            ?? screens.first(where: { $0.isBuiltIn })
            ?? NSScreen.main
            ?? screens.first
    }

    /// Find a screen by its UUID (always retrieves live NSScreen instance)
    @MainActor static func screen(withUUID uuid: String) -> NSScreen? {
        return NSScreen.screens.first(where: { $0.displayUUID == uuid })
            ?? NSScreenUUIDCache.shared.screen(forUUID: uuid)
    }
    
    /// Get UUID to NSScreen mapping for all screens
    @MainActor static var screensByUUID: [String: NSScreen] {
        return NSScreenUUIDCache.shared.allScreens
    }
}

/// Cache for UUID to NSScreen mappings to avoid repeated lookups
@MainActor
final class NSScreenUUIDCache {
    static let shared = NSScreenUUIDCache()
    
    private var cache: [String: NSScreen] = [:]
    // nonisolated(unsafe)：observer token 仅在 MainActor 的 setupObserver 中赋值、
    // nonisolated deinit 中移除。标 nonisolated(unsafe) 允许 deinit 安全访问
    // （参照 DragDetector.swift 的 mouseDownMonitor 范式）。
    private nonisolated(unsafe) var observer: Any?
    
    private init() {
        rebuildCache()
        setupObserver()
    }
    
    deinit {
        if let observer = observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
    
    private func setupObserver() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // didChangeScreenParametersNotification 投递在主线程，同步刷新缓存
            MainActor.assumeIsolated {
                self?.rebuildCache()
            }
        }
    }
    
    /// 同步刷新屏幕缓存
    func refreshSynchronously() {
        rebuildCache()
    }
    
    func rebuildCache() {
        var newCache: [String: NSScreen] = [:]
        
        for screen in NSScreen.screens {
            if let uuid = screen.displayUUID {
                newCache[uuid] = screen
            }
        }
        
        cache = newCache
    }
    
    func screen(forUUID uuid: String) -> NSScreen? {
        if let live = NSScreen.screens.first(where: { $0.displayUUID == uuid }) {
            cache[uuid] = live
            return live
        }
        return cache[uuid]
    }
    
    var allScreens: [String: NSScreen] {
        rebuildCache()
        return cache
    }
}
