import AppKit
import SwiftUI
import UniformTypeIdentifiers

private extension Color {
    init(_ value: UInt32) {
        self.init(.sRGB, red: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }
    static let bright = Color(0x3185ff)
    static let cobalt = Color(0x1968ec)
    static let jade = Color(0x15aa83)
}

private struct Tactile: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.47)
            .scaleEffect(configuration.isPressed ? 0.982 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct IconControl: View {
    let icon: String
    let label: String
    var spin = false
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .symbolEffect(.rotate, options: .repeating, isActive: spin)
                .frame(width: 30, height: 30)
                .contentShape(Circle())
                .background(.primary.opacity(hovered ? 0.09 : 0), in: Circle())
        }
        .buttonStyle(Tactile())
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct TargetSwitcher: View {
    @ObservedObject var state: Panel
    @Environment(\.colorScheme) var theme
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(state.targets) { target in
                    let isSelected = state.selected?.id == target.id
                    let dotColor: Color = target.volume != nil
                        ? Color(0x18c495)
                        : (target.isKnownNonExt ? .orange : .secondary.opacity(0.55))
                    HStack(spacing: 6) {
                        Button { state.select(target) } label: {
                            HStack(spacing: 6) {
                                Circle().fill(dotColor).frame(width: 6, height: 6)
                                Text(target.isLVM ? (target.lvmLVName ?? "LVM (\(target.lvmPVs.count) 分区)") : (target.meta?.volumeName.isEmpty == false ? target.meta!.volumeName : target.disk))
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                Text(target.isKnownNonExt ? (target.meta?.fsType ?? "不支持") : target.sizeText)
                                    .font(.system(size: 11))
                                    .foregroundStyle(isSelected ? Color.bright : .secondary)
                            }
                            .padding(.vertical, 5)
                            .padding(.leading, 10)
                            .padding(.trailing, target.isVirtual && target.volume == nil ? 4 : 10)
                        }
                        .buttonStyle(.plain)

                        if target.isVirtual && target.volume == nil {
                            Button { state.detachImage(target) } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 7)
                            .help("弹出该虚拟磁盘镜像")
                        }
                    }
                    .background(
                        Capsule().fill(
                            isSelected
                                ? Color.bright.opacity(theme == .dark ? 0.22 : 0.12)
                                : Color.secondary.opacity(theme == .dark ? 0.14 : 0.08)
                        )
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            isSelected ? Color.bright.opacity(0.65) : Color.secondary.opacity(0.16),
                            lineWidth: isSelected ? 1.1 : 0.7
                        )
                    )
                }
            }
            .padding(.vertical, 2)
        }
        .disabled(state.busy)
    }
}

