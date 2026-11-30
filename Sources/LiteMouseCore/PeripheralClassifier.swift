import Foundation

public enum PeripheralRole: String, Equatable, Sendable {
    case keyboard
    case mouse
}

public struct HIDInterfaceRecord: Equatable, Sendable {
    public var registryEntryID: UInt64
    public var transport: String
    public var isBuiltIn: Bool
    public var vendorID: Int
    public var productID: Int
    public var locationID: Int
    public var primaryUsagePage: Int
    public var primaryUsage: Int
    public var product: String
    public var manufacturer: String
    public var serialNumber: String
    public var batteryPercent: Int?

    public init(
        registryEntryID: UInt64,
        transport: String,
        isBuiltIn: Bool = false,
        vendorID: Int = 0,
        productID: Int = 0,
        locationID: Int = 0,
        primaryUsagePage: Int,
        primaryUsage: Int,
        product: String = "",
        manufacturer: String = "",
        serialNumber: String = "",
        batteryPercent: Int? = nil
    ) {
        self.registryEntryID = registryEntryID
        self.transport = transport
        self.isBuiltIn = isBuiltIn
        self.vendorID = vendorID
        self.productID = productID
        self.locationID = locationID
        self.primaryUsagePage = primaryUsagePage
        self.primaryUsage = primaryUsage
        self.product = product
        self.manufacturer = manufacturer
        self.serialNumber = serialNumber
        self.batteryPercent = batteryPercent
    }
}

public enum PeripheralIndicatorState: Equatable, Sendable {
    /// Neither external keyboard nor external mouse is connected.
    case disconnected
    /// Only one of external keyboard or external mouse is connected.
    case partial
    /// Both external keyboard and external mouse are connected.
    case bothConnected
}

public struct ConnectedPeripheral: Equatable, Sendable {
    public var groupKey: String
    public var role: PeripheralRole
    public var displayName: String
    public var manufacturer: String
    public var vendorID: Int
    public var productID: Int
    public var locationID: Int
    public var battery: BatteryReading?

    public init(
        groupKey: String,
        role: PeripheralRole,
        displayName: String,
        manufacturer: String = "",
        vendorID: Int = 0,
        productID: Int = 0,
        locationID: Int = 0,
        battery: BatteryReading? = nil
    ) {
        self.groupKey = groupKey
        self.role = role
        self.displayName = displayName
        self.manufacturer = manufacturer
        self.vendorID = vendorID
        self.productID = productID
        self.locationID = locationID
        self.battery = battery
    }

    public var menuSummary: String {
        if let battery {
            return "\(displayName) · \(battery.formattedMenuText)"
        }
        return displayName
    }
}

public struct PeripheralSnapshot: Equatable, Sendable {
    public var keyboardItems: [ConnectedPeripheral]
    public var mouseItems: [ConnectedPeripheral]

    public static let empty = PeripheralSnapshot(keyboardItems: [], mouseItems: [])

    public init(keyboardItems: [ConnectedPeripheral], mouseItems: [ConnectedPeripheral]) {
        self.keyboardItems = keyboardItems
        self.mouseItems = mouseItems
    }

    public var keyboards: [String] { keyboardItems.map(\.displayName) }
    public var mice: [String] { mouseItems.map(\.displayName) }

    public var hasKeyboard: Bool { !keyboardItems.isEmpty }
    public var hasMouse: Bool { !mouseItems.isEmpty }

    public var primaryKeyboardBattery: BatteryReading? {
        keyboardItems.compactMap(\.battery).first
    }

    public var primaryMouseBattery: BatteryReading? {
        mouseItems.compactMap(\.battery).first
    }

    public var hasMissingBattery: Bool {
        keyboardItems.contains(where: { $0.battery == nil })
            || mouseItems.contains(where: { $0.battery == nil })
    }

    public var allGroupKeys: Set<String> {
        var keys = Set<String>()
        for item in keyboardItems { keys.insert(item.groupKey) }
        for item in mouseItems { keys.insert(item.groupKey) }
        return keys
    }

