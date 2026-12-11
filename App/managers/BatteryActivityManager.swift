import Foundation
import IOKit.ps

/// 电池状态监听器，基于 IOKit 监听电源/电量/充电/低功耗/充满时间/最大容量的变化。
/// 沙盒内可用，无需额外权限。
@MainActor
class BatteryActivityManager {

    static let shared = BatteryActivityManager()

    var onBatteryLevelChange: ((Float) -> Void)?
    var onMaxCapacityChange: ((Float) -> Void)?
    var onPowerModeChange: ((Bool) -> Void)?
    var onPowerSourceChange: ((Bool) -> Void)?
    var onChargingChange: ((Bool) -> Void)?
    var onTimeToFullChargeChange: ((Int) -> Void)?

    private var batterySource: CFRunLoopSource?
    private var observers: [UUID: @MainActor (BatteryEvent) -> Void] = [:]
    private var previousBatteryInfo: BatteryInfo?
    private var notificationQueue: [BatteryEvent] = []
    private var isProcessingNotifications = false

    enum BatteryEvent {
        case powerSourceChanged(isPluggedIn: Bool)
        case batteryLevelChanged(level: Float)
        case lowPowerModeChanged(isEnabled: Bool)
        case isChargingChanged(isCharging: Bool)
        case timeToFullChargeChanged(time: Int)
        case maxCapacityChanged(capacity: Float)
        case error(description: String)
    }

    enum BatteryError: Error {
        case powerSourceUnavailable
        case batteryInfoUnavailable(String)
        case batteryParameterMissing(String)
    }

    private let defaultBatteryInfo = BatteryInfo(
        isPluggedIn: false,
        isCharging: false,
        currentCapacity: 0,
        maxCapacity: 0,
        isInLowPowerMode: false,
        timeToFullCharge: 0
    )

    private init() {
        startMonitoring()
        setupLowPowerModeObserver()
    }

