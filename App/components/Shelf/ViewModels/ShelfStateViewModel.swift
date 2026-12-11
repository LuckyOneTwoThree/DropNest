//
//  ShelfStateViewModel.swift
//  DropNest
//
//  Created by Alexander on 2025-10-09.

import Foundation
import AppKit
import Defaults

/// 渲染单元：扁平 items 折叠为 单条目/集合 序列（保序：组内首条目位置即集合位置）
enum ShelfEntry: Identifiable, Equatable {
    case single(ShelfItem)
    case group(UUID, [ShelfItem])

    var id: UUID {
        switch self {
        case .single(let item): return item.id
        case .group(let groupID, _): return groupID
        }
    }
}

@MainActor
final class ShelfStateViewModel: ObservableObject {
    static let shared = ShelfStateViewModel()

    @Published private(set) var items: [ShelfItem] = [] {
        didSet {
            // 总是重建分组缓存，确保 groupedItems 与 items 同步
            rebuildGroupedItems()
            // 首次后台加载完成前的赋值不触发 save：避免加载失败时空数组写盘覆盖原有数据，
            // 也避免加载成功后立即触发一次无谓的防抖 save（内容与磁盘一致）。
            guard !isInitialLoading else { return }
            persistence.save(items)
        }
    }

    @Published var isLoading: Bool = false

    /// 按组ID分组的条目缓存。items didSet 时一次性分组，body 路径 O(1) 字典查找，
    /// 避免每次 FloatingNestRootView.body 重估都全量 filter（O(nest×items)）。
    @Published private(set) var groupedItems: [UUID: [ShelfItem]] = [:]

    /// 首次后台加载标志：init 中置 true，加载完成回主线程赋值前置 false。
    /// 期间所有 items 赋值都不触发持久化。
    private var isInitialLoading = true

    /// 磁盘历史是否已加载完成。加载完成前 items 为空，
    /// 启动瞬间拖入的条目会在 finishInitialLoad 中与磁盘历史合并（而非被覆盖）。
    private var didLoadFromDisk = false

    /// 持久化目标。默认 .shared，测试可注入临时目录。
    private let persistence: ShelfPersistenceService

    private func rebuildGroupedItems() {
        groupedItems.removeAll(keepingCapacity: true)
        for item in items {
            guard let groupID = item.groupID else { continue }
            groupedItems[groupID, default: []].append(item)
        }
    }

    /// 就地展开查看的集合（会话内状态，不持久化）
    @Published private(set) var expandedGroupIDs: Set<UUID> = []

    func toggleGroupExpanded(_ groupID: UUID) {
        if expandedGroupIDs.contains(groupID) {
            expandedGroupIDs.remove(groupID)
        } else {
            expandedGroupIDs.insert(groupID)
        }
    }

    var isEmpty: Bool { items.isEmpty }

    /// 将扁平 items 折叠为渲染单元序列，组内首条目位置即集合位置
    var entries: [ShelfEntry] {
        var groupIndex: [UUID: Int] = [:]
        var result: [ShelfEntry] = []
        result.reserveCapacity(items.count)
        for item in items {
            guard let groupID = item.groupID else {
                result.append(.single(item))
                continue
            }
            if let idx = groupIndex[groupID], case .group(let id, var members) = result[idx] {
                members.append(item)
                result[idx] = .group(id, members)
            } else {
                groupIndex[groupID] = result.count
                result.append(.group(groupID, [item]))
            }
        }
        return result
    }

    // MARK: - 集合操作

    /// 给指定条目赋同一新 groupID，返回集合 ID
    @discardableResult
    func createGroup(from ids: Set<UUID>) -> UUID {
        let groupID = UUID()
        items = items.map { item in
            guard ids.contains(item.id) else { return item }
            var copy = item
            copy.groupID = groupID
            return copy
        }
        return groupID
    }

    /// 解散集合：组内条目 groupID 置 nil
    func dissolveGroup(_ groupID: UUID) {
        // 先关闭桌面巢，再修改 items。避免 items 变更后面板内容闪空，
        // 下一帧才关闭面板的视觉卡顿（与 clearAll 同一修复模式）。
        FloatingNestManager.shared.closePanel(for: groupID)
        expandedGroupIDs.remove(groupID)
        items = items.map { item in
            guard item.groupID == groupID else { return item }
            var copy = item
            copy.groupID = nil
            return copy
        }
    }

    /// 删除集合：移除组内所有条目（区别于解散）
    func deleteGroup(_ groupID: UUID) {
        expandedGroupIDs.remove(groupID)
        let toRemove = items.filter { $0.groupID == groupID }
        items.removeAll { $0.groupID == groupID }
        // 临时文件清理在后台线程执行（cleanupStoredData 已解耦 @MainActor），
        // 避免批量删除时主线程被 FileManager IO 阻塞
        Task.detached(priority: .utility) {
            for item in toRemove {
                item.cleanupStoredData()
            }
        }
        // deleteGroup 由 FloatingNestManager.deleteGroup 调用，面板已在那里关闭
    }

