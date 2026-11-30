import Foundation
import Testing
@testable import LiteMouseCore

@Suite("LiteMouseCore Tests")
struct LiteMouseCoreTests {
    @Test("Default config matches expected baseline")
    func defaultConfig() {
        let cfg = LiteMouseConfig.default
        #expect(cfg.enabled == true)
        #expect(cfg.scroll.mode == .linear)
        #expect(cfg.scroll.verticalLines == 4)
        #expect(cfg.scroll.reverseVertical == false)
        #expect(cfg.backForward.mode == .auto)
        #expect(cfg.backForward.backButtonNumber == 3)
        #expect(cfg.backForward.forwardButtonNumber == 4)
    }

    @Test("Partial JSON decodes with sensible defaults")
    func partialJSONDecode() throws {
        let json = """
        {
          "scroll": {
            "mode": "smooth",
            "verticalLines": 5
          }
        }
        """
        let decoded = try JSONDecoder().decode(LiteMouseConfig.self, from: Data(json.utf8))
        #expect(decoded.enabled == true)
        #expect(decoded.scroll.mode == .smooth)
        #expect(decoded.scroll.verticalLines == 5)
        #expect(decoded.scroll.reverseVertical == false)
        #expect(decoded.backForward.mode == .auto)
    }

    @Test("Linear scroll strips macOS acceleration and respects reverse flag")
    func linearScrollCalculation() {
        var cfg = ScrollConfig.default
        cfg.verticalLines = 4
        cfg.reverseVertical = false

        let up = ScrollCalculator.computeLinearStep(rawVertical: 1, rawHorizontal: 0, config: cfg)
        #expect(up == LinearScrollOutput(verticalLines: 4, horizontalLines: 0))

        // Fast spin accelerated by macOS HID (rawVertical = -7) still yields exact -4 lines
        let fastDown = ScrollCalculator.computeLinearStep(rawVertical: -7, rawHorizontal: 0, config: cfg)
        #expect(fastDown == LinearScrollOutput(verticalLines: -4, horizontalLines: 0))

        cfg.reverseVertical = true
        let rev = ScrollCalculator.computeLinearStep(rawVertical: 3, rawHorizontal: 0, config: cfg)
        #expect(rev == LinearScrollOutput(verticalLines: -4, horizontalLines: 0))

        cfg.mode = .disabled
        #expect(ScrollCalculator.computeLinearStep(rawVertical: 1, rawHorizontal: 0, config: cfg) == nil)
    }

    @Test("Smooth scroll integrator conserves total distance at 240Hz")
    func smoothScrollConservation() {
        var integrator = SmoothScrollIntegrator()
        integrator.addImpulse(dx: 0, dy: -72.0)

        var totalY: Int32 = 0
        var frames = 0
        var hitFinal = false
        let dt = 1.0 / 240.0

        while integrator.isActive && frames < 300 {
            if let f = integrator.step(dtSeconds: dt, durationMs: 130.0) {
                totalY += f.dy
                if f.isFinal { hitFinal = true }
            }
            frames += 1
        }

        #expect(hitFinal)
        #expect(totalY == -72)
        #expect(!integrator.isActive)
    }

    @Test("Smooth scroll cancels opposite tail on direction reversal")
    func smoothScrollReversal() {
        var integrator = SmoothScrollIntegrator()
        integrator.addImpulse(dx: 0, dy: 100.0)
        _ = integrator.step(dtSeconds: 1.0 / 240.0, durationMs: 130.0)
        #expect(integrator.remainingY > 0)

        integrator.addImpulse(dx: 0, dy: -50.0)
        #expect(integrator.remainingY == -50.0)
    }