    /// 监听低功耗模式切换
    private func setupLowPowerModeObserver() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(lowPowerModeChanged),
            name: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil
        )
    }

    @objc private func lowPowerModeChanged() {
        notifyBatteryChanges()
    }

    /// 启动 IOKit 电源变化监听
    private func startMonitoring() {
        guard let powerSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context = context else { return }
            let manager = Unmanaged<BatteryActivityManager>.fromOpaque(context).takeUnretainedValue()
            // IOPS 回调在 RunLoop 线程触发（此处挂在 MainActor 的主 RunLoop），但 C 回调
            // 本身是 nonisolated，notifyBatteryChanges 是 @MainActor 隔离方法，需跳主线程。
            Task { @MainActor in
                manager.notifyBatteryChanges()
            }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() else {
            return
        }
        batterySource = powerSource
        // 使用 .commonModes 而非 .defaultMode：滚动列表、跟踪菜单、模态对话框时
        // runloop 切换到其他 mode，.defaultMode 下的电源事件不投递直到回到 default。
        // .commonModes 确保插拔电源、充电状态变化在任意交互期间都能即时响应。
        CFRunLoopAddSource(CFRunLoopGetCurrent(), powerSource, .commonModes)
    }

    private func stopMonitoring() {
        if let powerSource = batterySource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), powerSource, .commonModes)
            batterySource = nil
        }
    }

    /// 比较前后值，变化则入队通知
    private func checkAndNotify<T: Equatable>(
        previous: T,
        current: T,
        eventGenerator: (T) -> BatteryEvent
    ) {
        if previous != current {
            enqueueNotification(eventGenerator(current))
        }
    }

    /// 检查电池状态变化并通知观察者
    private func notifyBatteryChanges() {
        let batteryInfo = getBatteryInfo()

        if let previousInfo = previousBatteryInfo {
            checkAndNotify(
                previous: previousInfo.isPluggedIn,
                current: batteryInfo.isPluggedIn,
                eventGenerator: { .powerSourceChanged(isPluggedIn: $0) }
            )
            checkAndNotify(
                previous: previousInfo.currentCapacity,
                current: batteryInfo.currentCapacity,
                eventGenerator: { .batteryLevelChanged(level: $0) }
            )
            checkAndNotify(
                previous: previousInfo.isCharging,
                current: batteryInfo.isCharging,
                eventGenerator: { .isChargingChanged(isCharging: $0) }
            )
            checkAndNotify(
                previous: previousInfo.isInLowPowerMode,
                current: batteryInfo.isInLowPowerMode,
                eventGenerator: { .lowPowerModeChanged(isEnabled: $0) }
            )
            checkAndNotify(
                previous: previousInfo.timeToFullCharge,
                current: batteryInfo.timeToFullCharge,
                eventGenerator: { .timeToFullChargeChanged(time: $0) }
            )
            checkAndNotify(
                previous: previousInfo.maxCapacity,
                current: batteryInfo.maxCapacity,
                eventGenerator: { .maxCapacityChanged(capacity: $0) }
            )
        } else {
            // 首次通知
            enqueueNotification(.powerSourceChanged(isPluggedIn: batteryInfo.isPluggedIn))
            enqueueNotification(.batteryLevelChanged(level: batteryInfo.currentCapacity))
            enqueueNotification(.isChargingChanged(isCharging: batteryInfo.isCharging))
            enqueueNotification(.lowPowerModeChanged(isEnabled: batteryInfo.isInLowPowerMode))
            enqueueNotification(.timeToFullChargeChanged(time: batteryInfo.timeToFullCharge))
            enqueueNotification(.maxCapacityChanged(capacity: batteryInfo.maxCapacity))
        }

        previousBatteryInfo = batteryInfo

        // 触发可选闭包回调（类已 @MainActor，本方法已在主线程）。
        onBatteryLevelChange?(batteryInfo.currentCapacity)
        onPowerSourceChange?(batteryInfo.isPluggedIn)
        onChargingChange?(batteryInfo.isCharging)
        onPowerModeChange?(batteryInfo.isInLowPowerMode)
        onTimeToFullChargeChange?(batteryInfo.timeToFullCharge)
        onMaxCapacityChange?(batteryInfo.maxCapacity)
    }

    private func enqueueNotification(_ event: BatteryEvent) {
        notificationQueue.append(event)
        processNextNotification()
    }

    /// 串行处理通知队列，每条间隔 1 秒
    private func processNextNotification() {
        guard !isProcessingNotifications, !notificationQueue.isEmpty else { return }
        isProcessingNotifications = true

        let event = notificationQueue.removeFirst()
        // 类已 @MainActor，Task 继承 MainActor 隔离，可直接访问隔离状态。
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.0))
            guard let self = self else { return }
            self.notifyObservers(event: event)
            self.isProcessingNotifications = false

            if !self.notificationQueue.isEmpty {
                self.processNextNotification()
            }
        }
    }

    /// 初始化时拉取一次电池信息
    func initializeBatteryInfo() -> BatteryInfo {
        previousBatteryInfo = getBatteryInfo()
        guard let batteryInfo = previousBatteryInfo else {
            return BatteryInfo(
                isPluggedIn: false,
                isCharging: false,
                currentCapacity: 0,
                maxCapacity: 0,
                isInLowPowerMode: false,
                timeToFullCharge: 0
            )
        }
        return batteryInfo
    }

    /// 从 IOKit 读取当前电池信息
    private func getBatteryInfo() -> BatteryInfo {
        do {
            guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
                throw BatteryError.powerSourceUnavailable
            }

            guard let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef],
                !sources.isEmpty else {
                throw BatteryError.batteryInfoUnavailable("No power sources available")
            }

            let source = sources.first!

            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else {
                throw BatteryError.batteryInfoUnavailable("Could not get power source description")
            }

            guard let currentCapacity = description[kIOPSCurrentCapacityKey] as? Float else {
                throw BatteryError.batteryParameterMissing("Current capacity")
            }

            guard let maxCapacity = description[kIOPSMaxCapacityKey] as? Float else {
                throw BatteryError.batteryParameterMissing("Max capacity")
            }

            guard let isCharging = description["Is Charging"] as? Bool else {
                throw BatteryError.batteryParameterMissing("Charging state")
            }

            guard let powerSource = description[kIOPSPowerSourceStateKey] as? String else {
                throw BatteryError.batteryParameterMissing("Power source state")
            }

            var batteryInfo = BatteryInfo(
                isPluggedIn: powerSource == kIOPSACPowerValue,
                isCharging: isCharging,
                currentCapacity: currentCapacity,
                maxCapacity: maxCapacity,
                isInLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                timeToFullCharge: 0
            )

            if let timeToFullCharge = description[kIOPSTimeToFullChargeKey] as? Int {
                batteryInfo.timeToFullCharge = timeToFullCharge
            }

            return batteryInfo

        } catch BatteryError.powerSourceUnavailable {
            Log.error(.battery, "⚠️ Error: Power source information unavailable")
            return defaultBatteryInfo
        } catch BatteryError.batteryInfoUnavailable(let reason) {
            Log.error(.battery, "⚠️ Error: Battery information unavailable - \(reason)")
            return defaultBatteryInfo
        } catch BatteryError.batteryParameterMissing(let parameter) {
            Log.error(.battery, "⚠️ Error: Battery parameter missing - \(parameter)")
            return defaultBatteryInfo
        } catch {
            Log.error(.battery, "⚠️ Error: Unexpected error getting battery info - \(error.localizedDescription)")
            return defaultBatteryInfo
        }
    }

    /// 添加观察者，返回稳定 UUID 标识符用于后续移除。
    /// 注意：不可用数组索引作为 ID——remove(at:) 会导致后续索引前移失效。
    func addObserver(_ observer: @escaping @MainActor (BatteryEvent) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    /// 按 UUID 移除观察者（稳定标识，移除不影响其他观察者的 ID）。
    func removeObserver(byId id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func notifyObservers(event: BatteryEvent) {
        // 类已 @MainActor，本方法已在主线程；观察者闭包也是 @MainActor 隔离。
        for observer in observers.values {
            observer(event)
        }
    }

    deinit {
        // BatteryActivityManager 为单例（shared），deinit 不会触发；stopMonitoring()
        // 依赖 @MainActor 隔离的 batterySource，无法在 nonisolated deinit 中调用。
        // 单例生命周期内 RunLoop source 始终存活，无需手动移除。
        NotificationCenter.default.removeObserver(self)
    }

}

/// 电池信息快照
struct BatteryInfo {
    var isPluggedIn: Bool
    var isCharging: Bool
    var currentCapacity: Float
    var maxCapacity: Float
    var isInLowPowerMode: Bool
    var timeToFullCharge: Int
}