    public var indicatorState: PeripheralIndicatorState {
        switch (hasKeyboard, hasMouse) {
        case (true, true):
            return .bothConnected
        case (true, false), (false, true):
            return .partial
        case (false, false):
            return .disconnected
        }
    }

    public func applyingTelemetry(
        batteriesByGroup: [String: BatteryReading],
        namesByGroup: [String: String]
    ) -> PeripheralSnapshot {
        func enrich(_ item: ConnectedPeripheral) -> ConnectedPeripheral {
            var copy = item
            if let resolvedName = namesByGroup[item.groupKey], !resolvedName.isEmpty {
                copy.displayName = PeripheralClassifier.formatDisplayName(
                    product: resolvedName,
                    manufacturer: item.manufacturer,
                    fallbackRole: item.role
                )
            }
            if let bat = batteriesByGroup[item.groupKey] {
                copy.battery = bat
            }
            return copy
        }
        return PeripheralSnapshot(
            keyboardItems: keyboardItems.map(enrich),
            mouseItems: mouseItems.map(enrich)
        )
    }
}

public enum PeripheralClassifier {
    private static let genericDesktopUsagePage = 0x01
    private static let pointerUsage = 0x01
    private static let mouseUsage = 0x02
    private static let keyboardUsage = 0x06
    private static let keypadUsage = 0x07

    private static let yubicoVendorID = 0x1050

    private struct DeviceGroup {
        var hasMouseUsage = false
        var hasKeyboardUsage = false
        var product = ""
        var manufacturer = ""
        var vendorID = 0
        var productID = 0
        var locationID = 0
        var batteryPercent: Int?
    }

    public static func summarize<S: Sequence>(_ interfaces: S) -> PeripheralSnapshot
    where S.Element == HIDInterfaceRecord {
        var groups: [String: DeviceGroup] = [:]
        var orderedKeys: [String] = []

        for iface in interfaces {
            guard isExternalTransport(iface.transport, isBuiltIn: iface.isBuiltIn) else {
                continue
            }
            guard !isSecurityToken(vendorID: iface.vendorID, product: iface.product) else {
                continue
            }

            let key = physicalGroupKey(for: iface)

            // Capture standard IORegistry BatteryPercent even if reported on a sibling/vendor HID interface
            if let bp = iface.batteryPercent, (1...100).contains(bp), groups[key] != nil {
                groups[key]?.batteryPercent = bp
            }

            guard iface.primaryUsagePage == genericDesktopUsagePage else {
                continue
            }

            let isMouse = (iface.primaryUsage == mouseUsage || iface.primaryUsage == pointerUsage)
            let isKeyboard = (iface.primaryUsage == keyboardUsage || iface.primaryUsage == keypadUsage)
            guard isMouse || isKeyboard else {
                continue
            }

            if groups[key] == nil {
                orderedKeys.append(key)
                groups[key] = DeviceGroup(
                    product: iface.product,
                    manufacturer: iface.manufacturer,
                    vendorID: iface.vendorID,
                    productID: iface.productID,
                    locationID: iface.locationID,
                    batteryPercent: iface.batteryPercent
                )
            }
            if isMouse {
                groups[key]?.hasMouseUsage = true
            }
            if isKeyboard {
                groups[key]?.hasKeyboardUsage = true
            }
            if groups[key]?.product.isEmpty == true, !iface.product.isEmpty {
                groups[key]?.product = iface.product
            }
            if groups[key]?.manufacturer.isEmpty == true, !iface.manufacturer.isEmpty {
                groups[key]?.manufacturer = iface.manufacturer
            }
            if groups[key]?.batteryPercent == nil, let bp = iface.batteryPercent, (1...100).contains(bp) {
                groups[key]?.batteryPercent = bp
            }
        }

        // Second pass for sibling vendor interfaces that held BatteryPercent before the GenericDesktop interface appeared
        for iface in interfaces {
            guard let bp = iface.batteryPercent, (1...100).contains(bp) else { continue }
            let key = physicalGroupKey(for: iface)
            if groups[key] != nil && groups[key]?.batteryPercent == nil {
                groups[key]?.batteryPercent = bp
            }
        }

        var keyboardItems: [ConnectedPeripheral] = []
        var mouseItems: [ConnectedPeripheral] = []

        for key in orderedKeys {
            guard let group = groups[key] else { continue }
            guard let role = resolveRole(
                hasMouseUsage: group.hasMouseUsage,
                hasKeyboardUsage: group.hasKeyboardUsage,
                product: group.product
            ) else {
                continue
            }
            let label = formatDisplayName(
                product: group.product,
                manufacturer: group.manufacturer,
                fallbackRole: role
            )
            let battery = group.batteryPercent.map { BatteryReading(percent: $0, isCharging: false) }
            let item = ConnectedPeripheral(
                groupKey: key,
                role: role,
                displayName: label,
                manufacturer: group.manufacturer,
                vendorID: group.vendorID,
                productID: group.productID,
                locationID: group.locationID,
                battery: battery
            )
            switch role {
            case .keyboard:
                keyboardItems.append(item)
            case .mouse:
                mouseItems.append(item)
            }
        }

        return PeripheralSnapshot(keyboardItems: keyboardItems, mouseItems: mouseItems)
    }