    /// 按组取条目（保持 Shelf 顺序）。O(1) 字典查找，避免全量 filter。
    func items(inGroup groupID: UUID) -> [ShelfItem] {
        groupedItems[groupID] ?? []
    }

    private convenience init() {
        self.init(persistence: .shared)
    }

    /// 注入式初始化：测试可传入指向临时目录的持久化服务，避免读写真实用户数据。
    init(persistence: ShelfPersistenceService) {
        self.persistence = persistence
        // 后台加载，避免大 JSON 反序列化阻塞主线程启动。
        // load(from:) 是纯函数，可安全在 detached task 执行。
        // 仿 ClipboardHistoryStore 范式：解码完成后回主线程合并赋值。
        let url = persistence.fileURL
        Task.detached(priority: .utility) { [weak self] in
            let loaded = ShelfPersistenceService.load(from: url)
            await MainActor.run { [weak self] in
                self?.finishInitialLoad(loaded)
            }
        }
    }

    /// 主线程收尾：合并磁盘历史与加载期间的新插入，再落盘。
    /// 加载期间用户已拖入条目（items 非空）时必须合并而非覆盖，
    /// 否则启动窗口期内拖入的数据会静默丢失（且期间不持久化，无法找回）。
    private func finishInitialLoad(_ loaded: [ShelfItem]) {
        guard !didLoadFromDisk else { return }
        didLoadFromDisk = true

        if !items.isEmpty {
            isInitialLoading = false
            items = Self.mergePending(items, withLoaded: loaded)  // 触发 didSet 保存合并结果
            return
        }

        items = loaded
        isInitialLoading = false
    }

    /// 合并「加载期间新产生的条目」与「磁盘历史」：pending 保持原顺序在前，
    /// 磁盘条目按 identityKey 去重后追加。纯函数，便于单测。
    static func mergePending(_ pending: [ShelfItem], withLoaded loaded: [ShelfItem]) -> [ShelfItem] {
        guard !pending.isEmpty else { return loaded }
        var merged = pending
        var seen = Set(merged.map { $0.identityKey })
        for item in loaded where !seen.contains(item.identityKey) {
            merged.append(item)
            seen.insert(item.identityKey)
        }
        return merged
    }

    /// 等待启动时的后台加载完成（测试与诊断用）。带超时，避免异常时无限等待。
    func waitUntilInitialLoadFinished(timeout: Duration = .seconds(2)) async {
        let deadline = ContinuousClock.now + timeout
        while isInitialLoading, ContinuousClock.now < deadline {
            await Task.yield()
        }
    }


    func add(_ newItems: [ShelfItem]) {
        guard !newItems.isEmpty else { return }
        var merged = items
        // Deduplicate by identityKey while preserving order (existing first)
        var seen: Set<String> = Set(merged.map { $0.identityKey })
        for it in newItems {
            let key = it.identityKey
            if !seen.contains(key) {
                merged.append(it)
                seen.insert(key)
            }
        }
        items = merged
    }

    func remove(_ item: ShelfItem) {
        remove([item])
    }

    /// 批量移除条目：单次 items 变更（仅触发一次 @Published didSet 持久化）、
    /// 单个后台清理 task、统一空组检查。避免循环 remove(item) 导致 N 次持久化与 N 个 detached task。
    func remove(_ items: [ShelfItem]) {
        guard !items.isEmpty else { return }
        let idsToRemove = Set(items.map { $0.id })
        let affectedGroupIDs = Set(items.compactMap { $0.groupID })
        // 先关闭会变空的组对应的面板，再修改 items。
        // 避免 items 变更后面板内容闪空，下一帧才关闭的视觉卡顿（与 clearAll 同一修复模式）。
        for gid in affectedGroupIDs {
            let willBeEmpty = !self.items.contains { $0.groupID == gid && !idsToRemove.contains($0.id) }
            if willBeEmpty {
                expandedGroupIDs.remove(gid)
                FloatingNestManager.shared.closePanel(for: gid)
            }
        }
        self.items.removeAll { idsToRemove.contains($0.id) }
        // 临时文件清理在后台线程执行（cleanupStoredData 已解耦 @MainActor）
        Task.detached(priority: .utility) {
            for item in items {
                item.cleanupStoredData()
            }
        }
    }

    func clearAll() {
        let removed = items
        // 标记不再接受磁盘加载：避免用户在启动加载完成前清空，
        // 随后 finishInitialLoad 又把磁盘历史合并回来导致清空失效。
        didLoadFromDisk = true
        // 先同步关闭所有桌面巢，再清空 items。
        // 若先 items=[] 再关面板：items 变更立即触发 SwiftUI 重绘，所有 FloatingNestPanel
        // 内容闪空（网格清空），而 dockAll 延迟到下一帧才 panel.hide() → 用户看到面板内容
        // 先闪空再消失的视觉卡顿。同步关闭面板后 items 变更不再重绘已关闭的面板内容。
        // closeAllPanels 一次性清除位置记忆，符合"清空操作必须清除位置记忆"约定。
        FloatingNestManager.shared.closeAllPanels()
        items = []
        // 临时文件清理在后台线程执行（cleanupStoredData 已解耦 @MainActor）
        Task.detached(priority: .utility) {
            for item in removed {
                item.cleanupStoredData()
            }
        }
    }

