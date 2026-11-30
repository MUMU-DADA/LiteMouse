import AppKit
import LiteMouseCore

enum StatusIconRenderer {
    private static let darkGreen = NSColor(srgbRed: 0.18, green: 0.90, blue: 0.38, alpha: 1.0)
    private static let lightGreen = NSColor(srgbRed: 0.08, green: 0.62, blue: 0.22, alpha: 1.0)
    private static let darkLowRed = NSColor(srgbRed: 1.00, green: 0.36, blue: 0.28, alpha: 1.0)
    private static let lightLowRed = NSColor(srgbRed: 0.85, green: 0.16, blue: 0.12, alpha: 1.0)

    private struct SegmentSpec {
        var symbolName: String
        var symbolPointSize: CGFloat
        var battery: BatteryReading?
    }

    static func apply(
        to button: NSStatusBarButton,
        trusted: Bool,
        enabled: Bool,
        menuBarBattery: MenuBarBatteryStyle,
        tapActive: Bool,
        peripherals: PeripheralSnapshot
    ) {
        button.toolTip = makeToolTip(
            trusted: trusted,
            enabled: enabled,
            tapActive: tapActive,
            peripherals: peripherals
        )
        button.title = ""
        button.imagePosition = .imageOnly

        if !trusted {
            let img = NSImage(
                systemSymbolName: "exclamationmark.triangle",
                accessibilityDescription: "LiteMouse 需要辅助功能权限"
            )
            img?.isTemplate = true
            button.image = img
            button.appearsDisabled = false
            return
        }

        // Default software icon when manually paused or when NO wireless/external devices are connected
        if !enabled || (!peripherals.hasKeyboard && !peripherals.hasMouse) {
            let img = NSImage(
                systemSymbolName: "computermouse",
                accessibilityDescription: enabled ? "LiteMouse 未接入外接键鼠" : "LiteMouse 已暂停"
            )
            img?.isTemplate = true
            button.image = img
            button.appearsDisabled = true
            return
        }

        let showPercentages = (menuBarBattery != .hidden)
        var segments: [SegmentSpec] = []

        if peripherals.hasKeyboard && menuBarBattery != .mouseOnly {
            segments.append(SegmentSpec(
                symbolName: "keyboard.fill",
                symbolPointSize: 13.5,
                battery: showPercentages ? peripherals.primaryKeyboardBattery : nil
            ))
        }

        if peripherals.hasMouse {
            segments.append(SegmentSpec(
                symbolName: tapActive ? "computermouse.fill" : "computermouse",
                symbolPointSize: 13.5,
                battery: showPercentages ? peripherals.primaryMouseBattery : nil
            ))
        }

        // Fallback to default software icon if e.g. style == .mouseOnly and only keyboard is connected
        if segments.isEmpty {
            let img = NSImage(
                systemSymbolName: "computermouse",
                accessibilityDescription: "LiteMouse 未接入鼠标"
            )
            img?.isTemplate = true
            button.image = img
            button.appearsDisabled = true
            return
        }

        button.image = makeHorizontalSegmentsImage(
            segments: segments,
            accessibilityDescription: makeAccessibilitySummary(peripherals: peripherals)
        )
        button.appearsDisabled = false
    }

    private static func makeHorizontalSegmentsImage(
        segments: [SegmentSpec],
        accessibilityDescription: String
    ) -> NSImage {
        let canvasHeight: CGFloat = 22.0
        let segmentGap: CGFloat = 7.5
        let iconToTextGap: CGFloat = 2.5
        let dotRightAllowance: CGFloat = 2.5
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)

        // Pre-measure exact width so there is zero clipping or excess padding
        var totalWidth: CGFloat = 1.0
        for (idx, seg) in segments.enumerated() {
            if idx > 0 { totalWidth += segmentGap }
            let cfg = NSImage.SymbolConfiguration(pointSize: seg.symbolPointSize, weight: .medium)
            if let raw = NSImage(systemSymbolName: seg.symbolName, accessibilityDescription: nil),
               let sym = raw.withSymbolConfiguration(cfg) ?? Optional(raw) {
                totalWidth += sym.size.width + dotRightAllowance
            } else {
                totalWidth += 15.0
            }
            if let bat = seg.battery {
                let sample = NSAttributedString(
                    string: "\(bat.percent)%",
                    attributes: [.font: font, .kern: -0.2]
                )
                totalWidth += iconToTextGap + ceil(sample.size().width)
            }
        }
        totalWidth += 1.0

