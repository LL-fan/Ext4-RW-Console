import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum Activity { case scan, test, mount, eject, fsck, attach }
enum Access: String, CaseIterable { case read = "只读", write = "读写" }

struct SystemSnapshot {
    var targets: [DiskTarget] = []
    var driverReady = false
    var driverProblem: String?
    var macFUSEState: MacFUSEState = .notInstalled

    static func fetch() -> SystemSnapshot {
        var snap = SystemSnapshot()
        do {
            snap.targets = try engine.discoverTargets()
        } catch {
            snap.driverProblem = error.localizedDescription
        }
        snap.macFUSEState = engine.macFUSEState()
        do {
            try engine.checkDriver()
            var reg = try engine.registered()
            if !reg {
                engine.registerBundledDriverIfNeeded()
                reg = (try? engine.registered()) ?? false
            }
            let enabled = engine.isEnabledInFSKitSettings()
            snap.driverReady = reg && enabled
            if !reg {
                snap.driverProblem = "请先在系统设置中启用 Ext4 File System 扩展。"
            } else if !enabled {
                snap.driverProblem = "Ext4 File System 尚未启用。请在“系统设置 → 通用 → 登录项与扩展 → 按类别 → 文件系统扩展”中打开。"
            }
        } catch {
            snap.driverReady = false
            snap.driverProblem = error.localizedDescription
        }
        return snap
    }
}

final class Panel: ObservableObject {
    @Published var targets: [DiskTarget] = []
    @Published var selectedID: String? = UserDefaults.standard.string(forKey: "selectedTargetID") {
        didSet {
            if let id = selectedID {
                UserDefaults.standard.set(id, forKey: "selectedTargetID")
            }
        }
    }
    @Published var driverReady = false
    @Published var driverProblem: String?
    @Published var macFUSEState: MacFUSEState = .notInstalled
    @Published var mode: Access = .read
    @Published var job: Activity?
    @Published var stage = ""
    @Published var fraction: Double = 0
    @Published var warning = false
    @Published var forceEjectWarning = false
    @Published var preferences = false
    @Published var showDetails = false
    @Published var showFsckReport = false
    @Published var fsckReportTitle = ""
    @Published var fsckReportBody = ""
    @Published var copiedValue: String?
    @Published var initialized = false
    @Published var lastCheck: Date?
    @Published var issue = ""
    @Published var detail = ""
    @Published var success = ""
    @Published var busyProcesses: [String] = []