    func updateBookmark(for item: ShelfItem, bookmark: Data) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        if case .file = items[idx].kind {
            items[idx].kind = .file(bookmark: bookmark)
        }
    }


    /// 载入拖拽内容。
    /// - Parameters:
    ///   - intoGroup: 拖入既有巢时传入该巢 groupID，本批条目继承之；
    ///     拖入空巢胚时由 manager 先创建新 groupID 再传入；nil = 刘海 Shelf 直接拖入（保留批量成组开关）。
    ///   - completion: 载入真正完成（或失败为空）后的回调，替代硬编码 sleep 等待
    func load(_ providers: [NSItemProvider], intoGroup groupID: UUID? = nil, completion: (() -> Void)? = nil) {
        guard !providers.isEmpty else {
            completion?()
            return
        }
        isLoading = true
        // Task.detached 确保文件 I/O（TemporaryFileStorageService.createTempFile 的
        // FileManager.createDirectory + data.write）在后台线程执行，不阻塞主线程。
        // 结构化 Task 会继承 @MainActor 隔离，导致 withCheckedContinuation 闭包在主线程同步执行。
        // 用 let 绑定 dropped，MainActor.run 的 @Sendable 闭包只捕获不可变值，避免
        // "reference to captured var in concurrently-executing code" 警告。
        Task.detached(priority: .userInitiated) { [weak self] in
            let dropped = await ShelfDropService.items(from: providers)
            await MainActor.run { [weak self] in
                guard !dropped.isEmpty else {
                    self?.isLoading = false
                    completion?()
                    return
                }
                var finalDropped = dropped
                if let groupID {
                    // v2：拖入既有巢 → 本批条目继承该巢 groupID（成组为默认语义）
                    for i in finalDropped.indices { finalDropped[i].groupID = groupID }
                } else if finalDropped.count > 1 && Defaults[.nestAutoGroupOnBatchDrop] {
                    // 刘海 Shelf 批量拖入仍可走独立开关
                    let gid = UUID()
                    for i in finalDropped.indices { finalDropped[i].groupID = gid }
                }
                // A successful shelf deposit marks the most recent activity.
                NotchTabPreference.lastActivity = .shelfDeposit
                self?.add(finalDropped)
                self?.isLoading = false
                completion?()
            }
        }
    }

    /// 清理失效书签条目。书签解析与 fileExists 是磁盘 I/O，必须离开主线程。
    /// 变化判断：仅当确实存在失效条目时才回写 items，避免无谓的 @Published didSet
    /// 触发持久化与全量重绘。
    func cleanupInvalidItems() {
        let snapshot = items  // MainActor 上快照（Sendable 值类型）
        Task.detached(priority: .utility) { [weak self] in
            var invalidIDs: Set<UUID> = []
            var invalid: [ShelfItem] = []
            for item in snapshot {
                guard case .file(let data) = item.kind else { continue }
                let bookmark = Bookmark(data: data)
                // validate() 标记 async 但内部为同步磁盘 I/O，后台执行不阻塞主线程
                if await bookmark.validate() { continue }
                invalidIDs.insert(item.id)
                invalid.append(item)
            }
            // 无失效条目则不触碰 items，避免无谓持久化与重绘
            guard !invalidIDs.isEmpty else { return }
            // cleanupStoredData 已解耦 @MainActor，可在后台调用
            for item in invalid {
                item.cleanupStoredData()
            }
            // 转为不可变 let，避免在 MainActor.run 的 @Sendable 闭包中引用 captured var
            let finalInvalidIDs = invalidIDs
            let finalInvalid = invalid
            // 用失效 id 集合过滤当前 items（而非快照），保留并发增删期间的新增项
            await MainActor.run { [weak self] in
                self?.items.removeAll { finalInvalidIDs.contains($0.id) }
                // 关闭因清理而变空的桌面巢
                let affectedGroupIDs = Set(finalInvalid.compactMap { $0.groupID })
                for gid in affectedGroupIDs where !(self?.items.contains(where: { $0.groupID == gid }) ?? false) {
                    self?.expandedGroupIDs.remove(gid)
                    Task { @MainActor in
                        FloatingNestManager.shared.closePanel(for: gid)
                    }
                }
            }
        }
    }


    func resolveAndUpdateBookmark(for item: ShelfItem) -> URL? {
        guard case .file(let bookmarkData) = item.kind else { return nil }
        // 复用 ShelfItemResolutionCache（30s TTL），避免每次拖拽/分享/打开都同步 resolve 阻塞主线程。
        // resolvedContext 命中缓存时为纯内存操作；未命中时才执行 bookmark.resolveURL()。
        guard let context = item.resolvedContext(for: bookmarkData) else { return nil }
        if context.bookmark != bookmarkData {
            Log.debug(.shelf, "Bookmark for \(item) stale; refreshing")
            updateBookmark(for: item, bookmark: context.bookmark)
        }
        return context.url
    }
}