    @Test("Back/Forward routing handles swipe, cmdBracket, and passthrough")
    func backForwardRouting() {
        let cfg = BackForwardConfig.default

        #expect(BackForwardRouter.resolveAction(buttonNumber: 3, frontmostBundleId: "com.apple.finder", config: cfg) == .navigationSwipe(.back))
        #expect(BackForwardRouter.resolveAction(buttonNumber: 4, frontmostBundleId: "org.mozilla.firefox", config: cfg) == .navigationSwipe(.forward))
        #expect(BackForwardRouter.resolveAction(buttonNumber: 3, frontmostBundleId: "md.obsidian", config: cfg) == .cmdBracket(.back))
        #expect(BackForwardRouter.resolveAction(buttonNumber: 4, frontmostBundleId: "com.microsoft.VSCode", config: cfg) == .passthrough)
        #expect(BackForwardRouter.resolveAction(buttonNumber: 2, frontmostBundleId: "com.apple.finder", config: cfg) == .passthrough)
    }

    @Test("Peripheral classifier distinguishes dual 2.4G receivers and composite macro interfaces")
    func peripheralClassifierDualReceivers() {
        let comPxKb = HIDInterfaceRecord(
            registryEntryID: 101,
            transport: "USB",
            vendorID: 0x3554,
            productID: 0xFA09,
            locationID: 0x120000,
            primaryUsagePage: 1,
            primaryUsage: 6,
            product: "2.4G Wireless Receiver",
            manufacturer: "Compx"
        )
        let comPxVendor = HIDInterfaceRecord(
            registryEntryID: 102,
            transport: "USB",
            vendorID: 0x3554,
            productID: 0xFA09,
            locationID: 0x120000,
            primaryUsagePage: 65282,
            primaryUsage: 2,
            product: "2.4G Wireless Receiver",
            manufacturer: "Compx"
        )
        let logiMacroKb = HIDInterfaceRecord(
            registryEntryID: 201,
            transport: "USB",
            vendorID: 0x046D,
            productID: 0xC539,
            locationID: 0x144000,
            primaryUsagePage: 1,
            primaryUsage: 6,
            product: "USB Receiver",
            manufacturer: "Logitech"
        )
        let logiMouse = HIDInterfaceRecord(
            registryEntryID: 202,
            transport: "USB",
            vendorID: 0x046D,
            productID: 0xC539,
            locationID: 0x144000,
            primaryUsagePage: 1,
            primaryUsage: 2,
            product: "USB Receiver",
            manufacturer: "Logitech"
        )
        let usbAudio = HIDInterfaceRecord(
            registryEntryID: 301,
            transport: "USB",
            vendorID: 0x0BDA,
            productID: 0x4EF0,
            locationID: 0x3100000,
            primaryUsagePage: 12,
            primaryUsage: 1,
            product: "USB Audio",
            manufacturer: "Generic"
        )

        // Both connected -> green (.bothConnected)
        let both = PeripheralClassifier.summarize([comPxKb, comPxVendor, logiMacroKb, logiMouse, usbAudio])
        #expect(both.indicatorState == .bothConnected)
        #expect(both.keyboards == ["Compx 2.4G"])
        #expect(both.mice == ["Logitech Receiver"])

        // Mouse receiver alone must NOT false-positive as keyboard due to its macro keyboard interface
        let mouseOnly = PeripheralClassifier.summarize([logiMacroKb, logiMouse])
        #expect(mouseOnly.indicatorState == .partial)
        #expect(mouseOnly.hasMouse == true)
        #expect(mouseOnly.hasKeyboard == false)

        // Keyboard receiver alone must NOT false-positive as mouse due to vendor usage page
        let kbOnly = PeripheralClassifier.summarize([comPxKb, comPxVendor])
        #expect(kbOnly.indicatorState == .partial)
        #expect(kbOnly.hasKeyboard == true)
        #expect(kbOnly.hasMouse == false)
    }

