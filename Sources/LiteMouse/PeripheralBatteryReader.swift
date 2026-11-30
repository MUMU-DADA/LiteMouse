import Foundation
import IOKit
import IOKit.hid
import LiteMouseCore

/// On-demand wireless battery & model-name reader for external keyboards and mice.
/// Opens ONLY vendor-defined non-input HID channels (`0xFF00` Logitech HID++, `0xFF02` Compx 2.4G)
/// for ~20-50ms on a background utility queue and closes them immediately — zero permanent handles.
final class PeripheralBatteryReader {
    private static let logitechVendorID = 0x046D
    private static let compxVendorID = 0x3554
    private static let queryRunLoopMode = CFRunLoopMode("local.litemouse.hidquery" as CFString)

    private struct LogitechFeatureCache {
        var devIndex: UInt8
        var featureID: UInt16
        var featureIndex: UInt8
    }

    private let queue = DispatchQueue(label: "local.litemouse.battery", qos: .utility)
    private var logitechFeatureByGroup: [String: LogitechFeatureCache] = [:]
    private var resolvedNamesByGroup: [String: String] = [:]
    private var cachedBatteriesByGroup: [String: BatteryReading] = [:]
    private var lastQueryTime: CFAbsoluteTime = 0
    private var isRefreshing = false

    var onTelemetryUpdated: (([String: BatteryReading], [String: String]) -> Void)?

    /// Prunes cached battery/name entries for devices that were physically unplugged.
    func pruneDisconnected(activeGroups: Set<String>) {
        queue.async { [weak self] in
            guard let self else { return }
            self.cachedBatteriesByGroup = self.cachedBatteriesByGroup.filter { activeGroups.contains($0.key) }
            self.resolvedNamesByGroup = self.resolvedNamesByGroup.filter { activeGroups.contains($0.key) }
            self.logitechFeatureByGroup = self.logitechFeatureByGroup.filter { activeGroups.contains($0.key) }
        }
    }

    /// Triggers an asynchronous battery query if needed (e.g., on hotplug, menu open, wake from mouse sleep, or periodic refresh).
    func refresh(for snapshot: PeripheralSnapshot, minAgeSeconds: TimeInterval = 0) {
        let items = snapshot.keyboardItems + snapshot.mouseItems
        guard !items.isEmpty else { return }

        queue.async { [weak self] in
            guard let self, !self.isRefreshing else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let anyMissing = items.contains { self.cachedBatteriesByGroup[$0.groupKey] == nil }
            if !anyMissing && minAgeSeconds > 0 && (now - self.lastQueryTime) < minAgeSeconds {
                return
            }

            self.isRefreshing = true
            defer {
                self.lastQueryTime = CFAbsoluteTimeGetCurrent()
                self.isRefreshing = false
            }

            var changed = false
            for item in items {
                // 1. Standard IORegistry BatteryPercent (Apple / BLE HID Battery Service)
                if let ioregPct = Self.readIORegistryBatteryPercent(for: item) {
                    let reading = BatteryReading(percent: ioregPct, isCharging: false)
                    if self.cachedBatteriesByGroup[item.groupKey] != reading {
                        self.cachedBatteriesByGroup[item.groupKey] = reading
                        changed = true
                    }
                    continue
                }

                // 2. Logitech HID++ 2.0 wireless receiver (0x046D, UsagePage 0xFF00, Usage 0x01)
                if item.vendorID == Self.logitechVendorID, item.locationID != 0 {
                    let (reading, modelName) = self.queryLogitechReceiver(item: item)
                    if let modelName, !modelName.isEmpty, self.resolvedNamesByGroup[item.groupKey] != modelName {
                        self.resolvedNamesByGroup[item.groupKey] = modelName
                        changed = true
                    }
                    if let reading, self.cachedBatteriesByGroup[item.groupKey] != reading {
                        self.cachedBatteriesByGroup[item.groupKey] = reading
                        changed = true
                    }
                    continue
                }

                // 3. Compx 2.4G wireless receiver (0x3554, UsagePage 0xFF02, Usage 0x02)
                if item.vendorID == Self.compxVendorID, item.locationID != 0 {
                    if let reading = self.queryCompxReceiver(item: item),
                       self.cachedBatteriesByGroup[item.groupKey] != reading {
                        self.cachedBatteriesByGroup[item.groupKey] = reading
                        changed = true
                    }
                    continue
                }
            }

            if changed {
                let batteries = self.cachedBatteriesByGroup
                let names = self.resolvedNamesByGroup
                DispatchQueue.main.async { [weak self] in
                    self?.onTelemetryUpdated?(batteries, names)
                }
            }
        }
    }