private struct HeroSurface: View {
    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(
                    stops: [
                        .init(color: Color(0x184e84), location: 0),
                        .init(color: Color(0x193d73), location: 0.39),
                        .init(color: Color(0x112959), location: 0.76),
                        .init(color: Color(0x0c2548), location: 1)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(colors: [Color(0x33e9dc).opacity(0.76), Color(0x109fbf).opacity(0.33), .clear], center: .init(x: 0.015, y: 0.95), startRadius: 0, endRadius: 223)
                RadialGradient(colors: [Color(0x598aff).opacity(0.74), Color(0x365ff0).opacity(0.23), .clear], center: .init(x: 0.37, y: -0.1), startRadius: 0, endRadius: 185)
                RadialGradient(colors: [Color(0x167dbb).opacity(0.51), .clear], center: .init(x: 1.02, y: 1.22), startRadius: 5, endRadius: 165)
                Canvas { context, size in
                    let w = size.width, h = size.height
                    for i in 0...22 {
                        let k = CGFloat(i)
                        var path = Path()
                        path.move(to: .init(x: -10, y: h * 0.44 + k * 4.3))
                        path.addCurve(to: .init(x: w * 0.48 + k * 2, y: -4), control1: .init(x: 104, y: h * 1.15 + k * 4.9), control2: .init(x: 104 + k * 3.6, y: -16 + k * 1.15))
                        let gradient = Gradient(colors: [.white.opacity(0.19), .white.opacity(0.09), .clear])
                        context.stroke(path, with: .linearGradient(gradient, startPoint: .zero, endPoint: .init(x: w * 0.49, y: 0)), lineWidth: 0.65)
                    }
                    for i in 0...16 {
                        let k = CGFloat(i)
                        var path = Path()
                        path.move(to: .init(x: w * 0.43 + k * 6, y: h + 5))
                        path.addCurve(to: .init(x: w + 6, y: h * 0.28 + k * 6), control1: .init(x: w * 0.68, y: h * 0.70 + k * 5), control2: .init(x: w * 0.84 + k * 2, y: h * 1.01 + k * 3))
                        let gradient = Gradient(colors: [.clear, Color(0x8deaff).opacity(0.22)])
                        context.stroke(path, with: .linearGradient(gradient, startPoint: .init(x: w * 0.69, y: 0), endPoint: .init(x: w, y: 0)), lineWidth: 0.6)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

private struct Hero: View {
    static let drive = Bundle.main.url(forResource: "Drive", withExtension: "png").flatMap { NSImage(contentsOf: $0) }
        ?? NSImage(systemSymbolName: "externaldrive.fill", accessibilityDescription: nil)!
    @ObservedObject var state: Panel
    @State private var info = false
    @State private var hoverInfo = false
    @State private var hoverFsck = false

    var body: some View {
        let target = state.selected
        HStack(spacing: 16) {
            Image(nsImage: Self.drive)
                .resizable()
                .scaledToFit()
                .frame(width: 170)
                .shadow(color: .black.opacity(0.19), radius: 9, y: 7)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(target?.displayName ?? "未检测到分区")
                        .font(.system(size: 24, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(
                                state.mounted
                                    ? Color(0x4cffca)
                                    : (target == nil || target?.isKnownNonExt == true ? .orange : Color(0xc0d7f4))
                            )
                            .frame(width: 6, height: 6)
                        Text(state.badge).font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(.white.opacity(0.13), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 0.6))
                    .fixedSize()
                }
                HStack(spacing: 10) {
                    Text(target?.sizeText ?? "—").monospacedDigit()
                    Circle().frame(width: 3, height: 3).opacity(0.65)
                    Text(target?.locationLabel ?? "请连接磁盘或打开镜像")
                    if let flavor = target?.meta?.fsType, !flavor.isEmpty {
                        Circle().frame(width: 3, height: 3).opacity(0.65)
                        Text(flavor.uppercased())
                    }
                }
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Color(0xc7dffc))

                HStack(spacing: 11) {
                    if let d = target?.disk {
                        Button { state.copy(d) } label: {
                            HStack(spacing: 5) {
                                Text(state.copiedValue == d ? "已复制" : d)
                                    .font(.system(size: 12.5, design: .monospaced))
                                Image(systemName: state.copiedValue == d ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(Tactile())
                        .help("复制设备标识")
                        .accessibilityLabel("复制 \(d)")

                        Divider().frame(height: 12).overlay(.white.opacity(0.26))
                    }
                    Button { info = true } label: {
                        HStack(spacing: 4) {
                            Text("分区详情")
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(Tactile())
                    .onHover { hoverInfo = $0 }
                    .underline(hoverInfo)
                    .popover(isPresented: $info, arrowEdge: .bottom) {
                        DetailView(title: "分区详情", text: state.deviceDetail)
                    }

                    if let t = target, t.volume == nil, !t.isKnownNonExt, !t.isLVM {
                        Divider().frame(height: 12).overlay(.white.opacity(0.26))
                        Button { state.runFsck() } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "stethoscope").font(.system(size: 10.5, weight: .medium))
                                Text("只读检查")
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(Tactile())
                        .disabled(state.busy)
                        .onHover { hoverFsck = $0 }
                        .underline(hoverFsck)
                        .help("对未挂载分区执行只读一致性检查（ext4 check -n，⌘K）")
                    }
                }
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.86))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: 160)
        .foregroundStyle(.white)
        .background(HeroSurface())
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.11), lineWidth: 0.8))
    }
}

private struct ModeTile: View {
    let option: Access
    let selected: Bool
    let subtitle: String
    let choose: () -> Void
    @Environment(\.colorScheme) var theme
    @State private var hover = false

    var body: some View {
        let accent = theme == .dark ? Color(0x6cadff) : .cobalt
        let base = theme == .dark ? Color(0x282b32) : .white
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: choose) {
            HStack(spacing: 12) {
                Image(systemName: option == .read ? "eye.fill" : "pencil.line")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(selected ? accent : Color.secondary)
                    .frame(width: 34, height: 34)
                    .background((selected ? accent : Color.secondary).opacity(0.115), in: Circle())
                VStack(alignment: .leading, spacing: 5) {
                    Text(option.rawValue).font(.system(size: 15, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17, weight: .regular))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(selected ? Color.white : Color.secondary.opacity(0.46), selected ? Color.bright : Color.clear)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
            .frame(height: 75)
            .background(shape.fill(base))
            .overlay(shape.fill((selected ? Color.bright : Color.primary).opacity(selected ? (theme == .dark ? 0.11 : 0.07) : (hover ? 0.046 : 0))))
            .overlay(shape.strokeBorder(selected ? Color.bright : .secondary.opacity(hover ? 0.52 : 0.22), lineWidth: selected ? 1.6 : 1))
            .contentShape(shape)
        }
        .buttonStyle(Tactile())
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(option == .read ? "选择只读模式（⌘1）" : "选择读写模式（⌘2）")
    }
}

private struct PrimaryButton: View {
    let label: String
    let icon: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium))
                Text(label).font(.system(size: 15.5, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(LinearGradient(colors: [Color(0x338aff), Color(0x1769ee)], startPoint: .top, endPoint: .bottom), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
            .shadow(color: Color.cobalt.opacity(enabled ? 0.22 : 0), radius: 6, y: 3)
            .brightness(hover && enabled ? 0.045 : 0)
            .contentShape(shape)
        }
        .buttonStyle(Tactile())
        .onHover { hover = $0 }
    }
}

private struct DetailView: View {
    let title: String
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            ScrollView {
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.system(size: 12.5))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 300)
        }
        .frame(width: 340, alignment: .leading)
        .padding(20)
    }
}