    public static func isExternalTransport(_ transport: String, isBuiltIn: Bool) -> Bool {
        guard !isBuiltIn else { return false }
        let normalized = transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        if normalized.hasPrefix("usb") || normalized.hasPrefix("bluetooth") {
            return true
        }
        return normalized == "ble" || normalized == "thunderbolt"
    }

    public static func physicalGroupKey(for iface: HIDInterfaceRecord) -> String {
        let transport = iface.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let serial = iface.serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        if transport.hasPrefix("usb") || transport == "thunderbolt" {
            if iface.locationID != 0 {
                return "\(transport):\(iface.vendorID):\(iface.productID):loc:\(iface.locationID)"
            }
        }
        if !serial.isEmpty {
            return "\(transport):\(iface.vendorID):\(iface.productID):sn:\(serial)"
        }
        if iface.locationID != 0 {
            return "\(transport):\(iface.vendorID):\(iface.productID):loc:\(iface.locationID)"
        }
        return "entry:\(iface.registryEntryID)"
    }

    private static func isSecurityToken(vendorID: Int, product: String) -> Bool {
        if vendorID == yubicoVendorID {
            return true
        }
        let lower = product.lowercased()
        return lower.contains("yubikey") || lower.contains("fido") || lower.contains("security key")
    }

    private static func resolveRole(
        hasMouseUsage: Bool,
        hasKeyboardUsage: Bool,
        product: String
    ) -> PeripheralRole? {
        let lowerProduct = product.lowercased()
        if hasKeyboardUsage && lowerProduct.contains("keyboard") && !lowerProduct.contains("mouse") {
            return .keyboard
        }
        if hasMouseUsage {
            return .mouse
        }
        if hasKeyboardUsage {
            return .keyboard
        }
        return nil
    }

    public static func formatDisplayName(
        product: String,
        manufacturer: String,
        fallbackRole: PeripheralRole?
    ) -> String {
        let cleanProduct = product.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMfg = manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
        let meaningfulMfg: String? = {
            guard !cleanMfg.isEmpty else { return nil }
            let lower = cleanMfg.lowercased()
            if lower == "generic" || lower == "unknown" {
                return nil
            }
            return cleanMfg
        }()

        if cleanProduct.isEmpty {
            if let meaningfulMfg {
                return meaningfulMfg
            }
            switch fallbackRole {
            case .keyboard: return "外接键盘"
            case .mouse: return "外接鼠标"
            case nil: return "外接设备"
            }
        }

        let lowerProd = cleanProduct.lowercased()
        let isGenericReceiverName = (lowerProd == "usb receiver"
            || lowerProd == "2.4g wireless receiver"
            || lowerProd == "wireless receiver"
            || lowerProd == "2.4g receiver")

        if isGenericReceiverName {
            if let meaningfulMfg {
                return lowerProd.contains("2.4g") ? "\(meaningfulMfg) 2.4G" : "\(meaningfulMfg) Receiver"
            }
            return cleanProduct
        }

        return cleanProduct
    }
}
