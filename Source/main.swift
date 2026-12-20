import AppKit
import SwiftUI

let engine = Engine(Bundle.main.bundleURL.deletingLastPathComponent())

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let panel = Panel()
    var win: NSWindow!
    var statusItem: NSStatusItem?
    var pending: DispatchWorkItem?

    func buildMenu() {
        let menu = NSMenu()
        func group(_ name: String) -> NSMenu {
            let item = NSMenuItem()
            let m = NSMenu(title: name)
            menu.addItem(item)
            item.submenu = m
            return m
        }
        @discardableResult
        func command(_ parent: NSMenu, _ title: String, _ key: String, _ selector: Selector, modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = parent.addItem(withTitle: title, action: selector, keyEquivalent: key)
            i.target = self
            if !key.isEmpty { i.keyEquivalentModifierMask = modifiers }
            return i
        }

        let main = group("Ext4 读写台")
        command(main, "关于 Ext4 读写台", "", #selector(about))
        command(main, "偏好与扩展设置…", ",", #selector(prefs))
        main.addItem(.separator())
        main.addItem(withTitle: "隐藏 Ext4 读写台", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        main.addItem(withTitle: "退出 Ext4 读写台", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let disk = group("磁盘")
        command(disk, "刷新状态", "r", #selector(update))
        command(disk, "打开 ext4 磁盘镜像…", "i", #selector(openImage))
        command(disk, "运行镜像自检", "t", #selector(check))
        command(disk, "只读一致性检查 (ext4 check)", "k", #selector(runFsck))
        disk.addItem(.separator())
        command(disk, "选择只读模式", "1", #selector(readMode))
        command(disk, "选择读写模式", "2", #selector(writeMode))
        disk.addItem(.separator())
        command(disk, "在访达中打开", "o", #selector(reveal))
        command(disk, "在终端中打开", "t", #selector(openTerminal), modifiers: [.command, .shift])
        command(disk, "安全卸载", "e", #selector(eject))

        let edit = group("编辑")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let w = group("窗口")
        command(w, "显示主窗口", "", #selector(showMainWindow))
        w.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        w.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        NSApp.mainMenu = menu
    }

    // MARK: - Menu Bar Status Item

    func updateStatusItemVisibility(_ visible: Bool) {
        if visible {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                statusItem = item
            }
            rebuildStatusMenu()
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    func rebuildStatusMenu() {
        guard let item = statusItem else { return }
        if let btn = item.button {
            let symbol = panel.anyMounted ? "externaldrive.fill.badge.checkmark" : "externaldrive"
            let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Ext4 读写台")
            img?.isTemplate = true
            btn.image = img
            btn.toolTip = panel.anyMounted ? "Ext4 读写台（有已挂载的 ext4 卷）" : "Ext4 读写台"
        }

        let menu = NSMenu()
        let titleItem = NSMenuItem(title: "Ext4 读写台 3.2.1", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(.separator())

        if panel.targets.isEmpty {
            let empty = NSMenuItem(title: "未检测到 Linux / ext4 分区", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for target in panel.targets {
                let label: String
                if let v = target.volume {
                    label = "● \(target.displayName)（\(target.disk) · \(v.writable ? "读写" : "只读")）"
                } else if target.isKnownNonExt {
                    label = "○ \(target.disk)（\(target.meta?.fsType ?? "不支持") · \(target.sizeText)）"
                } else {
                    label = "○ \(target.displayName)（\(target.disk) · \(target.sizeText)）"
                }
                let subItem = NSMenuItem(title: label, action: nil, keyEquivalent: "")
                if !target.isKnownNonExt {
                    let sub = NSMenu()
                    if target.volume != nil {
                        let openFinder = sub.addItem(withTitle: "在访达中打开", action: #selector(menuReveal(_:)), keyEquivalent: "")
                        openFinder.target = self
                        openFinder.representedObject = target.id

                        let openTerm = sub.addItem(withTitle: "在终端中打开", action: #selector(menuTerminal(_:)), keyEquivalent: "")
                        openTerm.target = self
                        openTerm.representedObject = target.id

                        sub.addItem(.separator())
                        let ejectItem = sub.addItem(withTitle: "安全卸载", action: #selector(menuEject(_:)), keyEquivalent: "")
                        ejectItem.target = self
                        ejectItem.representedObject = target.id
                    } else {
                        let mountRO = sub.addItem(withTitle: "以只读方式挂载", action: #selector(menuMountRO(_:)), keyEquivalent: "")
                        mountRO.target = self
                        mountRO.representedObject = target.id
                        mountRO.isEnabled = panel.driverReady && !panel.busy

                        let selectShow = sub.addItem(withTitle: "在主窗口中操作…", action: #selector(menuSelectAndShow(_:)), keyEquivalent: "")
                        selectShow.target = self
                        selectShow.representedObject = target.id
                    }
                    subItem.submenu = sub
                } else {
                    subItem.isEnabled = false
                }
                menu.addItem(subItem)
            }
        }

        menu.addItem(.separator())
        let imgItem = menu.addItem(withTitle: "打开 ext4 磁盘镜像…", action: #selector(openImageFromMenuBar), keyEquivalent: "")
        imgItem.target = self
        imgItem.isEnabled = !panel.busy

        let refreshItem = menu.addItem(withTitle: "刷新分区状态", action: #selector(update), keyEquivalent: "")
        refreshItem.target = self
        refreshItem.isEnabled = !panel.busy

        let showItem = menu.addItem(withTitle: "显示主窗口", action: #selector(showMainWindow), keyEquivalent: "")
        showItem.target = self

        menu.addItem(.separator())
        let quitItem = menu.addItem(withTitle: "退出 Ext4 读写台", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApp

        item.menu = menu
    }

    @objc func menuReveal(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let t = panel.targets.first(where: { $0.id == id }) else { return }
        panel.reveal(t)
    }

    @objc func menuTerminal(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let t = panel.targets.first(where: { $0.id == id }) else { return }
        panel.openInTerminal(t)
    }

    @objc func menuEject(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let t = panel.targets.first(where: { $0.id == id }) else { return }
        showMainWindow()
        panel.eject(target: t, force: false)
    }

    @objc func menuMountRO(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let t = panel.targets.first(where: { $0.id == id }) else { return }
        showMainWindow()
        panel.mount(target: t, write: false)
    }

    @objc func menuSelectAndShow(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String,
           let t = panel.targets.first(where: { $0.id == id }) {
            panel.select(t)
        }
        showMainWindow()
    }

    @objc func openImageFromMenuBar() {
        showMainWindow()
        panel.openImagePicker()
    }

    // MARK: - Actions

    @objc func showMainWindow() {
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func prefs() { showMainWindow(); panel.preferences.toggle() }
    @objc func about() { showMainWindow(); NSApp.orderFrontStandardAboutPanel(nil) }
    @objc func update() { panel.refresh() }
    @objc func openImage() { showMainWindow(); panel.openImagePicker() }
    @objc func check() { showMainWindow(); panel.runCheck() }
    @objc func runFsck() { showMainWindow(); panel.runFsck() }
    @objc func readMode() { panel.choose(.read) }
    @objc func writeMode() { panel.choose(.write) }
    @objc func reveal() { panel.reveal() }
    @objc func openTerminal() { panel.openInTerminal() }
    @objc func eject() { panel.eject(force: false) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if panel.busy || panel.warning || panel.forceEjectWarning { return false }
        switch menuItem.action {
        case #selector(writeMode), #selector(readMode):
            return !panel.mounted && panel.selected?.isKnownNonExt != true
        case #selector(reveal), #selector(openTerminal), #selector(eject):
            return panel.mounted
        case #selector(runFsck):
            return !panel.mounted && panel.selected != nil && panel.selected?.isKnownNonExt != true && panel.selected?.isLVM != true
        default:
            return true
        }
    }

    @objc func scheduleRefresh() {
        guard panel.initialized && !panel.busy && !panel.warning && !panel.forceEjectWarning else { return }
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, !self.panel.busy else { return }
            self.panel.refresh(true)
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    func applicationDidBecomeActive(_ notification: Notification) { scheduleRefresh() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        panel.onStateChanged = { [weak self] in
            self?.rebuildStatusMenu()
            self?.resizeWindowToFit()
        }
        panel.onMenuBarToggle = { [weak self] visible in
            self?.updateStatusItemVisibility(visible)
        }

        let host = NSHostingView(rootView: WindowView(state: panel))
        host.safeAreaRegions = []
        win = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Ext4 读写台"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.contentView = host
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        updateStatusItemVisibility(panel.showMenuBar)

        for evt in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(scheduleRefresh), name: evt, object: nil)
        }
        panel.refresh()
    }

    private func resizeWindowToFit() {
        guard let host = win?.contentView else { return }
        let targetSize = host.fittingSize
        var frame = win.frame
        let dy = targetSize.height - frame.height
        if abs(dy) > 1 || abs(targetSize.width - frame.width) > 1 {
            frame.origin.y -= dy
            frame.size = targetSize
            win.setFrame(frame, display: true, animate: true)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if panel.busy && panel.job != .scan { return false }
        if panel.showMenuBar || panel.hasActiveLVM {
            sender.orderOut(nil)
            return false
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if panel.busy && panel.job != .scan { return .terminateCancel }
        if panel.hasActiveLVM {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "仍有已挂载的 LVM 卷"
            alert.informativeText = "LVM 卷依赖本应用提供的 ext4-lvm-fuse FSKit 通道。退出前建议先安全卸载，以确保日志提交并避免访达残留失效挂载点。"
            alert.addButton(withTitle: "安全卸载并退出")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                do {
                    try engine.lvmManager.unmountAll(engine: engine, force: false)
                    return .terminateNow
                } catch {
                    panel.invalid(error)
                    showMainWindow()
                    panel.showDetails = true
                    return .terminateCancel
                }
            }
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !panel.showMenuBar && !panel.hasActiveLVM
    }
}

// MARK: - Entry Point

signal(SIGPIPE, SIG_IGN)

let cliArgs = Array(CommandLine.arguments.dropFirst())
if let option = cliArgs.first {
    switch option {
    case "--lvm-open-pvs":
        exit(Engine.lvmOpenPVsCLI(args: Array(cliArgs.dropFirst())))
    case "--validate-header":
        exit(Engine.validateHeaderCLI(args: Array(cliArgs.dropFirst())))
    case "--lvm-probe":
        exit(Engine.lvmProbeCLI(args: Array(cliArgs.dropFirst())))
    case "--status":
        do { print(try engine.status()) }
        catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
    case "--selftest":
        do { print(try engine.test()) }
        catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
    default:
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    app.run()
}