private struct SafetyLine: View {
    @ObservedObject var state: Panel
    @State private var checkInfo = false
    @Environment(\.colorScheme) var theme

    var body: some View {
        let failed = !state.issue.isEmpty || state.driverProblem != nil
        let complete = state.lastCheck != nil
        let accent = failed ? Color.orange : (theme == .dark ? Color(0x4adbbb) : Color(0x09816e))
        let busy = state.busy && state.job != .scan
        let summary = !state.issue.isEmpty ? state.issue : "请检查驱动或扩展"

        HStack(spacing: 12) {
            Image(systemName: failed ? "exclamationmark.triangle.fill" : (complete && !busy ? "checkmark.shield.fill" : "shield.lefthalf.filled"))
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 38, height: 38)
                .background(accent.opacity(0.11), in: Circle())

            VStack(alignment: .leading, spacing: 5) {
                if busy {
                    Text(state.stage).font(.system(size: 13, weight: .medium))
                    ProgressView(value: state.fraction).tint(.bright).controlSize(.small)
                        .animation(.easeInOut(duration: 0.2), value: state.fraction)
                } else {
                    Text(failed ? summary : (!state.success.isEmpty ? state.success : (complete ? "镜像自检通过" : "镜像读写自检")))
                        .font(.system(size: 14, weight: .semibold))
                    if failed {
                        Text(state.busyProcesses.isEmpty ? "查看详情以解决问题" : "检测到 \(state.busyProcesses.count) 个占用进程，点右侧查看")
                            .foregroundStyle(.secondary)
                            .font(.system(size: 12))
                    } else if complete, let t = state.lastCheck {
                        HStack(spacing: 8) {
                            Text(t, style: .time).foregroundStyle(.secondary).monospacedDigit()
                            Button("查看结果") { checkInfo = true }.buttonStyle(.link)
                        }
                        .font(.system(size: 12))
                    } else {
                        Text("使用临时镜像验证，不写入物理分区").foregroundStyle(.secondary).font(.system(size: 12))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if busy {
                Text("\(Int(state.fraction * 100))%")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if failed {
                Button("查看详情") { state.showDetails = true }.controlSize(.large)
            } else {
                Button(complete ? "重新自检" : "运行自检") { state.runCheck() }
                    .controlSize(.large)
                    .disabled(state.busy)
                    .help("只在临时镜像中测试读写（⌘T）")
            }
        }
        .frame(height: 46)
        .popover(isPresented: $checkInfo) {
            DetailView(title: "镜像读写自检", text: state.statusDetail)
        }
    }
}

private struct PreferenceView: View {
    @ObservedObject var state: Panel
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("挂载与界面偏好").font(.headline)
            Toggle("挂载后自动在访达中打开", isOn: $state.autoOpen)
                .toggleStyle(.switch).controlSize(.small)
            Toggle("挂载前自动运行镜像自检", isOn: $state.autoSelfTest)
                .toggleStyle(.switch).controlSize(.small)
            Toggle("本会话自检通过后跳过重复自检", isOn: $state.skipPassedSelfTest)
                .toggleStyle(.switch).controlSize(.small)
                .disabled(!state.autoSelfTest)
                .opacity(state.autoSelfTest ? 1 : 0.5)
            Toggle("在菜单栏显示快捷图标", isOn: $state.showMenuBar)
                .toggleStyle(.switch).controlSize(.small)

            Divider()

            HStack(spacing: 10) {
                Image(systemName: "puzzlepiece.extension").font(.title3).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ext4 File System").font(.system(size: 13, weight: .medium))
                    Text("FSKit  ·  mac-ext4 0.2.0").foregroundStyle(.secondary).font(.caption)
                }
                Spacer()
                Button("扩展设置") { state.settings() }
            }
            Text("在“登录项与扩展”中按类别找到“文件系统扩展”，打开 Ext4 File System。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Button("使用说明") {
                    state.preferences = false
                    if let docs = engine.docsURL {
                        if !NSWorkspace.shared.open(docs) {
                            NSWorkspace.shared.activateFileViewerSelecting([docs])
                        }
                    }
                }
                .buttonStyle(.link)
                Spacer()
                Text("读写台 3.2.1  ·  自包含版").foregroundStyle(.secondary).font(.caption)
            }
        }
        .frame(width: 296, alignment: .leading)
        .padding(18)
    }
}

