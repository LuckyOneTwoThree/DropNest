# 更新日志

本文件记录 DropNest 各版本的重要变更。

格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

> 说明：v1.0.0 之前的历史未留存结构化记录，早期变更请查阅
> [提交历史](https://github.com/LuckyOneTwoThree/DropNest/commits/main)。

---

## [Unreleased]

对应 `v1.1.1 (build 273)` 之后的一轮质量加固：以「数据不丢、资源不漏、错误不静默」为目标，
按优先级修掉 9 项确证缺陷，并首次让单元测试真正跑起来。

### 修复 · 数据安全

- **文件架启动期丢数据**：应用启动时异步从磁盘加载 `items`，若加载完成前用户已拖入文件，
  加载结果会整体覆盖内存内容，拖入的条目连同其 bookmark 一并丢失。现改为
  `mergePending(_:withLoaded:)` 合并——启动期拖入的条目保留在头部，磁盘历史按 `identityKey`
  去重后追加，且合并结果会立刻回写磁盘。
- **单实例竞态互杀**：旧方案靠两个进程互发 `Die` 分布式通知，同时启动时双方可能互相杀死，
  结果是两个实例都没了。改用 `flock(LOCK_EX | LOCK_NB)` 文件锁（锁文件位于
  `Application Support/DropNest/instance.lock`），拿不到锁的一方不进入初始化直接退出；
  对旧版本只单向发送一次 `Die` 通知以兼容升级，**不再监听**该通知（否则会被旧版反杀）。
- **启动期退出覆盖真实数据**：上述「拿不到锁就退出」是一条新路径，若走
  `applicationWillTerminate` 的兜底落盘，会用尚为空的 `items` 把真实文件架数据写成 `[]`。
  现以 `didFinishLaunching` 门控，启动未完成时跳过落盘。
- **单元测试污染真实用户数据**：此前 `ShelfStateViewModel` 只能以单例形态访问，测试直接读写用户的
  `items.json`。现抽出 `ShelfPersistenceService.init(directory:)` 与
  `ShelfStateViewModel.init(persistence:)` 注入点，每个用例使用独立临时目录。

### 修复 · 资源与可靠性

- **多屏窗口 observer 泄漏**：`cleanupWindows` 关闭窗口时未注销对应的 `NSWindow` 通知观察者；
  `adjustWindowPosition` 更严重——在遍历 `windows.keys` 的过程中删除字典元素，属于未定义行为，
  多屏热插拔时可能崩溃。现抽出 `teardownWindow(_:)`（close + 移除空间 + 注销观察者）供两处共用，
  后者改为先收集 `staleUUIDs` 再统一删除。
- **XPC 超时形同虚设**：`withXPC` 原为每次调用派生一个固定 sleep 的 Task，调用结束也不取消，
  3 秒内的高频调用会累积大量孤儿 Task；且超时后连接仍处于「半死」状态，后续调用继续挂起。
  现改为可取消的 `timeoutTask`，正常/出错路径均 `cancel()`，超时同时 `invalidate()` 并置空连接以自愈。
  （注：不能用 `withThrowingTaskGroup` 做超时竞速——group 退出前会等待所有子任务，
  XPC 永不回调时反而彻底卡死。）
- **剪贴板 blob 孤儿文件**：条目被淘汰或清空后，其图片/文件类 blob 仍留在磁盘上无限累积。
  现于启动加载完成后做一次对账：以三条 blobName 字段建立引用集，后台扫描目录删除无引用文件；
  为避开「已写入但尚未进 `items`」的窗口期，**只删除 mtime 早于 10 分钟的文件**。

### 修复 · 可观测性

- **80 处 `print` / `NSLog` 全部替换**为统一日志门面 `Log`（`App/helpers/Log.swift`）：
  8 个分类（app / shelf / clipboard / xpc / display / media / hud / ui）× 5 个级别，
  统一 `os.Logger` 输出，支持 Console.app 按分类过滤与级别筛选。
  门面内部采用「函数内立即求值」而非 `@escaping @autoclosure`——后者会让 80 个调用点
  在转义闭包中被迫补写 `self.`，可读性代价过高。

### 工程

- **单元测试此前从未运行**：`DropNestTests/` 下的 5 个文件、33 个用例是孤儿文件——
  工程里只有 `DropNest` 与 `DropNestXPCHelper` 两个 `PBXNativeTarget`，
  测试从未被编译过哪怕一次。现补齐 hosted test target（`TEST_HOST` / `BUNDLE_LOADER`）、
  shared scheme 的 `TestAction`，并在 CI 构建前加入 `xcodebuild test` 门禁。
  门禁上线后立刻抓出 3 个真实错误，其中 2 个是「没有 CI 就永远暴露不了」的。
- **测试用例污染全局状态**：`DropNestManagerTests` / `ShakeGestureDetectorTests` 直接改写真实
  `Defaults` 与系统音量而不还原，会污染同进程内其他用例并遗留到用户配置。
  现统一 `setUp` 存原值、`tearDown` 还原。
- **死代码清理**：移除从未赋值的 `AppDelegate.statusItem`、随之失效的 `timer` /
  `closeNotchTask` / `togglePopover` / `showMenu` / `quitAction`（已由 `MenuBarExtra` 取代），
  以及 `ClipboardFilter.promiseOnlyTypes`、`TemporaryFileStorageService.createFile(at:data:)`。
- CI：测试与发布构建使用独立 DerivedData（`build/tests`），产物定位收紧为
  `Products/Release`，避免 Debug 产物被打进 DMG。

### 已知限制

- 分发仍为 ad-hoc 签名，未经 Developer ID 签名与公证，首次打开需在「系统设置 → 隐私与安全性」放行。
- 非沙盒 XPC Helper 未校验调用方 audit token，本机任意进程理论上可直接连接并调用显示/亮度接口。
  该修复需真机验证，暂未合入。

---

## [1.1.1] - 2026-09-15

### 修复

- 修复 Swift 找不到 `kCGNullDirectDisplayID` 导致的编译失败。

---

## [1.1.0] - 2026-08-10

### 变更

- 版本号推进至 1.1.0（build 272）。

---

## [1.0.0] - 2026-08-10

首个正式版本。

### 修复

- 修复清空 / 关闭暂存巢时的视觉卡顿，来源有三：
  1. **时序倒置**——`clearAll` / `dissolveGroup` / `remove` 改为先关面板再改 `items`，
     避免 `items` 变更触发面板内容闪空、下一帧才关闭面板。
  2. **SwiftUI 无用重绘**——新增 `detachContentView()`，面板丢弃前清除 `contentView`，
     断开 `NSHostingView` 的 `@StateObject` 订阅，避免已隐藏面板仍响应 `items` 变更重绘。
  3. **无效 bookmark 解析**——`cleanupStoredData` 先判断 `isTemporary`，
     非临时文件直接返回，避免大量 `MainActor` task 排队。
- 新增 `closeAllPanels()` 替代 `clearAll` 对 `dockAll` 的误用。