    @Test("Peripheral classifier ignores built-in, virtual, and security key devices while supporting Bluetooth/QMK")
    func peripheralClassifierFilteringAndBluetooth() {
        let builtInKb = HIDInterfaceRecord(
            registryEntryID: 1,
            transport: "SPI",
            isBuiltIn: true,
            primaryUsagePage: 1,
            primaryUsage: 6,
            product: "Apple Internal Keyboard"
        )
        let virtualMouse = HIDInterfaceRecord(
            registryEntryID: 2,
            transport: "Virtual",
            primaryUsagePage: 1,
            primaryUsage: 2,
            product: "VirtualHIDPointing"
        )
        let yubikey = HIDInterfaceRecord(
            registryEntryID: 3,
            transport: "USB",
            vendorID: 0x1050,
            productID: 0x0407,
            locationID: 0x220000,
            primaryUsagePage: 1,
            primaryUsage: 6,
            product: "YubiKey OTP+FIDO+CCID",
            manufacturer: "Yubico"
        )

        let empty = PeripheralClassifier.summarize([builtInKb, virtualMouse, yubikey])
        #expect(empty.indicatorState == .disconnected)
        #expect(!empty.hasKeyboard)
        #expect(!empty.hasMouse)

        // QMK keyboard with Mouse Keys + BLE mouse
        let qmkKb = HIDInterfaceRecord(
            registryEntryID: 10,
            transport: "Bluetooth",
            vendorID: 0x3434,
            productID: 0x0101,
            primaryUsagePage: 1,
            primaryUsage: 6,
            product: "Keychron Q1 Pro Keyboard",
            serialNumber: "AA:BB:CC:DD:EE:01"
        )
        let qmkMouseKeys = HIDInterfaceRecord(
            registryEntryID: 11,
            transport: "Bluetooth",
            vendorID: 0x3434,
            productID: 0x0101,
            primaryUsagePage: 1,
            primaryUsage: 2,
            product: "Keychron Q1 Pro Keyboard",
            serialNumber: "AA:BB:CC:DD:EE:01"
        )
        let bleMouse = HIDInterfaceRecord(
            registryEntryID: 20,
            transport: "BluetoothLowEnergy",
            vendorID: 0x046D,
            productID: 0xB034,
            primaryUsagePage: 1,
            primaryUsage: 2,
            product: "MX Anywhere 3S",
            manufacturer: "Logitech",
            serialNumber: "AA:BB:CC:DD:EE:02"
        )

        let btBoth = PeripheralClassifier.summarize([builtInKb, yubikey, qmkKb, qmkMouseKeys, bleMouse])
        #expect(btBoth.indicatorState == .bothConnected)
        #expect(btBoth.keyboards == ["Keychron Q1 Pro Keyboard"])
        #expect(btBoth.mice == ["MX Anywhere 3S"])
    }

    @Test("Battery protocol parser decodes Logitech HID++ voltage/unified and Compx 2.4G frames accurately")
    func batteryProtocolDecoding() {
        // Real G502 LIGHTSPEED sample: 0x0E9D = 3741 mV, discharging (0x00) -> 27%
        let g502 = BatteryProtocolParser.parseLogitech1001(params: [0x0E, 0x9D, 0x00])
        #expect(g502 == BatteryReading(percent: 27, isCharging: false))

        // Logitech 0x1001 charging full (0x81) -> 100%, charging
        let logiFull = BatteryProtocolParser.parseLogitech1001(params: [0x10, 0x5A, 0x81])
        #expect(logiFull == BatteryReading(percent: 100, isCharging: true))

        // Logitech 0x1004 Unified Battery: 84%, recharging (1)
        let logiUnified = BatteryProtocolParser.parseLogitech1004(params: [84, 4, 1, 0])
        #expect(logiUnified == BatteryReading(percent: 84, isCharging: true))

        // Real Compx 3554:fa09 sample: 13 4a 01 00 02 63 10 00...00 d3 -> 99%, charging
        var compxValid = [UInt8](repeating: 0, count: 20)
        compxValid[0] = 0x13
        compxValid[1] = 0x4A
        compxValid[2] = 0x01
        compxValid[4] = 0x02
        compxValid[5] = 0x63
        compxValid[6] = 0x10
        compxValid[19] = 0xD3
        #expect(BatteryProtocolParser.parseCompxBatteryResponse(compxValid) == BatteryReading(percent: 99, isCharging: true))

        // Echo of our own request packet must be rejected
        let echo = BatteryProtocolParser.makeCompxBatteryRequest()
        #expect(BatteryProtocolParser.parseCompxBatteryResponse(echo) == nil)

        // Corrupted checksum must be rejected
        var badChecksum = compxValid
        badChecksum[19] = 0x00
        #expect(BatteryProtocolParser.parseCompxBatteryResponse(badChecksum) == nil)
    }
}