struct WindowView: View {
    @ObservedObject var state: Panel
    @Environment(\.colorScheme) var theme
    @State private var dropTargeted = false

    var header: some View {
        ZStack {
            Text("Ext4 读写台").font(.system(size: 14, weight: .semibold))
            HStack(spacing: 4) {
                Spacer()
                IconControl(icon: "externaldrive.badge.plus", label: "打开 ext4 磁盘镜像（⌘I）") {
                    state.openImagePicker()
                }
                IconControl(icon: "arrow.clockwise", label: "刷新状态（⌘R）", spin: state.job == .scan) {
                    state.refresh()
                }
                IconControl(icon: "gearshape", label: "偏好与扩展设置（⌘,）") {
                    state.preferences.toggle()
                }
                .popover(isPresented: $state.preferences, arrowEdge: .bottom) {
                    PreferenceView(state: state)
                }
            }
            .disabled(state.busy)
        }
        .frame(height: 48)
        .padding(.bottom, 2)
        .padding(.trailing, -4)
    }

    var selection: some View {
        let target = state.selected
        let writeSubtitle: String = {
            if target?.isLVM == true {
                return "ext4-core + FSKit 后端"
            }
            if let m = target?.meta, m.isExt, !m.canWrite {
                return "此卷含仅只读特性"
            }
            return "添加、修改和删除文件"
        }()

        return VStack(spacing: 14) {
            HStack {
                Text("挂载模式").font(.system(size: 15, weight: .semibold))
                Spacer()
                Toggle("挂载后打开访达", isOn: $state.autoOpen)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .tint(.bright)
            }
            .frame(height: 24)

            if let t = target, t.isKnownNonExt {
                HStack(spacing: 12) {
                    Image(systemName: "info.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("此分区不是 ext2/ext3/ext4（识别为 \(t.meta?.fsType ?? "其他格式")）")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("请选择上方其他 Linux 分区，或点击右上角挂载 ext4 磁盘镜像。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(height: 75)
                .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
            } else {
                HStack(spacing: 12) {
                    ForEach(Access.allCases, id: \.self) { mode in
                        ModeTile(
                            option: mode,
                            selected: state.mode == mode,
                            subtitle: mode == .read ? "查看和复制文件" : writeSubtitle
                        ) { state.choose(mode) }
                    }
                }
            }

            if state.initialized && !state.driverReady {
                PrimaryButton(label: "打开扩展设置", icon: "gearshape") { state.settings() }
            } else if let t = target, t.isLVM, state.macFUSEState == .notInstalled {
                PrimaryButton(label: "安装 macFUSE 5.5.0（FSKit 后端）", icon: "arrow.down.circle") {
                    state.openMacFUSEInstaller()
                }
            } else if let t = target, t.isLVM, state.macFUSEState == .extensionDisabled {
                PrimaryButton(label: "打开扩展设置启用 macFUSE", icon: "gearshape") {
                    state.settings()
                }
            } else if target == nil {
                HStack(spacing: 12) {
                    PrimaryButton(label: "打开 ext4 磁盘镜像…", icon: "externaldrive.badge.plus") { state.openImagePicker() }
                    Button { state.refresh() } label: {
                        Label("重新扫描", systemImage: "arrow.clockwise")
                            .font(.system(size: 14, weight: .medium))
                            .frame(width: 126, height: 46)
                            .background(Color.secondary.opacity(0.13), in: RoundedRectangle(cornerRadius: 13))
                    }
                    .buttonStyle(Tactile())
                }
            } else {
                let btnLabel: String = {
                    if state.job == .mount { return "正在挂载…" }
                    if target?.isKnownNonExt == true { return "不支持的文件系统" }
                    if target?.isLVM == true {
                        return state.mode == .read ? "以只读方式挂载 LVM 卷" : "以读写方式挂载 LVM 卷…"
                    }
                    return state.mode == .read ? "以只读方式挂载" : "以读写方式挂载…"
                }()
                PrimaryButton(label: btnLabel, icon: "arrow.up.to.line.compact") {
                    state.requestMount()
                }
                .disabled(!state.driverReady || target?.isKnownNonExt == true)
            }
        }
        .disabled(state.busy)
    }

    func connected(_ target: DiskTarget, _ v: Volume) -> some View {
        VStack(spacing: 13) {
            HStack {
                Text("挂载位置").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(target.isLVM ? "LVM FSKit 原生挂载 · 退出应用前请先安全卸载" : (target.isVirtual ? "卸载后自动弹出镜像" : "用完后请安全卸载"))
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
            }
            .frame(height: 22)

            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.cyan)
                    Text(v.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    IconControl(icon: "terminal", label: "在终端中打开（⌘⇧T）") {
                        state.openInTerminal(target)
                    }
                    IconControl(icon: state.copiedValue == v.path ? "checkmark" : "doc.on.doc", label: "复制挂载路径") {
                        state.copy(v.path)
                    }
                }

                if let frac = v.usedFraction, let used = v.usedBytes, let total = v.totalBytes, let avail = v.availableBytes {
                    VStack(spacing: 5) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.16))
                                Capsule()
                                    .fill(frac > 0.9 ? Color.orange : Color.bright)
                                    .frame(width: max(6, geo.size.width * frac))
                            }
                        }
                        .frame(height: 5)
                        HStack {
                            Text("已用 \(formatBytes(used)) / \(formatBytes(total))")
                            Spacer()
                            Text("可用 \(formatBytes(avail))")
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))

            HStack(spacing: 12) {
                PrimaryButton(label: "在访达中打开", icon: "folder") { state.reveal(target) }
                Button { state.eject(target: target, force: false) } label: {
                    Label("安全卸载", systemImage: "eject.fill")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 146, height: 46)
                        .background(Color.secondary.opacity(0.13), in: RoundedRectangle(cornerRadius: 13))
                }
                .buttonStyle(Tactile())
                .help("安全卸载此卷（⌘E）")
            }
        }
        .disabled(state.busy)
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header
                if state.targets.count > 1 {
                    TargetSwitcher(state: state)
                        .padding(.bottom, 10)
                }
                Hero(state: state)
                Group {
                    if let target = state.selected, let value = target.volume {
                        connected(target, value)
                    } else {
                        selection
                    }
                }
                .padding(.top, 19)
                Divider().padding(.top, 20)
                SafetyLine(state: state)
                    .padding(.top, 14)
                    .padding(.bottom, 18)
            }
            .padding(.horizontal, 24)
            .frame(width: 586)
            .background(theme == .dark ? Color(0x1d1f24) : Color(0xf7f9fc))

            if dropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.bright.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.bright, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    )
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "externaldrive.badge.plus").font(.system(size: 32, weight: .medium)).foregroundStyle(Color.bright)
                            Text("松开以接入 ext4 磁盘镜像").font(.headline)
                        }
                        .padding(20)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    )
                    .padding(12)
            }
        }
        .ignoresSafeArea()
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            guard let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    DispatchQueue.main.async { state.attachImage(url) }
                } else if let url = item as? URL {
                    DispatchQueue.main.async { state.attachImage(url) }
                }
            }
            return true
        }
        .alert("确认读写挂载？", isPresented: $state.warning) {
            Button("取消", role: .cancel) {}
            Button("确认读写挂载") { state.mount(true) }
        } message: {
            let t = state.selected
            if t?.isLVM == true {
                Text("目标为 \(t?.displayName ?? "LVM 卷")（\(t?.sizeText ?? "")，跨 \(t?.lvmPVs.count ?? 0) 个物理卷）。读写挂载将自动重放未完成的 ext4 日志并直接写入物理分区。请务必先确认 Linux 已完全关机，重要数据已备份。")
            } else {
                Text("目标为 \(t?.disk ?? "")（\(t?.sizeText ?? "")）。挂载后应用可更改或删除分区上的文件。请确认 Linux 已完全关机，重要文件已有备份。")
            }
        }
        .alert("确认强制卸载？", isPresented: $state.forceEjectWarning) {
            Button("取消", role: .cancel) {}
            Button("仍然强制卸载", role: .destructive) { state.eject(force: true) }
        } message: {
            Text("仍有进程正在访问此卷。强制卸载可能导致未保存的写入丢失或需要日志恢复。建议先关闭占用进程再安全卸载。")
        }
        .alert("操作详情", isPresented: $state.showDetails) {
            Button("关闭", role: .cancel) {}
            if !state.busyProcesses.isEmpty && state.mounted {
                Button("重试安全卸载") { state.eject(force: false) }
                Button("强制卸载…", role: .destructive) { state.forceEjectWarning = true }
            } else {
                Button("重新检测") { state.refresh() }
                if !state.driverReady { Button("扩展设置") { state.settings() } }
            }
        } message: {
            Text(state.statusDetail)
        }
        .sheet(isPresented: $state.showFsckReport) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "checkmark.shield.fill").font(.title2).foregroundStyle(.green)
                    Text(state.fsckReportTitle).font(.headline)
                    Spacer()
                }
                ScrollView {
                    Text(state.fsckReportBody)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .frame(height: 220)
                HStack {
                    Spacer()
                    Button("复制报告") { state.copy(state.fsckReportBody) }
                    Button("完成") { state.showFsckReport = false }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 460)
        }
    }
}
