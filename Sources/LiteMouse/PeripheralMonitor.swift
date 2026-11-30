import AppKit
import Foundation
import IOKit
import IOKit.hid
import LiteMouseCore

/// Event-driven external keyboard & mouse hotplug monitor backed by IOKit `IONotificationPort`,
/// paired with on-demand vendor HID battery & device-name telemetry.
final class PeripheralMonitor {
    private var notifyPort: IONotificationPortRef?
    private var matchedIterator: io_iterator_t = 0
    private var terminatedIterator: io_iterator_t = 0
    private var wakeObserver: NSObjectProtocol?
    private var coalesceWorkItem: DispatchWorkItem?
    private var hotplugBatteryWorkItem: DispatchWorkItem?
    private var periodicBatteryTimer: DispatchSourceTimer?

    private let batteryReader = PeripheralBatteryReader()
    private var cachedBatteriesByGroup: [String: BatteryReading] = [:]
    private var cachedNamesByGroup: [String: String] = [:]

    private var interfacesByEntryID: [UInt64: HIDInterfaceRecord] = [:]
    private(set) var snapshot: PeripheralSnapshot = .empty

    var onSnapshotChanged: ((PeripheralSnapshot) -> Void)?

    init() {
        batteryReader.onTelemetryUpdated = { [weak self] batteries, names in
            guard let self else { return }
            self.cachedBatteriesByGroup = batteries
            self.cachedNamesByGroup = names
            self.recomputeAndPublishIfChanged()
        }
    }

    deinit {
        stop()
    }

    func start() {
        stop()

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            resyncAllSynchronously()
            return
        }
        notifyPort = port

        if let runLoopSource = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        if let matchDict = IOServiceMatching(kIOHIDDeviceKey) {
            let kr = IOServiceAddMatchingNotification(
                port,
                kIOFirstMatchNotification,
                matchDict,
                { refcon, iterator in
                    guard let refcon else { return }
                    let monitor = Unmanaged<PeripheralMonitor>.fromOpaque(refcon).takeUnretainedValue()
                    monitor.handleMatched(iterator: iterator, notifyAsync: true)
                },
                selfPtr,
                &matchedIterator
            )
            if kr == KERN_SUCCESS, matchedIterator != 0 {
                handleMatched(iterator: matchedIterator, notifyAsync: false)
            }
        }

        if let termDict = IOServiceMatching(kIOHIDDeviceKey) {
            let kr = IOServiceAddMatchingNotification(
                port,
                kIOTerminatedNotification,
                termDict,
                { refcon, iterator in
                    guard let refcon else { return }
                    let monitor = Unmanaged<PeripheralMonitor>.fromOpaque(refcon).takeUnretainedValue()
                    monitor.handleTerminated(iterator: iterator, notifyAsync: true)
                },
                selfPtr,
                &terminatedIterator
            )
            if kr == KERN_SUCCESS, terminatedIterator != 0 {
                handleTerminated(iterator: terminatedIterator, notifyAsync: false)
            }
        }