        let canvasSize = NSSize(width: ceil(totalWidth), height: canvasHeight)
        let image = NSImage(size: canvasSize, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let isDark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let fg = isDark ? NSColor.white : NSColor.black
            let green = isDark ? darkGreen : lightGreen
            let lowRed = isDark ? darkLowRed : lightLowRed

            var x: CGFloat = 0.5
            for (idx, seg) in segments.enumerated() {
                if idx > 0 { x += segmentGap }
                let isLow = (seg.battery?.isCharging == false) && ((seg.battery?.percent ?? 100) <= 20)
                let dotColor = isLow ? lowRed : green

                let cfg = NSImage.SymbolConfiguration(pointSize: seg.symbolPointSize, weight: .medium)
                if let raw = NSImage(systemSymbolName: seg.symbolName, accessibilityDescription: nil),
                   let sym = raw.withSymbolConfiguration(cfg) ?? Optional(raw) {
                    let sz = sym.size
                    let iconW = sz.width + dotRightAllowance
                    let layerRect = CGRect(x: x - 1.0, y: 0, width: iconW + 3.0, height: canvasHeight)
                    let symRect = CGRect(
                        x: x,
                        y: (canvasHeight - sz.height) * 0.5,
                        width: sz.width,
                        height: sz.height
                    )

                    ctx.saveGState()
                    ctx.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
                    sym.draw(in: symRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                    fg.setFill()
                    layerRect.fill(using: .sourceIn)

                    let dotR: CGFloat = 2.25
                    let haloR: CGFloat = 3.25
                    let dx = symRect.maxX - 0.5
                    let dy = symRect.minY + 2.4

                    ctx.saveGState()
                    ctx.setBlendMode(.clear)
                    ctx.fillEllipse(in: CGRect(x: dx - haloR, y: dy - haloR, width: haloR * 2.0, height: haloR * 2.0))
                    ctx.restoreGState()

                    ctx.saveGState()
                    ctx.setFillColor(dotColor.cgColor)
                    ctx.fillEllipse(in: CGRect(x: dx - dotR, y: dy - dotR, width: dotR * 2.0, height: dotR * 2.0))
                    ctx.restoreGState()

                    ctx.endTransparencyLayer()
                    ctx.restoreGState()
                    x += iconW
                }

                if let bat = seg.battery {
                    x += iconToTextGap
                    let textColor = bat.isCharging ? green : (isLow ? lowRed : fg)
                    let attrStr = NSAttributedString(
                        string: "\(bat.percent)%",
                        attributes: [
                            .font: font,
                            .foregroundColor: textColor,
                            .kern: -0.2,
                        ]
                    )
                    let tsz = attrStr.size()
                    let ty = (canvasHeight - tsz.height) * 0.5 + 0.3
                    attrStr.draw(at: NSPoint(x: x, y: ty))
                    x += ceil(tsz.width)
                }
            }

            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func makeAccessibilitySummary(peripherals: PeripheralSnapshot) -> String {
        let kb = peripherals.primaryKeyboardBattery.map { "\($0.percent)%" } ?? (peripherals.hasKeyboard ? "已接入" : "未接入")
        let ms = peripherals.primaryMouseBattery.map { "\($0.percent)%" } ?? (peripherals.hasMouse ? "已接入" : "未接入")
        return "LiteMouse 键盘 \(kb) 鼠标 \(ms)"
    }

    private static func makeToolTip(
        trusted: Bool,
        enabled: Bool,
        tapActive: Bool,
        peripherals: PeripheralSnapshot
    ) -> String {
        if !trusted {
            return "LiteMouse — 需要辅助功能权限"
        }
        let kbText = peripherals.hasKeyboard
            ? peripherals.keyboardItems.map(\.menuSummary).joined(separator: "、")
            : "未接入"
        let mouseText = peripherals.hasMouse
            ? peripherals.mouseItems.map(\.menuSummary).joined(separator: "、")
            : "未接入"
        if !enabled {
            return "LiteMouse（已暂停）\n键盘：\(kbText)\n鼠标：\(mouseText)"
        }
        let headline: String
        switch peripherals.indicatorState {
        case .bothConnected:
            headline = tapActive ? "LiteMouse — 键鼠已接入" : "LiteMouse — 键鼠已接入"
        case .partial:
            headline = peripherals.hasMouse
                ? "LiteMouse — 仅鼠标接入"
                : "LiteMouse — 仅键盘接入（鼠标钩子已挂起）"
        case .disconnected:
            headline = "LiteMouse — 待机中（未检测到外接键鼠）"
        }
        return "\(headline)\n键盘：\(kbText)\n鼠标：\(mouseText)"
    }
}
