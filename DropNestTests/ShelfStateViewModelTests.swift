import XCTest
@testable import DropNest

/// ShelfStateViewModel 核心逻辑单元测试。
///
/// 覆盖：去重 add、成组 createGroup、解散 dissolveGroup、删除组 deleteGroup、单条移除 remove、
/// 以及「启动加载期间拖入的条目不被磁盘历史覆盖」的合并语义。
///
/// 隔离：每个用例使用独立临时目录 + 注入式 ViewModel，绝不触碰真实用户数据
/// （~/Library/Application Support/DropNest/Shelf/items.json）。
///
/// 注意：ShelfStateViewModel 是 @MainActor，故测试类与 setUp 均标注 @MainActor。
@MainActor
final class ShelfStateViewModelTests: XCTestCase {

    private var vm: ShelfStateViewModel!
    private var tempDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DropNestTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        let persistence = ShelfPersistenceService(directory: tempDirectory)
        vm = ShelfStateViewModel(persistence: persistence)
        // 等后台加载收尾，避免断言与初始赋值竞争。
        await vm.waitUntilInitialLoadFinished()
    }

    override func tearDown() async throws {
        vm = nil
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        try await super.tearDown()
    }

    /// 构造一个纯文本条目（绕开 file/bookmark 相关 IO）。
    private func makeTextItem(_ text: String, id: UUID = UUID()) -> ShelfItem {
        ShelfItem(kind: .text(string: text), id: id)
    }

    // MARK: - add

    /// 重复内容（identityKey 相同）的条目应按 identityKey 去重，且保留先存在的条目。
    func testAddItemsDeduplicates() {
        let idA = UUID()
        let a = makeTextItem("hello", id: idA)
        vm.add([a])
        XCTAssertEqual(vm.items.count, 1)

        // 同内容、不同 id → 视为重复
        let aDup = makeTextItem("hello", id: UUID())
        vm.add([aDup])

        XCTAssertEqual(vm.items.count, 1, "按 identityKey 去重，重复条目不应增加计数")
        XCTAssertEqual(vm.items.first?.id, idA, "去重应保留先存在的条目")
    }

    // MARK: - createGroup

    /// createGroup 应给指定条目赋同一 groupID，未入选条目保持独立。
    func testCreateGroupAssignsGroupID() {
        let i1 = makeTextItem("one")
        let i2 = makeTextItem("two")
        let i3 = makeTextItem("three")
        vm.add([i1, i2, i3])

        let groupID = vm.createGroup(from: [i1.id, i3.id])

        let members = vm.items(inGroup: groupID)
        XCTAssertEqual(members.count, 2, "组内应恰好包含被选中的 2 个条目")
        XCTAssertEqual(Set(members.map { $0.id }), Set([i1.id, i3.id]))
        XCTAssertNil(vm.items.first { $0.id == i2.id }?.groupID,
                     "未入选条目 groupID 应保持 nil")
    }

    // MARK: - dissolveGroup

    /// dissolveGroup 应清除组内条目的 groupID，但条目本身仍保留在文件架中。
    func testDissolveGroupClearsGroupID() {
        let i1 = makeTextItem("one")
        let i2 = makeTextItem("two")
        vm.add([i1, i2])
        let groupID = vm.createGroup(from: [i1.id, i2.id])
        XCTAssertEqual(vm.items(inGroup: groupID).count, 2)

        vm.dissolveGroup(groupID)

        XCTAssertTrue(vm.items(inGroup: groupID).isEmpty, "解散后该组应无条目")
        for item in vm.items {
            XCTAssertNil(item.groupID, "解散后所有条目 groupID 应为 nil")
        }
        XCTAssertEqual(vm.items.count, 2, "解散不应移除条目本身")
    }

    // MARK: - deleteGroup

    /// deleteGroup 应移除组内全部条目，独立条目不受影响。
    func testDeleteGroupRemovesItems() {
        let i1 = makeTextItem("one")
        let i2 = makeTextItem("two")
        let i3 = makeTextItem("three")
        vm.add([i1, i2, i3])
        let groupID = vm.createGroup(from: [i1.id, i2.id])

        vm.deleteGroup(groupID)

        XCTAssertEqual(vm.items.count, 1, "组内条目应被全部移除，仅剩独立条目")
        XCTAssertEqual(vm.items.first?.id, i3.id)
    }

    // MARK: - remove

    /// remove 应移除指定条目。
    func testRemoveItem() {
        let i1 = makeTextItem("one")
        let i2 = makeTextItem("two")
        vm.add([i1, i2])
        XCTAssertEqual(vm.items.count, 2)

        vm.remove(i1)

        XCTAssertEqual(vm.items.count, 1)
        XCTAssertEqual(vm.items.first?.id, i2.id)
    }

    // MARK: - 启动加载合并（回归）

    /// 回归：加载期间拖入的条目排在最前，磁盘历史去重后追加，不允许被覆盖丢失。
    func testMergePendingKeepsNewDropsAndAppendsDiskHistory() {
        let dropped = makeTextItem("dropped-during-load")
        let diskA = makeTextItem("from-disk-a")
        let diskDuplicate = makeTextItem("dropped-during-load")
        let diskB = makeTextItem("from-disk-b")

        let merged = ShelfStateViewModel.mergePending(
            [dropped],
            withLoaded: [diskA, diskDuplicate, diskB]
        )

        XCTAssertEqual(merged.count, 3, "重复的磁盘条目应被去重")
        XCTAssertEqual(merged.first?.id, dropped.id, "加载期间拖入的条目应排在最前")
        XCTAssertFalse(merged.contains { $0.id == diskDuplicate.id }, "与已有条目重复的磁盘条目应被丢弃")
        XCTAssertTrue(merged.contains { $0.id == diskB.id }, "磁盘历史中未重复的条目应保留")
    }

    /// 无待合并条目时直接采用磁盘历史。
    func testMergePendingFallsBackToLoadedWhenNothingPending() {
        let disk = [makeTextItem("a"), makeTextItem("b")]
        let merged = ShelfStateViewModel.mergePending([], withLoaded: disk)
        XCTAssertEqual(merged.map(\.id), disk.map(\.id))
    }

    /// 已有磁盘历史时（自定义目录），加载完成后 items 应等于磁盘内容。
    func testLoadsPersistedItemsFromInjectedDirectory() async throws {
        let persisted = makeTextItem("persisted")
        let persistence = ShelfPersistenceService(directory: tempDirectory)
        persistence.saveImmediately([persisted])

        let reloaded = ShelfStateViewModel(persistence: persistence)
        await reloaded.waitUntilInitialLoadFinished()

        XCTAssertEqual(reloaded.items.count, 1)
        XCTAssertEqual(reloaded.items.first?.id, persisted.id)
    }
}