    @Published var autoOpen: Bool = UserDefaults.standard.object(forKey: "revealOnMount") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoOpen, forKey: "revealOnMount") }
    }
    @Published var autoSelfTest: Bool = UserDefaults.standard.object(forKey: "autoSelfTestBeforeMount") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoSelfTest, forKey: "autoSelfTestBeforeMount") }
    }
    @Published var skipPassedSelfTest: Bool = UserDefaults.standard.object(forKey: "skipPassedSelfTest") as? Bool ?? true {
        didSet { UserDefaults.standard.set(skipPassedSelfTest, forKey: "skipPassedSelfTest") }
    }
    @Published var showMenuBar: Bool = UserDefaults.standard.object(forKey: "showMenuBarIcon") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showMenuBar, forKey: "showMenuBarIcon")
            onMenuBarToggle?(showMenuBar)
        }
    }

    var onStateChanged: (() -> Void)?
    var onMenuBarToggle: ((Bool) -> Void)?

    var selected: DiskTarget? {
        if let id = selectedID, let found = targets.first(where: { $0.id == id }) {
            return found
        }
        return targets.first
    }

    var busy: Bool { job != nil }
    var mounted: Bool { selected?.volume != nil }
    var anyMounted: Bool { targets.contains { $0.volume != nil } }
    var hasActiveLVM: Bool { targets.contains { $0.isLVM && $0.volume != nil } }

    var shouldRunSelfTestBeforeMount: Bool {
        guard autoSelfTest else { return false }
        if skipPassedSelfTest && lastCheck != nil { return false }
        return true
    }

    var badge: String {
        if let v = selected?.volume {
            return v.writable ? "已挂载 · 读写" : "已挂载 · 只读"
        }
        if !initialized { return "识别中" }
        guard let t = selected else { return "未找到" }
        if t.isKnownNonExt { return "不支持 · \(t.meta?.fsType ?? "非 ext")" }
        if job == .mount { return "挂载中" }
        if job == .fsck { return "检查中" }
        return "未挂载"
    }

    var statusDetail: String {
        if !issue.isEmpty {
            if !busyProcesses.isEmpty {
                let list = busyProcesses.map { "• \($0)" }.joined(separator: "\n")
                return "\(detail)\n\n当前占用该卷的进程：\n\(list)"
            }
            return detail
        }
        if let reason = driverProblem { return reason }
        if let date = lastCheck {
            let t = DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .medium)
            return "自检通过   ·   \(t)\n\n已在 128 MiB 临时镜像中核对 1,024 个目录项，完成中文文件名验证、8 MiB 写入、改名和删除临时文件，以及只读重挂后的内容校验。\n\n自检没有向内置或外置分区写入任何数据。"
        }
        return "自检在 128 MiB 临时镜像上完成，不会挂载或写入物理分区。"
    }

    var deviceDetail: String {
        guard let t = selected else {
            return "未检测到 Linux / ext4 分区。\n\n可连接外置 ext4 磁盘后刷新，或点击右上角“打开镜像”挂载 .img / .ext4 文件。"
        }
        var lines: [String] = [
            "分区标识    \(t.disk)",
            "目标容量    \(t.sizeText)",
            "设备位置    \(t.locationLabel)" + (t.busProtocol.isEmpty ? "" : "  (\(t.busProtocol))"),
            "分区类型    \(t.content)",
            "挂载状态    \(badge)",
            "驱动版本    mac-ext4 0.2.0  ·  FSKit"
        ]
        if t.isLVM {
            if let vg = t.lvmVGName { lines.append("卷组名称    \(vg)") }
            if let lv = t.lvmLVName { lines.append("逻辑卷名    \(lv)") }
            lines.append("成员分区    \(t.lvmPVs.joined(separator: ", "))")
            let fuseLabel: String
            switch macFUSEState {
            case .ready: fuseLabel = "macFUSE 5（FSKit 后端已就绪）"
            case .extensionDisabled: fuseLabel = "macFUSE 已安装（扩展未启用）"
            case .notInstalled: fuseLabel = "macFUSE 5 未安装"
            }
            lines.append("挂载后端    \(fuseLabel)")
            lines.append("访问模式    支持只读与读写（无 127.0.0.1 回环）")
        }
        if let m = t.meta {
            lines.append("识别格式    \(m.fsType)" + (m.isExt ? "（块大小 \(m.blockSize) B）" : ""))
            if m.isExt {
                if !m.volumeName.isEmpty { lines.append("文件系统卷标    \(m.volumeName)") }
                lines.append(String(format: "特性标志    compat=0x%x · incompat=0x%x · ro=0x%x", m.compat, m.incompat, m.roCompat))
                if !m.volumeUUID.isEmpty {
                    lines.append("\n文件系统 UUID\n\(m.volumeUUID)")
                }
            }
        }
        if let uuid = t.diskUUID, !uuid.isEmpty {
            lines.append("\nGPT 分区 UUID\n\(uuid)")
        }
        if let img = t.imagePath {
            lines.append("\n镜像文件\n\(img)")
        }
        if let v = t.volume {
            lines.append("\n挂载路径\n\(v.path)")
            if let total = v.totalBytes, let avail = v.availableBytes, let used = v.usedBytes {
                lines.append("容量统计    已用 \(formatBytes(used)) / 共 \(formatBytes(total))（可用 \(formatBytes(avail))）")
            }
        }
        return lines.joined(separator: "\n")
    }

    private var progressTicket: UUID?
    private var clearCopy: DispatchWorkItem?
    let queue = DispatchQueue(label: "local.ext4.console", qos: .userInitiated)

    func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        clearCopy?.cancel()
        copiedValue = text
        let reset = DispatchWorkItem { [weak self] in self?.copiedValue = nil }
        clearCopy = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: reset)
    }

    func select(_ target: DiskTarget) {
        guard !busy && !warning else { return }
        if selectedID != target.id {
            selectedID = target.id
            mode = .read
            copiedValue = nil
            issue = ""
            detail = ""
            busyProcesses = []
            success = ""
            onStateChanged?()
        }
    }

    func invalid(_ error: Error) {
        let why = error.localizedDescription
        let procs = (error as? Problem)?.busyProcesses ?? []
        busyProcesses = procs
        detail = why
        if why.contains("is disabled") || why.contains("未启用") || why.contains("No extension with fsShortName") {
            issue = "请启用文件系统扩展"
            detail = "在系统设置的“登录项与扩展”中选择“按类别”，点开“文件系统扩展”，启用 Ext4 File System。"
        } else if why.contains("(-128)") || why.contains("取消") {
            issue = "操作已取消"
            detail = "未完成系统授权，已停止操作。"
        } else if !procs.isEmpty || why.lowercased().contains("busy") || why.contains("资源忙") || why.contains("仍在使用") {
            issue = "卷仍在使用中"
            detail = "请关闭正在使用此卷的访达窗口、应用程序或终端目录后再试。"
        } else {
            issue = "操作未完成"
        }
    }

    func action(
        _ kind: Activity,
        _ text: String,
        quiet: Bool = false,
        preferredDisk: String? = nil,
        _ work: @escaping (@escaping (Double, String) -> Void) throws -> String
    ) {
        guard job == nil else { return }
        let ticket = UUID()
        progressTicket = ticket
        job = kind
        stage = text
        fraction = 0.03
        if !quiet {
            issue = ""
            detail = ""
            success = ""
            busyProcesses = []
        }
        let notify: (Double, String) -> Void = { [weak self] p, step in
            DispatchQueue.main.async {
                guard let self = self, self.progressTicket == ticket else { return }
                self.fraction = p
                self.stage = step
            }
        }
        queue.async {
            let result = Result { try work(notify) }
            let snap = SystemSnapshot.fetch()
            DispatchQueue.main.async {
                self.progressTicket = nil
                self.job = nil
                self.initialized = true

                let prevDisk = self.selected?.disk
                let prevPath = self.selected?.volume?.path

                self.targets = snap.targets
                self.driverReady = snap.driverReady
                self.driverProblem = snap.driverProblem
                self.macFUSEState = snap.macFUSEState

                if let wantDisk = preferredDisk, let matched = snap.targets.first(where: { $0.disk == wantDisk }) {
                    self.selectedID = matched.id
                } else if let cur = self.selectedID, !snap.targets.contains(where: { $0.id == cur }) {
                    self.selectedID = snap.targets.first?.id
                } else if self.selectedID == nil {
                    self.selectedID = snap.targets.first?.id
                }

                if prevDisk != self.selected?.disk || prevPath != self.selected?.volume?.path {
                    self.mode = .read
                    self.copiedValue = nil
                }

                switch result {
                case .failure(let error):
                    self.invalid(error)
                case .success(let value):
                    switch kind {
                    case .test:
                        self.lastCheck = Date()
                    case .mount:
                        if self.shouldRunSelfTestBeforeMount { self.lastCheck = Date() }
                        if self.autoOpen, let target = self.selected, target.volume?.path == value {
                            self.reveal(target)
                        }
                    case .eject:
                        self.success = value.isEmpty ? "已安全卸载" : value
                    case .fsck:
                        self.fsckReportTitle = "\(self.selected?.disk ?? "") 只读一致性检查"
                        self.fsckReportBody = value
                        self.showFsckReport = true
                        self.success = "一致性检查完成"
                    case .attach:
                        if let matched = snap.targets.first(where: { $0.disk == value }) {
                            self.selectedID = matched.id
                        }
                        self.success = "已接入镜像，可选择模式挂载"
                    case .scan:
                        break
                    }
                }
                self.onStateChanged?()
            }
        }
    }

    func refresh(_ quiet: Bool = false) {
        guard !warning && !forceEjectWarning else { return }
        action(.scan, "扫描磁盘与分区", quiet: quiet) { _ in "" }
    }

    func runCheck() {
        guard !warning && !forceEjectWarning else { return }
        action(.test, "正在验证驱动") { progress in
            try engine.test(progress: progress)
        }
    }

    func choose(_ value: Access) {
        guard !busy && !mounted && !warning else { return }
        mode = value
    }

    func requestMount() {
        guard let t = selected, !busy && !mounted && driverReady && !t.isKnownNonExt else { return }
        if t.isLVM && macFUSEState != .ready {
            if macFUSEState == .notInstalled {
                openMacFUSEInstaller()
            } else {
                settings()
            }
            return
        }
        if mode == .write {
            warning = true
        } else {
            mount(target: t, write: false)
        }
    }

    func mount(_ write: Bool) {
        guard let t = selected else { return }
        mount(target: t, write: write)
    }

    func mount(target: DiskTarget, write: Bool) {
        guard !busy && target.volume == nil && driverReady && !target.isKnownNonExt else { return }
        if target.isLVM && macFUSEState != .ready {
            if macFUSEState == .notInstalled {
                openMacFUSEInstaller()
            } else {
                settings()
            }
            return
        }
        let runTest = shouldRunSelfTestBeforeMount
        selectedID = target.id
        action(.mount, runTest ? "正在验证驱动" : "正在准备挂载", preferredDisk: target.disk) { progress in
            try engine.mountTarget(target, readWrite: write, runSelfTest: runTest, progress: progress)
        }
    }

    func openMacFUSEInstaller() {
        if let dmg = engine.macFUSEInstallerURL {
            NSWorkspace.shared.open(dmg)
        } else if let url = URL(string: "https://github.com/macfuse/macfuse/releases/tag/macfuse-5.5.0") {
            NSWorkspace.shared.open(url)
        }
    }

    func eject(force: Bool = false) {
        guard let t = selected else { return }
        eject(target: t, force: force)
    }

    func eject(target: DiskTarget, force: Bool = false) {
        guard target.volume != nil && !warning else { return }
        action(.eject, force ? "正在强制卸载" : "正在安全卸载", preferredDisk: target.disk) { progress in
            progress(0.45, force ? "等待强制卸载授权" : "正在卸载文件系统")
            return try engine.unmountTarget(target, force: force)
        }
    }

    func runFsck() {
        guard let t = selected, t.volume == nil, !t.isKnownNonExt, !t.isLVM, !warning else { return }
        action(.fsck, "正在准备只读检查", preferredDisk: t.disk) { progress in
            try engine.checkFilesystem(t, progress: progress)
        }
    }

    func detachImage(_ target: DiskTarget) {
        guard target.isVirtual && !busy else { return }
        action(.eject, "正在弹出镜像") { progress in
            progress(0.5, "正在移除虚拟磁盘")
            try engine.detachImage(target)
            return "已弹出磁盘镜像"
        }
    }

    func openImagePicker() {
        guard !busy else { return }
        let openPanel = NSOpenPanel()
        openPanel.title = "选择 ext2 / ext3 / ext4 磁盘镜像"
        openPanel.message = "支持 .img、.ext4、.raw 等原始磁盘镜像文件（无需管理员密码）"
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.begin { [weak self] response in
            guard response == .OK, let url = openPanel.url else { return }
            self?.attachImage(url)
        }
    }

    func attachImage(_ url: URL) {
        guard !busy else { return }
        action(.attach, "正在接入磁盘镜像") { progress in
            progress(0.4, "正在识别镜像中的 ext 分区")
            let disk = try engine.attachImage(url)
            progress(0.9, "正在更新设备列表")
            return disk
        }
    }

    func reveal(_ target: DiskTarget? = nil) {
        guard let t = target ?? selected, let v = t.volume else { return }
        let disk = t.disk
        let expectedPath = v.path
        queue.async { [weak self] in
            guard let actual = try? engine.mounted(disk), actual.path == expectedPath else {
                DispatchQueue.main.async { self?.refresh() }
                return
            }
            DispatchQueue.main.async {
                if !NSWorkspace.shared.open(URL(fileURLWithPath: expectedPath, isDirectory: true)) {
                    self?.invalid(Problem("无法在访达打开卷，请刷新挂载状态。"))
                }
            }
        }
    }

    func openInTerminal(_ target: DiskTarget? = nil) {
        guard let t = target ?? selected, let v = t.volume else { return }
        let path = v.path
        queue.async {
            let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([URL(fileURLWithPath: path, isDirectory: true)], withApplicationAt: terminalURL, configuration: config) { _, _ in }
        }
    }

    func settings() {
        preferences = false
        queue.async { [weak self] in
            do {
                try engine.checkDriver()
                let isReg = try engine.registered()
                if !isReg {
                    engine.registerBundledDriverIfNeeded()
                }
                DispatchQueue.main.async {
                    if !isReg {
                        NSWorkspace.shared.open(engine.driver)
                    }
                    if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.invalid(error)
                }
            }
        }
    }
}
