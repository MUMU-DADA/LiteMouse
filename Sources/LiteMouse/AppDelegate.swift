import AppKit
import Foundation
import IOKit.hid
import LiteMouseCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var config: LiteMouseConfig = ConfigStore.loadOrCreate()
    private var tapController: EventTapController!
    private let peripheralMonitor = PeripheralMonitor()
    private var dirWatcher: DispatchSourceFileSystemObject?
    private var fileWatcher: DispatchSourceFileSystemObject?
    private var reloadWorkItem: DispatchWorkItem?
    private var activateObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var permissionTimer: Timer?
    private weak var openKeyboardMenuItem: NSMenuItem?
    private weak var openMouseMenuItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        tapController = EventTapController(config: config)
        tapController.onStatusChanged = { [weak self] _ in
            self?.updateStatusIcon()
        }
        tapController.onMouseWakeActivity = { [weak self] in
            self?.peripheralMonitor.refreshBatteries(minAgeSeconds: 2)
        }
        peripheralMonitor.onSnapshotChanged = { [weak self] _ in
            self?.applyConfig()
            self?.refreshOpenMenuPeripheralItems()
        }
        peripheralMonitor.start()

        setupStatusItem()
        observeWorkspaceApps()
        startConfigWatchers()
        applyConfig()
        startPermissionRetryIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        permissionTimer = nil
        reloadWorkItem?.cancel()
        stopConfigWatchers()
        peripheralMonitor.stop()
        let nc = NSWorkspace.shared.notificationCenter
        if let activateObserver { nc.removeObserver(activateObserver) }
        if let terminateObserver { nc.removeObserver(terminateObserver) }
        tapController.stop()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        StatusIconRenderer.apply(
            to: button,
            trusted: AXIsProcessTrusted(),
            enabled: config.enabled,
            menuBarBattery: config.menuBarBattery,
            tapActive: tapController.isTapActive,
            peripherals: peripheralMonitor.snapshot
        )
    }

    private func refreshOpenMenuPeripheralItems() {
        let peripherals = peripheralMonitor.snapshot
        if let kbItem = openKeyboardMenuItem {
            kbItem.title = Self.makeKeyboardMenuTitle(peripherals)
        }
        if let mouseItem = openMouseMenuItem {
            mouseItem.title = Self.makeMouseMenuTitle(peripherals)
        }
    }

    private static func makeKeyboardMenuTitle(_ peripherals: PeripheralSnapshot) -> String {
        let kbLabel = peripherals.hasKeyboard
            ? peripherals.keyboardItems.map(\.menuSummary).joined(separator: "、")
            : "未接入"
        return "⌨️ 键盘：\(kbLabel)"
    }

    private static func makeMouseMenuTitle(_ peripherals: PeripheralSnapshot) -> String {
        let mouseLabel = peripherals.hasMouse
            ? peripherals.mouseItems.map(\.menuSummary).joined(separator: "、")
            : "未接入"
        return "🖱️ 鼠标：\(mouseLabel)"
    }

    private func observeWorkspaceApps() {
        let nc = NSWorkspace.shared.notificationCenter
        activateObserver = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.tapController.updateFrontmostApp(app)
        }
        terminateObserver = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.tapController.removeTerminatedPid(app.processIdentifier)
            }
        }
    }

    private func applyConfig() {
        let snap = peripheralMonitor.snapshot
        let needsWakeProbe = snap.hasMouse && (snap.primaryMouseBattery == nil)
        tapController.updateState(
            config: config,
            mouseConnected: snap.hasMouse,
            needsBatteryWakeProbe: needsWakeProbe
        )
        updateStatusIcon()
    }

    private func saveAndApply() {
        try? ConfigStore.save(config)
        applyConfig()
    }

    private var lastKnownTrusted: Bool = AXIsProcessTrusted()
    private var lastKnownListenAccess: Bool = (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)

    private static var hasHIDListenAccess: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    private func needsKeyboardListenPermission(_ snap: PeripheralSnapshot) -> Bool {
        guard !Self.hasHIDListenAccess else { return false }
        return snap.keyboardItems.contains { $0.vendorID == 0x3554 && $0.battery == nil }
    }

    private func startPermissionRetryIfNeeded() {
        let needAX = !AXIsProcessTrusted()
        let needListen = needsKeyboardListenPermission(peripheralMonitor.snapshot)
        guard needAX || needListen else { return }
        permissionTimer?.invalidate()
        lastKnownTrusted = AXIsProcessTrusted()
        lastKnownListenAccess = Self.hasHIDListenAccess

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            let nowTrusted = AXIsProcessTrusted()
            let nowListen = Self.hasHIDListenAccess
            if nowTrusted != self.lastKnownTrusted || nowListen != self.lastKnownListenAccess {
                self.lastKnownTrusted = nowTrusted
                self.lastKnownListenAccess = nowListen
                self.applyConfig()
                self.peripheralMonitor.refreshBatteries(minAgeSeconds: 0)
            }
            if nowTrusted && (!self.needsKeyboardListenPermission(self.peripheralMonitor.snapshot) || nowListen) {
                timer.invalidate()
                self.permissionTimer = nil
            }
        }
    }

    private func startConfigWatchers() {
        stopConfigWatchers()
        let dirURL = ConfigStore.defaultDirectoryURL
        let fileURL = ConfigStore.defaultFileURL
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let dirFD = open(dirURL.path, O_EVTONLY)
        if dirFD >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .rename, .delete, .extend],
                queue: .main
            )
            src.setEventHandler { [weak self] in
                self?.scheduleConfigReload(rearmFileWatcher: true)
            }
            src.setCancelHandler {
                close(dirFD)
            }
            dirWatcher = src
            src.resume()
        }

        armFileWatcher(for: fileURL)
    }

    private func armFileWatcher(for fileURL: URL) {
        fileWatcher?.cancel()
        fileWatcher = nil

        let fd = open(fileURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: .main
        )
        src.setEventHandler { [weak self] in
            let flags = src.data
            let replaced = flags.contains(.delete) || flags.contains(.rename)
            self?.scheduleConfigReload(rearmFileWatcher: replaced)
        }
        src.setCancelHandler {
            close(fd)
        }
        fileWatcher = src
        src.resume()
    }

    private func stopConfigWatchers() {
        dirWatcher?.cancel()
        dirWatcher = nil
        fileWatcher?.cancel()
        fileWatcher = nil
    }

    private func scheduleConfigReload(rearmFileWatcher: Bool) {
        reloadWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if rearmFileWatcher {
                self.armFileWatcher(for: ConfigStore.defaultFileURL)
            }
            let loaded = ConfigStore.loadOrCreate()
            if loaded != self.config {
                self.config = loaded
                self.applyConfig()
            }
        }
        reloadWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let trusted = AXIsProcessTrusted()
        let hz = Int(SmoothScrollAnimator.currentMainDisplayRefreshHz().rounded())
        let peripherals = peripheralMonitor.snapshot

        if !trusted {
            let warn = NSMenuItem(title: "⚠️ 需要「辅助功能」权限（点击前往授权）", action: #selector(requestAccessibility), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
        } else {
            let modeText: String
            switch config.scroll.mode {
            case .linear: modeText = "线性滚动 (\(config.scroll.verticalLines) 行)"
            case .smooth: modeText = "平滑滚动 (\(hz)Hz)"
            case .disabled: modeText = "滚轮未接管"
            }

            let statusTitle: String
            if !config.enabled {
                statusTitle = "⏸ 已暂停（已释放全部钩子）"
            } else {
                switch peripherals.indicatorState {
                case .bothConnected:
                    statusTitle = "🟢 无线键鼠已接入 · \(modeText)"
                case .partial:
                    if peripherals.hasMouse {
                        statusTitle = "🟡 仅鼠标已接入 · \(modeText)"
                    } else {
                        statusTitle = "🟡 仅键盘已接入（鼠标钩子已自动挂起）"
                    }
                case .disconnected:
                    statusTitle = "⚪ 未检测到外接键鼠（钩子已自动挂起）"
                }
            }
            let statusLine = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
            statusLine.isEnabled = false
            menu.addItem(statusLine)
        }

        let kbItem = NSMenuItem(title: Self.makeKeyboardMenuTitle(peripherals), action: nil, keyEquivalent: "")
        kbItem.isEnabled = false
        menu.addItem(kbItem)
        openKeyboardMenuItem = kbItem

        if needsKeyboardListenPermission(peripherals) {
            let grantListen = NSMenuItem(
                title: "   ↳ 授权「输入监控」以读取此无线键盘电量…",
                action: #selector(requestKeyboardBatteryAccess),
                keyEquivalent: ""
            )
            grantListen.target = self
            menu.addItem(grantListen)
        }

        let mouseItem = NSMenuItem(title: Self.makeMouseMenuTitle(peripherals), action: nil, keyEquivalent: "")
        mouseItem.isEnabled = false
        menu.addItem(mouseItem)
        openMouseMenuItem = mouseItem

        // Non-blocking live battery refresh when opening the menu (guaranteed mouse awake!)
        peripheralMonitor.refreshBatteries(minAgeSeconds: 20)

        menu.addItem(.separator())

        let enableItem = NSMenuItem(title: "启用 LiteMouse", action: #selector(toggleEnabled), keyEquivalent: "")
        enableItem.target = self
        enableItem.state = config.enabled ? .on : .off
        menu.addItem(enableItem)

        // Submenu: menu bar battery display style
        let batLabel: String
        switch config.menuBarBattery {
        case .both: batLabel = "接入设备图标 + 电量"
        case .mouseOnly: batLabel = "仅鼠标图标 + 电量"
        case .hidden: batLabel = "仅点亮图标（隐藏百分比）"
        }
        let batParent = NSMenuItem(title: "托盘显示样式：\(batLabel)", action: nil, keyEquivalent: "")
        let batMenu = NSMenu()
        let batChoices: [(String, MenuBarBatteryStyle, Int)] = [
            ("按接入设备显示图标 + 电量（⌨ 100%  🖱 26%）", .both, 0),
            ("仅显示鼠标图标 + 电量", .mouseOnly, 1),
            ("仅显示点亮图标（隐藏电量数字）", .hidden, 2),
        ]
        for (title, style, tag) in batChoices {
            let item = NSMenuItem(title: title, action: #selector(selectMenuBarBatteryStyle(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tag
            item.state = (config.menuBarBattery == style) ? .on : .off
            batMenu.addItem(item)
        }
        batMenu.addItem(.separator())
        let refreshBatItem = NSMenuItem(title: "立即刷新电量", action: #selector(manualRefreshBatteries), keyEquivalent: "")
        refreshBatItem.target = self
        batMenu.addItem(refreshBatItem)
        batParent.submenu = batMenu
        menu.addItem(batParent)

        menu.addItem(.separator())

        let scrollHeader = NSMenuItem(title: "滚轮模式", action: nil, keyEquivalent: "")
        scrollHeader.isEnabled = false
        menu.addItem(scrollHeader)

        let linearItem = NSMenuItem(title: "线性定步进（固定 \(config.scroll.verticalLines) 行，无加速）", action: #selector(selectLinearScroll), keyEquivalent: "")
        linearItem.target = self
        linearItem.state = config.scroll.mode == .linear ? .on : .off
        menu.addItem(linearItem)

        let smoothItem = NSMenuItem(title: "平滑滚动（\(hz)Hz 帧同步）", action: #selector(selectSmoothScroll), keyEquivalent: "")
        smoothItem.target = self
        smoothItem.state = config.scroll.mode == .smooth ? .on : .off
        menu.addItem(smoothItem)

        let offScrollItem = NSMenuItem(title: "关闭滚轮接管", action: #selector(selectDisabledScroll), keyEquivalent: "")
        offScrollItem.target = self
        offScrollItem.state = config.scroll.mode == .disabled ? .on : .off
        menu.addItem(offScrollItem)

        // Submenu: vertical scroll lines
        let linesParent = NSMenuItem(title: "每格滚动行数（当前 \(config.scroll.verticalLines) 行）", action: nil, keyEquivalent: "")
        let linesMenu = NSMenu()
        for count in [1, 2, 3, 4, 5, 6, 8] {
            let item = NSMenuItem(title: "\(count) 行", action: #selector(selectScrollLines(_:)), keyEquivalent: "")
            item.target = self
            item.tag = count
            item.state = (config.scroll.verticalLines == count) ? .on : .off
            linesMenu.addItem(item)
        }
        linesParent.submenu = linesMenu
        menu.addItem(linesParent)

        let revItem = NSMenuItem(title: "反转鼠标滚轮方向（不影响触控板）", action: #selector(toggleReverseScroll), keyEquivalent: "")
        revItem.target = self
        revItem.state = config.scroll.reverseVertical ? .on : .off
        menu.addItem(revItem)

        menu.addItem(.separator())

        // Submenu: side buttons mode
        let bfLabel: String
        switch config.backForward.mode {
        case .auto: bfLabel = "自动（原生手势优先）"
        case .swipe: bfLabel = "始终发送原生手势"
        case .cmdBracket: bfLabel = "始终发送 ⌘[ / ⌘]"
        case .disabled: bfLabel = "已关闭"
        }
        let bfParent = NSMenuItem(title: "侧键前进 / 后退：\(bfLabel)", action: nil, keyEquivalent: "")
        let bfMenu = NSMenu()
        let bfChoices: [(String, BackForwardMode, Int)] = [
            ("自动推荐（原生手势 + 常见应用 ⌘[/⌘]）", .auto, 0),
            ("始终发送原生导航手势", .swipe, 1),
            ("始终发送 ⌘[ / ⌘]", .cmdBracket, 2),
            ("关闭侧键接管", .disabled, 3),
        ]
        for (title, mode, tag) in bfChoices {
            let item = NSMenuItem(title: title, action: #selector(selectBackForwardMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tag
            item.state = (config.backForward.mode == mode) ? .on : .off
            bfMenu.addItem(item)
        }
        bfParent.submenu = bfMenu
        menu.addItem(bfParent)

        menu.addItem(.separator())

        let launchItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = LaunchAgentManager.isEnabled ? .on : .off
        menu.addItem(launchItem)

        let openCfg = NSMenuItem(title: "打开配置文件…", action: #selector(openConfigFile), keyEquivalent: "")
        openCfg.target = self
        menu.addItem(openCfg)

        let reloadCfg = NSMenuItem(title: "重载配置", action: #selector(manualReloadConfig), keyEquivalent: "r")
        reloadCfg.target = self
        menu.addItem(reloadCfg)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 LiteMouse", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        startPermissionRetryIfNeeded()
    }

    @objc private func requestKeyboardBatteryAccess() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
        startPermissionRetryIfNeeded()
    }

    @objc private func toggleEnabled() {
        config.enabled.toggle()
        saveAndApply()
    }

    @objc private func selectMenuBarBatteryStyle(_ sender: NSMenuItem) {
        switch sender.tag {
        case 0: config.menuBarBattery = .both
        case 1: config.menuBarBattery = .mouseOnly
        default: config.menuBarBattery = .hidden
        }
        saveAndApply()
    }

    @objc private func manualRefreshBatteries() {
        peripheralMonitor.refreshBatteries(minAgeSeconds: 0)
    }

    @objc private func selectLinearScroll() {
        config.scroll.mode = .linear
        saveAndApply()
    }

    @objc private func selectSmoothScroll() {
        config.scroll.mode = .smooth
        saveAndApply()
    }

    @objc private func selectDisabledScroll() {
        config.scroll.mode = .disabled
        saveAndApply()
    }

    @objc private func selectScrollLines(_ sender: NSMenuItem) {
        config.scroll.verticalLines = sender.tag
        saveAndApply()
    }

    @objc private func toggleReverseScroll() {
        config.scroll.reverseVertical.toggle()
        saveAndApply()
    }

    @objc private func selectBackForwardMode(_ sender: NSMenuItem) {
        switch sender.tag {
        case 0: config.backForward.mode = .auto
        case 1: config.backForward.mode = .swipe
        case 2: config.backForward.mode = .cmdBracket
        default: config.backForward.mode = .disabled
        }
        saveAndApply()
    }

    @objc private func toggleLaunchAtLogin() {
        try? LaunchAgentManager.setEnabled(!LaunchAgentManager.isEnabled)
    }

    @objc private func openConfigFile() {
        _ = ConfigStore.loadOrCreate()
        NSWorkspace.shared.open(ConfigStore.defaultFileURL)
    }

    @objc private func manualReloadConfig() {
        config = ConfigStore.loadOrCreate()
        applyConfig()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