    // MARK: - Vendor HID Session Helper

    private final class ShortHIDSession {
        private let device: IOHIDDevice
        private let runLoop: CFRunLoop
        private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        private var matchedPacket: [UInt8]?
        private var predicate: (([UInt8]) -> Bool)?

        init?(service: io_service_t) {
            guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, service),
                  IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
                buffer.deallocate()
                return nil
            }
            self.device = dev
            self.runLoop = CFRunLoopGetCurrent()
            IOHIDDeviceScheduleWithRunLoop(dev, runLoop, PeripheralBatteryReader.queryRunLoopMode.rawValue)
            IOHIDDeviceRegisterInputReportCallback(
                dev,
                buffer,
                64,
                { ctx, _, _, _, _, ptr, len in
                    guard let ctx else { return }
                    let session = Unmanaged<ShortHIDSession>.fromOpaque(ctx).takeUnretainedValue()
                    let bytes = Array(UnsafeBufferPointer(start: ptr, count: len))
                    if session.predicate?(bytes) == true {
                        session.matchedPacket = bytes
                        CFRunLoopStop(session.runLoop)
                    }
                },
                Unmanaged.passUnretained(self).toOpaque()
            )
        }

        deinit {
            IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(device, runLoop, PeripheralBatteryReader.queryRunLoopMode.rawValue)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            buffer.deallocate()
        }

        func request(
            reportID: Int,
            payload: [UInt8],
            timeout: TimeInterval = 0.14,
            matching: @escaping ([UInt8]) -> Bool
        ) -> [UInt8]? {
            matchedPacket = nil
            predicate = matching
            var out = payload
            guard IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, reportID, &out, out.count) == kIOReturnSuccess else {
                predicate = nil
                return nil
            }
            let deadline = CFAbsoluteTimeGetCurrent() + timeout
            while matchedPacket == nil {
                let remaining = deadline - CFAbsoluteTimeGetCurrent()
                if remaining <= 0 { break }
                CFRunLoopRunInMode(PeripheralBatteryReader.queryRunLoopMode, min(remaining, 0.04), false)
            }
            predicate = nil
            return matchedPacket
        }
    }

    private static func findVendorHIDService(vendorID: Int, locationID: Int, usagePage: Int, usage: Int) -> io_service_t {
        var iter: io_iterator_t = 0
        guard let matching = IOServiceMatching(kIOHIDDeviceKey),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS,
              iter != 0 else {
            return 0
        }
        defer { IOObjectRelease(iter) }

        while case let svc = IOIteratorNext(iter), svc != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = props?.takeRetainedValue() as? [String: Any] {
                let v = (dict[kIOHIDVendorIDKey as String] as? NSNumber)?.intValue ?? 0
                let loc = (dict[kIOHIDLocationIDKey as String] as? NSNumber)?.intValue ?? 0
                let up = (dict[kIOHIDPrimaryUsagePageKey as String] as? NSNumber)?.intValue ?? 0
                let u = (dict[kIOHIDPrimaryUsageKey as String] as? NSNumber)?.intValue ?? 0
                if v == vendorID && loc == locationID && up == usagePage && u == usage {
                    return svc
                }
            }
            IOObjectRelease(svc)
        }
        return 0
    }

    // MARK: - Logitech HID++ 2.0

    private func queryLogitechReceiver(item: ConnectedPeripheral) -> (BatteryReading?, String?) {
        let svc = Self.findVendorHIDService(
            vendorID: item.vendorID,
            locationID: item.locationID,
            usagePage: 0xFF00,
            usage: 0x01
        )
        guard svc != 0 else { return (nil, nil) }
        defer { IOObjectRelease(svc) }
        guard let session = ShortHIDSession(service: svc) else { return (nil, nil) }

        var resolvedName = resolvedNamesByGroup[item.groupKey]

        // Receiver pairing register (0xFF 0x83 0xB5 0x40) replies in ~2ms even when wireless mouse is sleeping!
        if resolvedName == nil {
            if let pairResp = session.request(
                reportID: 0x10,
                payload: [0x10, 0xFF, 0x83, 0xB5, 0x40, 0x00, 0x00],
                timeout: 0.08,
                matching: { $0.count >= 7 && $0[1] == 0xFF && ($0[2] == 0x83 || $0[2] == 0x8F) }
            ), pairResp[2] == 0x83, pairResp.count >= 7 {
                let nameLen = min(Int(pairResp[5]), pairResp.count - 6)
                if nameLen > 0 {
                    let slice = pairResp[6..<(6 + nameLen)].prefix(while: { $0 != 0 })
                    if let s = String(bytes: slice, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                        resolvedName = s
                    }
                }
            }
        }

        // Candidate wireless slot indices (1 is primary on Lightspeed; 1..3 covers multi-slot Unifying/Bolt)
        let candidateSlots: [UInt8] = {
            if let cached = logitechFeatureByGroup[item.groupKey] {
                return [cached.devIndex]
            }
            return [0x01, 0x02]
        }()

        for devIdx in candidateSlots {
            // Upgrade short receiver name (e.g. "G502") to marketing model name if device is awake
            if resolvedName == nil || (resolvedName?.count ?? 0) <= 6 {
                if let awakeName = Self.queryLogitechMarketingName(session: session, devIndex: devIdx) {
                    resolvedName = awakeName
                }
            }

            if let cached = logitechFeatureByGroup[item.groupKey], cached.devIndex == devIdx {
                if let reading = Self.readLogitechBatteryByFeature(
                    session: session,
                    devIndex: devIdx,
                    featureID: cached.featureID,
                    featureIndex: cached.featureIndex
                ) {
                    return (reading, resolvedName)
                }
                // Device is likely idle-sleeping (`0x8F`); stop immediately without slow probing.
                return (nil, resolvedName)
            }

            // Discover supported HID++ 2.0 battery feature in priority order
            for featureID: UInt16 in [0x1004, 0x1000, 0x1001, 0x1F20] {
                guard let rootResp = session.request(
                    reportID: 0x10,
                    payload: [0x10, devIdx, 0x00, 0x0E, UInt8(featureID >> 8), UInt8(featureID & 0xFF), 0x00],
                    timeout: 0.10,
                    matching: { $0.count >= 7 && $0[1] == devIdx && ($0[2] == 0x00 || $0[2] == 0x8F) }
                ) else {
                    break
                }
                // 0x8F means wireless device at devIdx is currently asleep or absent -> skip remaining features for this slot
                if rootResp[2] == 0x8F {
                    break
                }
                let featIdx = rootResp[4]
                if featIdx != 0 {
                    logitechFeatureByGroup[item.groupKey] = LogitechFeatureCache(
                        devIndex: devIdx,
                        featureID: featureID,
                        featureIndex: featIdx
                    )
                    let reading = Self.readLogitechBatteryByFeature(
                        session: session,
                        devIndex: devIdx,
                        featureID: featureID,
                        featureIndex: featIdx
                    )
                    return (reading, resolvedName)
                }
            }
        }

        return (nil, resolvedName)
    }

    private static func queryLogitechMarketingName(session: ShortHIDSession, devIndex: UInt8) -> String? {
        guard let featResp = session.request(
            reportID: 0x10,
            payload: [0x10, devIndex, 0x00, 0x0E, 0x00, 0x05, 0x00],
            timeout: 0.08,
            matching: { $0.count >= 7 && $0[1] == devIndex && ($0[2] == 0x00 || $0[2] == 0x8F) }
        ), featResp[2] == 0x00, featResp[4] != 0 else {
            return nil
        }

        let fIdx = featResp[4]
        guard let lenResp = session.request(
            reportID: 0x10,
            payload: [0x10, devIndex, fIdx, 0x0E, 0x00, 0x00, 0x00],
            timeout: 0.08,
            matching: { $0.count >= 7 && $0[1] == devIndex && ($0[2] == fIdx || $0[2] == 0x8F) }
        ), lenResp[2] == fIdx else {
            return nil
        }

        let totalLen = min(Int(lenResp[4]), 48)
        guard totalLen > 0 else { return nil }

        var rawBytes: [UInt8] = []
        while rawBytes.count < totalLen {
            guard let chunk = session.request(
                reportID: 0x10,
                payload: [0x10, devIndex, fIdx, 0x1E, UInt8(rawBytes.count), 0x00, 0x00],
                timeout: 0.08,
                matching: { $0.count >= 7 && $0[1] == devIndex && ($0[2] == fIdx || $0[2] == 0x8F) }
            ), chunk[2] == fIdx, chunk.count > 4 else {
                break
            }
            let slice = chunk.dropFirst(4).prefix(totalLen - rawBytes.count)
            if slice.isEmpty { break }
            rawBytes.append(contentsOf: slice)
        }

        guard var full = String(bytes: rawBytes.prefix(while: { $0 != 0 }), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !full.isEmpty else {
            return nil
        }
        // Trim verbose suffix like " Wireless Gaming Mouse" for cleaner menu display
        for suffix in [" Wireless Gaming Mouse", " Gaming Mouse", " Wireless Mouse", " Wireless Keyboard"] {
            if full.hasSuffix(suffix) {
                full = String(full.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return full
    }

    private static func readLogitechBatteryByFeature(
        session: ShortHIDSession,
        devIndex: UInt8,
        featureID: UInt16,
        featureIndex: UInt8
    ) -> BatteryReading? {
        // UnifiedBattery (0x1004) uses function 1 (getStatus); 0x1000 / 0x1001 / 0x1F20 use function 0
        let fnIndex: UInt8 = (featureID == 0x1004) ? 0x01 : 0x00
        let fnByte = (fnIndex << 4) | 0x0E
        guard let resp = session.request(
            reportID: 0x10,
            payload: [0x10, devIndex, featureIndex, fnByte, 0x00, 0x00, 0x00],
            timeout: 0.10,
            matching: { $0.count >= 7 && $0[1] == devIndex && ($0[2] == featureIndex || $0[2] == 0x8F) }
        ), resp[2] == featureIndex, resp.count >= 7 else {
            return nil
        }

        let params = Array(resp.dropFirst(4))
        switch featureID {
        case 0x1004:
            return BatteryProtocolParser.parseLogitech1004(params: params)
        case 0x1000:
            return BatteryProtocolParser.parseLogitech1000(params: params)
        case 0x1001:
            return BatteryProtocolParser.parseLogitech1001(params: params)
        case 0x1F20:
            return BatteryProtocolParser.parseLogitech1F20(params: params)
        default:
            return nil
        }
    }

    // MARK: - Compx 2.4G (0x3554, UsagePage 0xFF02, Usage 0x02)

    private func queryCompxReceiver(item: ConnectedPeripheral) -> BatteryReading? {
        let svc = Self.findVendorHIDService(
            vendorID: item.vendorID,
            locationID: item.locationID,
            usagePage: 0xFF02,
            usage: 0x02
        )
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard let session = ShortHIDSession(service: svc) else { return nil }

        let request = BatteryProtocolParser.makeCompxBatteryRequest()
        guard let resp = session.request(
            reportID: 0x13,
            payload: request,
            timeout: 0.16,
            matching: { BatteryProtocolParser.parseCompxBatteryResponse($0) != nil }
        ) else {
            return nil
        }
        return BatteryProtocolParser.parseCompxBatteryResponse(resp)
    }

    // MARK: - Standard macOS IORegistry BatteryPercent

    private static func readIORegistryBatteryPercent(for item: ConnectedPeripheral) -> Int? {
        guard item.vendorID != 0 || item.locationID != 0 else { return nil }
        var iter: io_iterator_t = 0
        guard let matching = IOServiceMatching(kIOHIDDeviceKey),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS,
              iter != 0 else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any] else { continue }
            let v = (dict[kIOHIDVendorIDKey as String] as? NSNumber)?.intValue ?? 0
            let p = (dict[kIOHIDProductIDKey as String] as? NSNumber)?.intValue ?? 0
            let loc = (dict[kIOHIDLocationIDKey as String] as? NSNumber)?.intValue ?? 0
            if v == item.vendorID && p == item.productID && (item.locationID == 0 || loc == item.locationID) {
                if let bp = (dict["BatteryPercent"] as? NSNumber)?.intValue, (1...100).contains(bp) {
                    return bp
                }
                if let cfVal = IORegistryEntrySearchCFProperty(
                    svc,
                    kIOServicePlane,
                    "BatteryPercent" as CFString,
                    kCFAllocatorDefault,
                    IOOptionBits(kIORegistryIterateRecursively)
                ), let num = cfVal as? NSNumber, (1...100).contains(num.intValue) {
                    return num.intValue
                }
            }
        }
        return nil
    }
}