        snapshot = buildCurrentSnapshot()
        updatePeriodicBatteryTimer()
        batteryReader.refresh(for: snapshot, minAgeSeconds: 0)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.resyncAllAndNotifyIfNeeded()
            self?.refreshBatteries(minAgeSeconds: 0)
        }
    }

    func stop() {
        coalesceWorkItem?.cancel()
        coalesceWorkItem = nil
        hotplugBatteryWorkItem?.cancel()
        hotplugBatteryWorkItem = nil
        stopPeriodicBatteryTimer()

        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }

        if matchedIterator != 0 {
            IOObjectRelease(matchedIterator)
            matchedIterator = 0
        }
        if terminatedIterator != 0 {
            IOObjectRelease(terminatedIterator)
            terminatedIterator = 0
        }
        if let port = notifyPort {
            if let runLoopSource = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            }
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        interfacesByEntryID.removeAll()
    }

    func refreshBatteries(minAgeSeconds: TimeInterval = 15) {
        batteryReader.refresh(for: snapshot, minAgeSeconds: minAgeSeconds)
    }

    private func handleMatched(iterator: io_iterator_t, notifyAsync: Bool) {
        var changed = false
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let record = Self.readInterfaceRecord(from: service) {
                interfacesByEntryID[record.registryEntryID] = record
                changed = true
            }
        }
        if notifyAsync && changed {
            scheduleCoalescedPublish(triggerBatteryRefresh: true)
        }
    }

    private func handleTerminated(iterator: io_iterator_t, notifyAsync: Bool) {
        var changed = false
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var entryID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS {
                if interfacesByEntryID.removeValue(forKey: entryID) != nil {
                    changed = true
                }
            }
        }
        if notifyAsync && changed {
            scheduleCoalescedPublish(triggerBatteryRefresh: false)
        }
    }

    private func scheduleCoalescedPublish(triggerBatteryRefresh: Bool) {
        coalesceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recomputeAndPublishIfChanged()
            self.updatePeriodicBatteryTimer()
            if triggerBatteryRefresh {
                self.scheduleHotplugBatteryProbe()
            }
        }
        coalesceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: item)
    }

    private func scheduleHotplugBatteryProbe() {
        hotplugBatteryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.batteryReader.refresh(for: self.snapshot, minAgeSeconds: 0)
        }
        hotplugBatteryWorkItem = work
        // Wait briefly after USB/BT attach so wireless receiver firmware handshake settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func updatePeriodicBatteryTimer() {
        let shouldRun = snapshot.indicatorState != .disconnected
        if shouldRun {
            guard periodicBatteryTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            // Gentle 3-minute interval with 30s kernel coalescing leeway; completely stopped when unplugged.
            timer.schedule(deadline: .now() + 180, repeating: 180, leeway: .seconds(30))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.batteryReader.refresh(for: self.snapshot, minAgeSeconds: 60)
            }
            periodicBatteryTimer = timer
            timer.resume()
        } else {
            stopPeriodicBatteryTimer()
        }
    }

    private func stopPeriodicBatteryTimer() {
        periodicBatteryTimer?.cancel()
        periodicBatteryTimer = nil
    }

    private func buildCurrentSnapshot() -> PeripheralSnapshot {
        let base = PeripheralClassifier.summarize(interfacesByEntryID.values)
        let activeKeys = base.allGroupKeys
        cachedBatteriesByGroup = cachedBatteriesByGroup.filter { activeKeys.contains($0.key) }
        cachedNamesByGroup = cachedNamesByGroup.filter { activeKeys.contains($0.key) }
        batteryReader.pruneDisconnected(activeGroups: activeKeys)
        return base.applyingTelemetry(
            batteriesByGroup: cachedBatteriesByGroup,
            namesByGroup: cachedNamesByGroup
        )
    }

    private func recomputeAndPublishIfChanged() {
        let updated = buildCurrentSnapshot()
        guard updated != snapshot else { return }
        snapshot = updated
        onSnapshotChanged?(updated)
    }

    private func resyncAllSynchronously() {
        var iter: io_iterator_t = 0
        guard let matching = IOServiceMatching(kIOHIDDeviceKey),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS,
              iter != 0 else {
            return
        }
        defer { IOObjectRelease(iter) }

        var fresh: [UInt64: HIDInterfaceRecord] = [:]
        while case let service = IOIteratorNext(iter), service != 0 {
            defer { IOObjectRelease(service) }
            if let record = Self.readInterfaceRecord(from: service) {
                fresh[record.registryEntryID] = record
            }
        }
        interfacesByEntryID = fresh
        snapshot = buildCurrentSnapshot()
    }

    private func resyncAllAndNotifyIfNeeded() {
        let previous = snapshot
        resyncAllSynchronously()
        updatePeriodicBatteryTimer()
        if snapshot != previous {
            onSnapshotChanged?(snapshot)
        }
    }

    private static func readInterfaceRecord(from service: io_service_t) -> HIDInterfaceRecord? {
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS else {
            return nil
        }

        var cfProps: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &cfProps, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = cfProps?.takeRetainedValue() as? [String: Any] else {
            return nil
        }

        let transport = (dict[kIOHIDTransportKey as String] as? String) ?? ""
        let isBuiltIn = (dict[kIOHIDBuiltInKey as String] as? Bool) ?? false
        let vendorID = (dict[kIOHIDVendorIDKey as String] as? NSNumber)?.intValue ?? 0
        let productID = (dict[kIOHIDProductIDKey as String] as? NSNumber)?.intValue ?? 0
        let locationID = (dict[kIOHIDLocationIDKey as String] as? NSNumber)?.intValue ?? 0
        let primaryUsagePage = (dict[kIOHIDPrimaryUsagePageKey as String] as? NSNumber)?.intValue ?? 0
        let primaryUsage = (dict[kIOHIDPrimaryUsageKey as String] as? NSNumber)?.intValue ?? 0
        let product = (dict[kIOHIDProductKey as String] as? String) ?? ""
        let manufacturer = (dict[kIOHIDManufacturerKey as String] as? String) ?? ""
        let serial = (dict[kIOHIDSerialNumberKey as String] as? String)
            ?? (dict[kIOHIDPhysicalDeviceUniqueIDKey as String] as? String)
            ?? ""
        let batteryPercent = (dict["BatteryPercent"] as? NSNumber)?.intValue

        return HIDInterfaceRecord(
            registryEntryID: entryID,
            transport: transport,
            isBuiltIn: isBuiltIn,
            vendorID: vendorID,
            productID: productID,
            locationID: locationID,
            primaryUsagePage: primaryUsagePage,
            primaryUsage: primaryUsage,
            product: product,
            manufacturer: manufacturer,
            serialNumber: serial,
            batteryPercent: batteryPercent
        )
    }
}
