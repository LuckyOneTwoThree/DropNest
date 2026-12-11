//
//  DropNestApp.swift
//  DropNestApp
//
//  Created by Harsh Vardhan  Goswami  on 02/08/24.
//  Trimmed: no Sparkle / onboarding / XPC helper (2026-08-07).
//

import Darwin
import Defaults
import SwiftUI

@main
struct DropNestApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Default(.menubarIcon) var showMenuBarIcon

    var body: some Scene {
        MenuBarExtra("DropNest", systemImage: "sparkle", isInserted: $showMenuBarIcon) {
            Button("Settings") {
                SettingsWindowController.shared.showWindow()
            }
            .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
            Divider()
            Button("Restart DropNest") {
                ApplicationRelauncher.restart()
            }
            Button("Quit", role: .destructive) {
                NSApplication.shared.terminate(self)
            }
            .keyboardShortcut(KeyEquivalent("Q"), modifiers: .command)
        }
    }
}

private func displayReconfigurationCallback(
    display: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    if !flags.contains(.beginConfigurationFlag) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    var windows: [String: NSWindow] = [:] // UUID -> NSWindow
    var viewModels: [String: NotchViewModel] = [:] // UUID -> NotchViewModel
    var window: NSWindow?
    let vm: NotchViewModel = .init()
    @ObservedObject var coordinator = NotchViewCoordinator.shared
    private var screenReconfigTask: Task<Void, Never>?
    private var previousScreens: [NSScreen]?
    private var screenLockedObserver: Any?
    private var screenUnlockedObserver: Any?
    private var isScreenLocked: Bool = false
    private var windowScreenDidChangeObserver: Any?
    /// 闭包式 NotificationCenter observer token 集中存放，退出时统一注销
    private var notificationObservers: [Any] = []
    /// DragDetector 回调是否已安装（单例回调只需安装一次，屏幕变化时仅 updateNotchRegions）
    private var dragDetectorCallbacksInstalled = false
    private var windowObservers: [NSWindow: Any] = [:] // NSWindow -> Observer Token

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        // 启动未完成就退出时（如单实例锁被占用），内存中的 items 还是空的，
        // 此时落盘会把真实数据覆盖成空数组——必须跳过。
        if didFinishLaunching {
            // 退出前立即将货架数据落盘，避免异步 saveTask 被终止而丢失。
            ShelfPersistenceService.shared.saveImmediately(ShelfStateViewModel.shared.items)
            ClipboardHistoryStore.shared.saveImmediately()
        }

        NotificationCenter.default.removeObserver(self)
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
        if let observer = screenLockedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            screenLockedObserver = nil
        }
        if let observer = screenUnlockedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            screenUnlockedObserver = nil
        }
        MusicManager.shared.destroy()
        // 停止媒体键事件拦截：清理 CGEvent tap、CFRunLoopSource、healthCheckTimer，
        // 避免退出期间 healthCheckTimer 再触发访问已半销毁状态
        MediaKeyInterceptor.shared.stop()
        // 释放「复制」持有的安全作用域资源，避免退出前泄漏
        ShelfItemViewModel.releaseCopiedURLs()
        // 清理摇晃检测器采样与悬浮暂存巢群
        ShakeGestureDetector.shared.reset()
        FloatingNestManager.shared.cleanup()
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, nil)
        screenReconfigTask?.cancel()
        cleanupDragDetectors()
        cleanupWindows()
        // 显式释放单实例锁（进程退出内核也会释放，这里只是让意图明确）
        if instanceLockFD >= 0 {
            close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    @MainActor
    func onScreenLocked(_ notification: Notification) {
        isScreenLocked = true
        if !Defaults[.showOnLockScreen] {
            cleanupWindows()
        } else {
            enableSkyLightOnAllWindows()
        }
    }

    @MainActor
    func onScreenUnlocked(_ notification: Notification) {
        isScreenLocked = false
        if !Defaults[.showOnLockScreen] {
            adjustWindowPosition(changeAlpha: true)
        } else {
            disableSkyLightOnAllWindows()
        }
    }

    @MainActor
    private func enableSkyLightOnAllWindows() {
        if Defaults[.showOnAllDisplays] {
            windows.values.forEach { window in
                if let skyWindow = window as? NotchSkyLightWindow {
                    skyWindow.enableSkyLight()
                }
            }
        } else {
            if let skyWindow = window as? NotchSkyLightWindow {
                skyWindow.enableSkyLight()
            }
        }
    }

    @MainActor
    private func disableSkyLightOnAllWindows() {
        // Delay disabling SkyLight to avoid flicker during unlock transition
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            await MainActor.run {
                if Defaults[.showOnAllDisplays] {
                    self.windows.values.forEach { window in
                        if let skyWindow = window as? NotchSkyLightWindow {
                            skyWindow.disableSkyLight()
                        }
                    }
                } else {
                    if let skyWindow = self.window as? NotchSkyLightWindow {
                        skyWindow.disableSkyLight()
                    }
                }
            }
        }
    }

    /// 拆除单个刘海窗口的全部关联资源：关闭窗口、移出 SkyLight space、注销 observer。
    /// 所有删除窗口的路径都必须走这里，否则会残留 didChangeScreen observer
    /// （继续驱动已关闭的窗口）以及窗口本身。
    private func teardownWindow(_ window: NSWindow) {
        window.close()
        NotchSpaceManager.shared.notchSpace.windows.remove(window)
        if let obs = windowObservers.removeValue(forKey: window) {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func cleanupWindows(shouldInvert: Bool = false, forceAll: Bool = false) {
        let shouldCleanupMulti = forceAll || (shouldInvert ? !Defaults[.showOnAllDisplays] : Defaults[.showOnAllDisplays])
        let shouldCleanupSingle = forceAll || (shouldInvert ? Defaults[.showOnAllDisplays] : !Defaults[.showOnAllDisplays])

        if shouldCleanupMulti {
            windows.values.forEach { teardownWindow($0) }
            windows.removeAll()
            viewModels.removeAll()
        }

        if shouldCleanupSingle, let window = window {
            teardownWindow(window)
            self.window = nil
        }
    }

    private func cleanupDragDetectors() {
        // 单例模式下只需停止监视器；回调闭包随单例存活，无需清空。
        DragDetector.shared.stopMonitoring()
    }

    /// DragDetector 已单例化：多屏共享一组 NSEvent global monitor（而非每屏一组），
    /// 内部维护 [UUID: CGRect] 热区字典，一次事件判断所有屏幕区域。
    /// 避免多屏时每次鼠标移动被系统派发 N 遍闭包。
    private func setupDragDetectors() {
        // 回调只需安装一次（单例存活期不变）；屏幕变化时仅刷新热区并重启监视器。
        if !dragDetectorCallbacksInstalled {
            installDragDetectorCallbacks()
            dragDetectorCallbacksInstalled = true
        }

        // 关闭扩展检测时停止监视器，避免空热区下无效事件派发。
        guard Defaults[.expandedDragDetection] else {
            DragDetector.shared.stopMonitoring()
            return
        }

        // 构建多屏刘海热区字典：UUID -> notchRegion
        var regions: [String: CGRect] = [:]
        if Defaults[.showOnAllDisplays] {
            let targetScreens: [NSScreen] = Defaults[.hideNotchOnExternalDisplays]
                ? NSScreen.screens.filter { $0.hasHardwareNotch || $0.isBuiltIn }
                : NSScreen.screens
            for screen in targetScreens {
                if let uuid = screen.displayUUID {
                    regions[uuid] = notchRegion(for: screen)
                }
            }
        } else {
            if let target = resolveTargetScreen(), let uuid = target.displayUUID {
                if let win = window, win.isVisible, win.alphaValue > 0 {
                    regions[uuid] = notchRegion(for: target)
                }
            }
        }

        DragDetector.shared.updateNotchRegions(regions)
        DragDetector.shared.startMonitoring()
    }

    /// 计算指定屏幕顶部居中的刘海热区（开放态刘海占据的区域）
    private func notchRegion(for screen: NSScreen) -> CGRect {
        let screenFrame = screen.frame
        let notchHeight = openNotchSize.height
        let notchWidth = openNotchSize.width
        return CGRect(
            x: screenFrame.midX - notchWidth / 2,
            y: screenFrame.maxY - notchHeight,
            width: notchWidth,
            height: notchHeight
        )
    }

    /// 安装单例 DragDetector 的回调（仅一次）。回调内通过 screenUUID 定位目标屏幕。
    private func installDragDetectorCallbacks() {
        let detector = DragDetector.shared

        // 进入某屏幕刘海区域：参数为该屏幕 UUID
        detector.onDragEntersNotchRegion = { [weak self] screenUUID in
            Task { @MainActor in
                self?.handleDragEntersNotchRegion(screenUUID: screenUUID)
            }
        }

        // 摇晃召唤悬浮暂存框（R2）：拖拽移动采样喂入检测器；离开刘海区域/拖拽结束时重置。
        // DragDetector 已是 @MainActor，这里同步喂样本：
        // 既省掉每次移动事件的 Task 分配，也保证采样时间戳取自事件发生时刻而非调度时刻。
        detector.onDragMove = { point in
            ShakeGestureDetector.shared.feed(point)
        }

        // v2.1：内容拖拽开始 → 创建空巢胚；结束 → 清理未使用的空巢胚
        detector.onContentDragStart = { point in
            Task { @MainActor in
                FloatingNestManager.shared.handleDragStart(at: point)
            }
        }
        detector.onContentDragEnd = {
            Task { @MainActor in
                FloatingNestManager.shared.handleDragEnd()
                ShakeGestureDetector.shared.reset()
            }
        }

        detector.onDragExitsNotchRegion = {
            Task { @MainActor in
                ShakeGestureDetector.shared.reset()
            }
        }

        detector.onDragEnd = {
            Task { @MainActor in
                ShakeGestureDetector.shared.reset()
            }
        }
    }

    private func handleDragEntersNotchRegion(screenUUID: String) {
        // A drag into the notch is a shelf-deposit intent: always show the shelf tab.
        if Defaults[.showOnAllDisplays], let viewModel = viewModels[screenUUID] {
            viewModel.openTab = .shelf
            viewModel.open()
        } else if !Defaults[.showOnAllDisplays] {
            // 单屏模式：仅当命中屏幕与当前窗口所在屏幕一致时才打开
            if let windowScreen = window?.screen, windowScreen.displayUUID == screenUUID {
                vm.openTab = .shelf
                vm.open()
            }
        }
    }

    private func createNotchWindow(for screen: NSScreen, with viewModel: NotchViewModel) -> NSWindow {
        let rect = NSRect(x: 0, y: 0, width: windowSize.width, height: windowSize.height)
        let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow]

        let window = NotchSkyLightWindow(contentRect: rect, styleMask: styleMask, backing: .buffered, defer: false)

        // Enable SkyLight only when screen is locked
        if isScreenLocked {
            window.enableSkyLight()
        } else {
            window.disableSkyLight()
        }

        window.contentView = NSHostingView(
            rootView: ContentView()
                .environmentObject(viewModel)
        )

        window.orderFrontRegardless()
        NotchSpaceManager.shared.notchSpace.windows.insert(window)

        // Observe when the window's screen changes so we can update drag detectors.
        // 先移除旧 observer，避免重复创建窗口时泄漏。
        if let old = windowObservers[window] {
            NotificationCenter.default.removeObserver(old)
        }
        windowObservers[window] = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: window,
            queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.setupDragDetectors()
                }
        }
        return window
    }

    @MainActor
    private func positionWindow(_ window: NSWindow, on screen: NSScreen, changeAlpha: Bool = false) {
        if changeAlpha {
            window.alphaValue = 0
        }

        let screenFrame = screen.frame
        let targetFrame = NSRect(
            x: screenFrame.origin.x + (screenFrame.width - windowSize.width) / 2,
            y: screenFrame.origin.y + screenFrame.height - windowSize.height,
            width: windowSize.width,
            height: windowSize.height
        )
        window.setFrame(targetFrame, display: true)
        window.orderFrontRegardless()
        window.alphaValue = 1
    }

    /// 解析当前应该展示刘海的目标屏幕
    @MainActor
    private func resolveTargetScreen() -> NSScreen? {
        let allScreens = NSScreen.screens
        guard !allScreens.isEmpty else { return nil }

        // 1. 镜像模式（Mirroring）或单屏时：直接挂靠主显示器（NSScreen.main 或首屏）
        if allScreens.first?.isMirrored == true || allScreens.count == 1 {
            let target = NSScreen.main ?? allScreens.first!
            coordinator.selectedScreenUUID = target.displayUUID ?? ""
            return target
        }

        // 2. 若用户主动指定了首选屏幕，优先尊重首选屏幕
        if let preferredUUID = coordinator.preferredScreenUUID,
           let preferredScreen = NSScreen.screen(withUUID: preferredUUID) {
            coordinator.selectedScreenUUID = preferredUUID
            return preferredScreen
        }

        // 3. 合盖模式（Clamshell mode）或全外接屏环境（如 Mac mini / Studio），无内置/刘海屏可用：
        // 必须回退到主显示器，避免窗口完全消失
        let hasInternalOrNotch = allScreens.contains(where: { $0.hasHardwareNotch || $0.isBuiltIn })
        if !hasInternalOrNotch {
            let target = NSScreen.main ?? allScreens.first!
            coordinator.selectedScreenUUID = target.displayUUID ?? ""
            return target
        }

        if Defaults[.hideNotchOnExternalDisplays] {
            // 若存在硬件物理刘海屏，始终锁定物理刘海屏（无论当前激活屏是哪块）
            if let hardwareNotchScreen = allScreens.first(where: { $0.hasHardwareNotch }) {
                coordinator.selectedScreenUUID = hardwareNotchScreen.displayUUID ?? ""
                return hardwareNotchScreen
            }

            // 若存在内置屏（无刘海旧机型），使用内置屏
            if let builtInScreen = allScreens.first(where: { $0.isBuiltIn }) {
                coordinator.selectedScreenUUID = builtInScreen.displayUUID ?? ""
                return builtInScreen
            }

            return nil
        } else {
            // 用户未开启外接屏隐藏刘海：按自动切屏/主屏逻辑
            if Defaults[.automaticallySwitchDisplay],
               let mainScreen = NSScreen.main,
               let mainUUID = mainScreen.displayUUID {
                coordinator.selectedScreenUUID = mainUUID
                return mainScreen
            } else if let firstScreen = allScreens.first {
                coordinator.selectedScreenUUID = firstScreen.displayUUID ?? ""
                return firstScreen
            }
            return nil
        }
    }

    // MARK: - 单实例保护

    /// 单实例锁的文件描述符。flock 随进程退出由内核自动释放，崩溃不会留下死锁。
    private var instanceLockFD: Int32 = -1
    /// 是否已完成启动。启动失败退出时绝不能落盘，否则会用空 items 覆盖真实数据。
    private var didFinishLaunching = false

    /// 旧版本（无文件锁机制）实例认识的退出通知名，仅用于兼容升级瞬间的旧实例。
    private static let singleInstanceDieName = "DropNestSingleInstanceDie"

    /// 抢占单实例文件锁。锁文件在应用容器内，同一 app 的所有实例共享同一路径。
    /// - Returns: true = 本进程持锁；false = 已有实例在运行。
    private func acquireInstanceLock() -> Bool {
        let fm = FileManager.default
        guard let support = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true) else {
            // 拿不到容器目录时不能阻塞启动，退化为不保护
            Log.notice(.app, "single-instance lock skipped: Application Support unavailable")
            return true
        }
        let dir = support.appendingPathComponent("DropNest", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("instance.lock").path

        let fd = open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else {
            Log.notice(.app, "single-instance lock skipped: open failed (errno \(errno))")
            return true
        }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            instanceLockFD = fd
            return true
        }
        close(fd)
        return false
    }

    /// 单实例保护。
    ///
    /// 为什么用 flock 而不是互发 "Die" 分布式通知：两个实例同时启动时会各自发出
    /// 退出通知、又各自收到对方的通知，形成互杀（可能一个实例都不剩）；且通知
    /// 到达有延迟，仍留有「两实例并发写同一容器 items.json / blobs」的窗口
    /// （实测出现过 prune 删 blob 而另一实例仍引用 → 缩略图丢失）。
    /// flock 是内核排他锁，判定原子，进程退出或崩溃时自动释放。
    ///
    /// - Returns: false 表示已有实例在运行，本次启动应终止。
    @discardableResult
    private func enforceSingleInstance() -> Bool {
        guard acquireInstanceLock() else {
            Log.notice(.app, "another instance already holds the lock; aborting this launch")
            return false
        }
        // 兼容旧版本：它们只认这条通知。此处已持锁，说明本进程是唯一实例，不会互杀。
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(rawValue: Self.singleInstanceDieName),
            object: nil,
            userInfo: ["pid": ProcessInfo.processInfo.processIdentifier],
            deliverImmediately: true
        )
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 迁移旧的中文 rawValue 到英文标识符（OptionKeyAction 枚举 rawValue 重命名）
        OptionKeyAction.migrateLegacyRawValueIfNeeded()

        // 单实例保护：多个实例共享同一沙盒容器，并发读写 items.json/blobs 会互相踩踏
        // （实测出现过 prune 删 blob 而另一实例仍引用 → 图片缩略图丢失）。
        // 拿不到锁即退出，避免两个实例同时写同一容器。
        guard enforceSingleInstance() else {
            NSApplication.shared.terminate(self)
            return
        }

        // Trimmed build removed the onboarding flow; mark first launch as complete
        // so hover-to-open in ContentView is not permanently blocked (see handleHover).
        UserDefaults.standard.set(false, forKey: "firstLaunch")

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, nil)

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name.selectedScreenChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.adjustWindowPosition(changeAlpha: true)
                self?.setupDragDetectors()
            }
        })

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name.notchHeightChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.adjustWindowPosition()
                self?.setupDragDetectors()
            }
        })

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name.automaticallySwitchDisplayChanged, object: nil, queue: nil
        ) { [weak self] _ in
            // observer 闭包是 nonisolated 上下文，self.window 的访问必须在 MainActor 内
            Task { @MainActor in
                guard let self, let window = self.window else { return }
                window.alphaValue = self.coordinator.selectedScreenUUID == self.coordinator.preferredScreenUUID ? 1 : 0
            }
        })

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name.showOnAllDisplaysChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.cleanupWindows(shouldInvert: true)
                self.adjustWindowPosition(changeAlpha: true)
                self.setupDragDetectors()
            }
        })

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name.expandedDragDetectionChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.setupDragDetectors()
            }
        })

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name.hideNotchOnExternalDisplaysChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.cleanupWindows(forceAll: true)
                self.adjustWindowPosition(changeAlpha: true)
                self.setupDragDetectors()
            }
        })

        // Use closure-based observers for DistributedNotificationCenter and keep tokens for removal
        screenLockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: "com.apple.screenIsLocked"),
            object: nil, queue: .main) { [weak self] notification in
                Task { @MainActor in
                    self?.onScreenLocked(notification)
                }
        }

        screenUnlockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: "com.apple.screenIsUnlocked"),
            object: nil, queue: .main) { [weak self] notification in
                Task { @MainActor in
                    self?.onScreenUnlocked(notification)
                }
        }

        if !Defaults[.showOnAllDisplays] {
            let targetScreen = resolveTargetScreen()
            if let selectedScreen = targetScreen {
                let viewModel = self.vm
                let window = createNotchWindow(for: selectedScreen, with: viewModel)
                self.window = window
                adjustWindowPosition(changeAlpha: true)
            }
        } else {
            adjustWindowPosition(changeAlpha: true)
        }

        setupDragDetectors()

        // Start clipboard history capture (respects clipboardHistoryEnabled).
        Task { @MainActor in
            _ = ClipboardMonitor.shared
            ClipboardQuickPanelController.shared.startIfEnabled()
            // 电池状态监听（IOKit 沙盒内可用，无需额外权限）
            _ = BatteryStatusViewModel.shared
            // 音量管理器（CoreAudio 沙盒内可用）
            _ = VolumeManager.shared
            // 亮度/键盘背光管理器（通过 XPC Helper 访问私有框架）
            _ = BrightnessManager.shared
            _ = KeyboardBacklightManager.shared
            // 摇晃召唤悬浮暂存框（R2）：接线 onShake → FloatingNestManager；
            // 面板落巢后同步在刘海侧展开文件架，让用户立刻看到入巢结果
            FloatingNestManager.shared.start()
            FloatingNestManager.shared.onDeposit = { [weak self] screen in
                Task { @MainActor in
                    guard let uuid = screen.displayUUID else { return }
                    self?.handleDragEntersNotchRegion(screenUUID: uuid)
                }
            }
        }

        previousScreens = NSScreen.screens
        // 启动完成：此后退出才允许落盘（见 applicationWillTerminate）
        didFinishLaunching = true
    }

    @objc func screenConfigurationDidChange() {
        screenReconfigTask?.cancel()
        screenReconfigTask = Task { @MainActor in
            // 等待 100ms 避开连续显示器模式变更抖动，让 macOS CoreGraphics 和 AppKit 布局完全就绪
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }

            NSScreenUUIDCache.shared.refreshSynchronously()
            self.previousScreens = NSScreen.screens

            // 彻底销毁旧窗口和 SkyLight space，重新初始化目标屏幕窗口
            self.cleanupWindows(forceAll: true)
            self.adjustWindowPosition(changeAlpha: true)
            self.setupDragDetectors()

            // 200ms 后进行二次校验校准，防止部分外接显示器握手唤醒慢导致首帧高度不对
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self.adjustWindowPosition(changeAlpha: false)
            self.setupDragDetectors()
        }
    }

    @objc func adjustWindowPosition(changeAlpha: Bool = false) {
        if Defaults[.showOnAllDisplays] {
            let targetScreens: [NSScreen] = Defaults[.hideNotchOnExternalDisplays]
                ? NSScreen.screens.filter { $0.hasHardwareNotch || $0.isBuiltIn }
                : NSScreen.screens
            let targetScreenUUIDs = Set(targetScreens.compactMap { $0.displayUUID })

            // Remove windows for screens that should not show notch or no longer exist.
            // 先收集再删除：遍历 windows.keys 视图期间修改字典属于未定义行为。
            let staleUUIDs = windows.keys.filter { !targetScreenUUIDs.contains($0) }
            for uuid in staleUUIDs {
                if let window = windows[uuid] {
                    teardownWindow(window)
                    windows.removeValue(forKey: uuid)
                    viewModels.removeValue(forKey: uuid)
                }
            }

            // Create or update windows for target screens
            for screen in targetScreens {
                guard let uuid = screen.displayUUID else { continue }

                if windows[uuid] == nil {
                    let viewModel = NotchViewModel(screenUUID: uuid)
                    let window = createNotchWindow(for: screen, with: viewModel)

                    windows[uuid] = window
                    viewModels[uuid] = viewModel
                }

                if let window = windows[uuid], let viewModel = viewModels[uuid] {
                    viewModel.screenUUID = uuid
                    viewModel.notchSize = getClosedNotchSize(screenUUID: uuid)
                    viewModel.closedNotchSize = viewModel.notchSize

                    positionWindow(window, on: screen, changeAlpha: changeAlpha)

                    if viewModel.notchState == .closed {
                        viewModel.close()
                    }
                }
            }
        } else {
            guard let selectedScreen = resolveTargetScreen() else {
                // 没有符合条件的刘海屏（如合盖外接显示器），优雅隐藏窗口
                if let window = window {
                    window.alphaValue = 0
                    window.orderOut(nil)
                }
                return
            }

            vm.screenUUID = selectedScreen.displayUUID
            vm.notchSize = getClosedNotchSize(screenUUID: selectedScreen.displayUUID)
            vm.closedNotchSize = vm.notchSize

            if window == nil {
                window = createNotchWindow(for: selectedScreen, with: vm)
            }

            if let window = window {
                positionWindow(window, on: selectedScreen, changeAlpha: changeAlpha)

                if vm.notchState == .closed {
                    vm.close()
                }
            }
        }
    }

}

extension Notification.Name {
    static let selectedScreenChanged = Notification.Name("SelectedScreenChanged")
    static let notchHeightChanged = Notification.Name("NotchHeightChanged")
    static let showOnAllDisplaysChanged = Notification.Name("showOnAllDisplaysChanged")
    static let automaticallySwitchDisplayChanged = Notification.Name("automaticallySwitchDisplayChanged")
    static let expandedDragDetectionChanged = Notification.Name("expandedDragDetectionChanged")
    static let hideNotchOnExternalDisplaysChanged = Notification.Name("hideNotchOnExternalDisplaysChanged")
}
