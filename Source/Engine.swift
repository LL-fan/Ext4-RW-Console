import Foundation
import Darwin
import CryptoKit
import FSKit

struct Problem: LocalizedError {
    let text: String
    let busyProcesses: [String]
    init(_ text: String, busyProcesses: [String] = []) {
        self.text = text
        self.busyProcesses = busyProcesses
    }
    var errorDescription: String? { text }
}

func require(_ yes: Bool, _ msg: String) throws {
    if !yes { throw Problem(msg) }
}

func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func appleScriptEscape(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
}

func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .decimal
    formatter.allowedUnits = [.useMB, .useGB, .useTB]
    formatter.includesUnit = true
    formatter.isAdaptive = true
    return formatter.string(fromByteCount: max(0, bytes))
}

func shortSizeTag(_ bytes: Int64) -> String {
    let gb = Double(bytes) / 1_000_000_000.0
    if gb >= 1000 {
        return String(format: "%.1fT", gb / 1000.0)
    } else if gb >= 10 {
        return "\(Int(gb.rounded()))G"
    } else if gb >= 1 {
        return String(format: "%.1fG", gb)
    }
    let mb = max(1, Int((Double(bytes) / 1_000_000.0).rounded()))
    return "\(mb)M"
}

extension Data {
    var digest: String {
        SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined()
    }
    func num(_ at: Int, _ bytes: Int = 4) -> UInt32 {
        (0..<bytes).reduce(0) { $0 | UInt32(self[at + $1]) << ($1 * 8) }
    }
}

struct ProbedMeta: Codable, Equatable {
    var fsType: String          // "ext4", "ext3", "ext2", or non-ext name like "XFS"
    var isExt: Bool
    var volumeName: String
    var volumeUUID: String
    var blockSize: UInt64
    var totalSize: UInt64
    var compat: UInt32
    var incompat: UInt32
    var roCompat: UInt32
    var clean: Bool
    var hasErrors: Bool
    var canWrite: Bool
}

struct Header {
    // Supported feature masks matching mac-ext4 0.2.0 (crates/ext4-core/src/superblock.rs)
    static let readIncompatMask: UInt32 = 0x0003_E7D6
    static let writeIncompatMask: UInt32 = 0x0000_E2D6
    static let writeRoCompatMask: UInt32 = 0x0001_047B

    let superblock: Data
    let meta: ProbedMeta

    static func detectNonExt(_ head: Data) -> String? {
        if head.count >= 4 && head.subdata(in: 0..<4) == Data("XFSB".utf8) { return "XFS" }
        if head.count >= 11 && head.subdata(in: 3..<11) == Data("NTFS    ".utf8) { return "NTFS" }
        if head.count >= 6 && head.subdata(in: 0..<6) == Data([0x4C, 0x55, 0x4B, 0x53, 0xBA, 0xBE]) { return "LUKS 加密卷" }
        if head.count >= 520 && head.subdata(in: 512..<520) == Data("LABELONE".utf8) { return "LVM2 物理卷" }
        if head.count >= 4096 && head.subdata(in: 4086..<4096) == Data("SWAPSPACE2".utf8) { return "Linux Swap" }
        return nil
    }

    static func probe(_ head: Data) -> ProbedMeta? {
        guard head.count >= 2048 else { return nil }
        if let other = detectNonExt(head) {
            return ProbedMeta(
                fsType: other, isExt: false, volumeName: "", volumeUUID: "",
                blockSize: 0, totalSize: 0, compat: 0, incompat: 0, roCompat: 0,
                clean: true, hasErrors: false, canWrite: false
            )
        }
        guard let h = try? Header(head, validateState: false, forReadWrite: false) else {
            return nil
        }
        return h.meta
    }

    init(_ head: Data, validateState: Bool = true, forReadWrite: Bool = false, allowDirty: Bool = false) throws {
        try require(head.count == 4096, "无法读取分区头（需要 4 KiB）。")
        if let other = Self.detectNonExt(head) {
            throw Problem("该分区为 \(other) 文件系统，无法使用 ext4 驱动挂载。")
        }
        let sb = head.subdata(in: 1024..<2048)
        let magic = sb.num(56, 2)
        try require(magic == 0xEF53, "目标不是有效的 ext2/ext3/ext4 文件系统。")
        let logBlockSize = sb.num(24)
        try require(logBlockSize <= 2, "不支持的 ext 块大小（仅支持 1 KiB / 2 KiB / 4 KiB）。")

        let compat = sb.num(92)
        let incompat = sb.num(96)
        let roCompat = sb.num(100)
        let state = sb.num(58, 2)

        // Verify metadata_csum CRC32C when enabled
        if (roCompat & 0x0400) != 0 {
            var c: UInt32 = .max
            for b in sb.prefix(1020) {
                c ^= UInt32(b)
                for _ in 0..<8 {
                    c = (c >> 1) ^ (c & 1 != 0 ? 0x82F6_3B78 : 0)
                }
            }
            try require(sb.num(0x175, 1) == 1 && sb.num(1020) == c, "超级块 CRC32C 校验失败，已停止。请在 Linux 中检查。")
        }

        let blockSize = UInt64(1024) << UInt64(logBlockSize)
        let blocksLo = UInt64(sb.num(4))
        let blocksHi = (incompat & 0x0080) != 0 ? UInt64(sb.num(0x150)) : 0
        let totalSize = (blocksLo | (blocksHi << 32)) &* blockSize

        // Parse volume label (offset 120, 16 bytes, null-terminated)
        let rawLabel = sb.subdata(in: 120..<136)
        let labelBytes = rawLabel.prefix { $0 != 0 }
        let volumeName = String(decoding: labelBytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        // Parse filesystem UUID (offset 104, 16 bytes)
        let u = [UInt8](sb.subdata(in: 104..<120))
        let uuidStr = String(
            format: "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
            u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7],
            u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]
        )

        let flavor: String
        if (incompat & 0x02C0) != 0 || (roCompat & 0x0468) != 0 {
            flavor = "ext4"
        } else if (compat & 0x0004) != 0 {
            flavor = "ext3"
        } else {
            flavor = "ext2"
        }

        let hasErrors = (state & 0x0002) != 0
        let clean = (state & 0x0001) != 0 && (incompat & 0x0004) == 0 && (roCompat & 0x10000) == 0 && !hasErrors
        let canRead = (incompat & ~Self.readIncompatMask) == 0
        let canWrite = (incompat & ~Self.writeIncompatMask) == 0 && (roCompat & ~Self.writeRoCompatMask) == 0

        if validateState {
            try require(!hasErrors, "文件系统超级块标记存在错误，请先在 Linux 中执行 e2fsck 检查。")
            if !allowDirty {
                try require(clean, "上次未正常卸载或需要恢复日志（needs_recovery / orphan），请先在 Linux 中检查后再挂载。")
            }
            try require(canRead, String(format: "包含驱动不支持的 ext4 不兼容特性（incompat=0x%x），无法挂载。", incompat & ~Self.readIncompatMask))
            if forReadWrite {
                try require(canWrite, "该卷包含仅支持只读的 ext4 特性，请切换为只读模式挂载。")
            }
        }

        self.superblock = sb
        self.meta = ProbedMeta(
            fsType: flavor,
            isExt: true,
            volumeName: volumeName,
            volumeUUID: uuidStr,
            blockSize: blockSize,
            totalSize: totalSize,
            compat: compat,
            incompat: incompat,
            roCompat: roCompat,
            clean: clean,
            hasErrors: hasErrors,
            canWrite: canWrite
        )
    }

    var size: UInt64 { meta.totalSize }

    func suggestedMountName(fallbackSize: Int64) -> String {
        let cleaned = meta.volumeName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        let safe = cleaned.hasPrefix(".") ? String(cleaned.drop(while: { $0 == "." })) : cleaned
        if !safe.isEmpty && safe.count <= 32 {
            return safe
        }
        return "Ext4-\(shortSizeTag(fallbackSize))"
    }
}

struct Volume: Equatable {
    var path: String
    var writable: Bool
    var ext: Bool
    var totalBytes: Int64?
    var availableBytes: Int64?

    var usedBytes: Int64? {
        guard let total = totalBytes, let avail = availableBytes else { return nil }
        return max(0, total - avail)
    }

    var usedFraction: Double? {
        guard let total = totalBytes, total > 0, let used = usedBytes else { return nil }
        return min(1.0, max(0.0, Double(used) / Double(total)))
    }
}

enum MacFUSEState: Equatable {
    case ready
    case extensionDisabled
    case notInstalled
}

struct DiskTarget: Identifiable, Equatable {
    let id: String
    let disk: String
    let wholeDisk: String
    let diskUUID: String?
    let size: Int64
    let isInternal: Bool
    let isVirtual: Bool
    let busProtocol: String
    let content: String
    var imagePath: String?
    var volume: Volume?
    var meta: ProbedMeta?
    var lvmPVs: [String] = []
    var lvmVGName: String?
    var lvmLVName: String?

    var isLVM: Bool { !lvmPVs.isEmpty }

    var isKnownNonExt: Bool {
        guard let m = meta else { return false }
        return !m.isExt
    }

    var displayName: String {
        if isLVM {
            if let lv = lvmLVName, !lv.isEmpty { return lv }
            return "Linux LVM 卷组"
        }
        if let m = meta {
            if !m.isExt { return "\(m.fsType) 分区" }
            if !m.volumeName.isEmpty { return m.volumeName }
        }
        if let img = imagePath {
            return URL(fileURLWithPath: img).deletingPathExtension().lastPathComponent
        }
        return "Linux 分区"
    }

    var locationLabel: String {
        if isLVM { return "LVM2 (\(lvmPVs.count) 分区)" }
        if isVirtual { return "磁盘镜像" }
        return isInternal ? "内置磁盘" : "外置磁盘"
    }

    var sizeText: String { formatBytes(size) }

    var shortLabel: String {
        if isLVM {
            return "\(displayName) · \(sizeText)"
        }
        let base = (meta?.volumeName.isEmpty == false) ? meta!.volumeName : disk
        return "\(base) · \(sizeText)"
    }
}

final class Engine {
    let folder: URL
    let fm = FileManager.default
    let id = "dev.watzon.macext4.fsmodule"
    let cliHash = "5f22045121bb4aa12793c5d3c8c208e1d6f713e5ce1ca33e9547726c104c2791"
    let moduleHash = "d66a32c35cdd824f77bc2297dce181d67235350a089e354004c58412a83b7a7d"
    let sampleHash = "9528f7b2fc5c18814111bea9c312a1290fc277d394999bf3d99a256428ce4b35"

    let lvmManager = LVMManager()
    private let metaStoreKey = "ext4.probedMetaCache.v3"
    private let metaLock = NSLock()
    private var metaCache: [String: ProbedMeta] = [:]

    init(_ folder: URL) {
        self.folder = folder
        if let data = UserDefaults.standard.data(forKey: metaStoreKey),
           let decoded = try? JSONDecoder().decode([String: ProbedMeta].self, from: data) {
            metaCache = decoded
        }
    }

    // Resolve embedded Helpers/Resources first (self-contained .app), then fall back to sibling Driver/
    var driver: URL {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Ext4.app")
        if fm.fileExists(atPath: bundled.path) { return bundled }
        return folder.appendingPathComponent("Driver/Ext4.app")
    }

    var cli: String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ext4")
        if fm.fileExists(atPath: bundled.path) { return bundled.path }
        return folder.appendingPathComponent("Driver/ext4").path
    }

    var lvmFuseHelper: String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ext4-lvm-fuse")
        if fm.fileExists(atPath: bundled.path) { return bundled.path }
        return folder.appendingPathComponent("Driver/ext4-lvm-fuse").path
    }

    var macFUSEInstallerURL: URL? {
        if let bundled = Bundle.main.url(forResource: "macfuse-5.5.0", withExtension: "dmg"),
           fm.fileExists(atPath: bundled.path) { return bundled }
        let sibling = folder.appendingPathComponent("Driver/macfuse-5.5.0.dmg")
        if fm.fileExists(atPath: sibling.path) { return sibling }
        return nil
    }

    func macFUSEState() -> MacFUSEState {
        let hasDylib = fm.fileExists(atPath: "/usr/local/lib/libfuse.2.dylib")
        let hasFSBundle = fm.fileExists(atPath: "/Library/Filesystems/macfuse.fs")
        guard hasDylib && hasFSBundle else { return .notInstalled }

        // Fail closed: only report ready when the FSKit module is actually
        // registered and enabled. Anything we cannot verify is shown as
        // "installed but not enabled" so the UI offers the settings entry.
        guard let lines = try? run("/usr/bin/pluginkit", ["-m", "-v", "-p", "com.apple.fskit.fsmodule"]) else {
            return .extensionDisabled
        }
        let ids: [String] = lines.components(separatedBy: "\n").compactMap { row in
            let trimmed = row.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().contains("macfuse") else { return nil }
            let idPart = trimmed.components(separatedBy: "(").first?.trimmingCharacters(in: .whitespaces) ?? ""
            let mid = idPart.replacingOccurrences(of: "+ ", with: "").replacingOccurrences(of: "- ", with: "")
            return mid.isEmpty ? nil : mid
        }
        guard !ids.isEmpty else { return .extensionDisabled }
        // -o backend=fskit uses the generic macFUSE FSKit module.
        let mid = ids.first(where: { $0 == "io.macfuse.app.fsmodule.macfuse" }) ?? ids[0]
        let plistURL = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.fskit.settings/enabledModules.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String] else {
            return .extensionDisabled
        }
        return list.contains(mid) ? .ready : .extensionDisabled
    }

    var sample: URL {
        if let res = Bundle.main.url(forResource: "TestVolume", withExtension: "img.gz") { return res }
        return folder.appendingPathComponent("Driver/TestVolume.img.gz")
    }

    var docsURL: URL? {
        if let res = Bundle.main.url(forResource: "使用说明", withExtension: "md") { return res }
        let sibling = folder.appendingPathComponent("使用说明.md")
        return fm.fileExists(atPath: sibling.path) ? sibling : nil
    }

    var selfExecutable: String {
        Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    func cachedMeta(for key: String) -> ProbedMeta? {
        metaLock.lock()
        defer { metaLock.unlock() }
        return metaCache[key]
    }

    func saveMeta(_ meta: ProbedMeta, for key: String) {
        metaLock.lock()
        metaCache[key] = meta
        let snapshot = metaCache
        metaLock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: metaStoreKey)
        }
    }

    @discardableResult
    func run(_ path: String, _ args: [String], to file: URL? = nil, stdinData: Data? = nil) throws -> String {
        let p = Process(), outPipe = Pipe(), errPipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "LANG": "en_US.UTF-8",
            "TMPDIR": NSTemporaryDirectory(),
            "USER": NSUserName()
        ]
        var inPipe: Pipe?
        if stdinData != nil {
            let ip = Pipe()
            p.standardInput = ip
            inPipe = ip
        } else {
            p.standardInput = FileHandle.nullDevice
        }

        var fh: FileHandle?
        if let dest = file {
            try Data().write(to: dest, options: .withoutOverwriting)
            fh = try FileHandle(forWritingTo: dest)
            p.standardOutput = fh
            p.standardError = errPipe
        } else {
            p.standardOutput = outPipe
            p.standardError = errPipe
        }
        defer { try? fh?.close() }

        try p.run()
        if let data = stdinData, let ip = inPipe {
            ip.fileHandleForWriting.write(data)
            try? ip.fileHandleForWriting.close()
        }

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        if file == nil {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.wait()
        p.waitUntilExit()

        let outText = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.terminationStatus == 0 else {
            let combined = !errText.isEmpty ? errText : outText
            let msg = combined.isEmpty
                ? "\(URL(fileURLWithPath: path).lastPathComponent) 失败（退出码 \(p.terminationStatus)）"
                : String(combined.prefix(1200))
            throw Problem(msg)
        }
        return outText
    }

    func plist(_ exe: String, _ args: [String]) throws -> [String: Any] {
        let text = try run(exe, args)
        guard let a = try PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any] else {
            throw Problem("无法解析系统设备信息。")
        }
        return a
    }

    func info(_ disk: String) throws -> [String: Any] {
        try plist("/usr/sbin/diskutil", ["info", "-plist", disk])
    }

    func allMounts() throws -> [String: Volume] {
        var result: [String: Volume] = [:]
        let text = try run("/sbin/mount", [])
        for row in text.components(separatedBy: "\n") where row.hasPrefix("/dev/") {
            guard let onRange = row.range(of: " on "),
                  let parenRange = row.range(of: " (", options: .backwards),
                  parenRange.lowerBound > onRange.upperBound else { continue }
            let dev = String(row[..<onRange.lowerBound]).replacingOccurrences(of: "/dev/", with: "")
            let path = String(row[onRange.upperBound..<parenRange.lowerBound])
            let flagStr = String(row[parenRange.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ")"))
            let flags = flagStr.components(separatedBy: ", ")
            let isExt = (flags.first == "ext4" || flags.first == "ext3" || flags.first == "ext2") && flags.contains("fskit")
            var total: Int64?
            var avail: Int64?
            if isExt {
                let url = URL(fileURLWithPath: path, isDirectory: true)
                if let vals = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]) {
                    if let t = vals.volumeTotalCapacity { total = Int64(t) }
                    if let a = vals.volumeAvailableCapacity { avail = Int64(a) }
                }
            }
            result[dev] = Volume(
                path: path,
                writable: !flags.contains("read-only"),
                ext: isExt,
                totalBytes: total,
                availableBytes: avail
            )
        }
        return result
    }

    func mounted(_ disk: String) throws -> Volume? {
        try allMounts()[disk]
    }

    func attachedImageMap() -> [String: String] {
        var map: [String: String] = [:]
        guard let pl = try? plist("/usr/bin/hdiutil", ["info", "-plist"]),
              let images = pl["images"] as? [[String: Any]] else { return map }
        for img in images {
            guard let path = img["image-path"] as? String,
                  let entities = img["system-entities"] as? [[String: Any]] else { continue }
            for ent in entities {
                if let dev = ent["dev-entry"] as? String, dev.hasPrefix("/dev/") {
                    map[String(dev.dropFirst(5))] = path
                }
            }
        }
        return map
    }

    func isUserReadable(_ disk: String) -> Bool {
        let devPath = "/dev/\(disk)"
        return access(devPath, R_OK) == 0
    }

    func readHeaderUnprivileged(_ disk: String) -> Data? {
        let path = "/dev/\(disk)"
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 4096), data.count == 4096 else { return nil }
        return data
    }

    func discoverTargets() throws -> [DiskTarget] {
        let mounts = (try? allMounts()) ?? [:]
        let images = attachedImageMap()
        let list = try plist("/usr/sbin/diskutil", ["list", "-plist"])
        let disks = list["AllDisksAndPartitions"] as? [[String: Any]] ?? []

        var candidates: [(disk: String, content: String, whole: String)] = []
        var lvmCandidates: [(disk: String, uuid: String, size: Int64)] = []
        var seen = Set<String>()

        for entry in disks {
            guard let whole = entry["DeviceIdentifier"] as? String else { continue }
            let partitions = entry["Partitions"] as? [[String: Any]] ?? []
            if !partitions.isEmpty {
                for part in partitions {
                    guard let dev = part["DeviceIdentifier"] as? String else { continue }
                    let content = part["Content"] as? String ?? ""
                    let isLVM = content == "Linux LVM"
                    if isLVM {
                        if mounts[dev] == nil {
                            let uuid = part["DiskUUID"] as? String ?? dev
                            let sz = part["Size"] as? Int64 ?? 0
                            lvmCandidates.append((dev, uuid, sz))
                        }
                        continue
                    }
                    let isLinux = content == "Linux Filesystem" || content == "Linux"
                    let isMountedExt = mounts[dev]?.ext == true
                    if (isLinux || isMountedExt) && seen.insert(dev).inserted {
                        candidates.append((dev, content, whole))
                    }
                }
            } else {
                let content = entry["Content"] as? String ?? ""
                let isMountedExt = mounts[whole]?.ext == true
                let isUserImage = images[whole] != nil && !whole.isEmpty
                let isLinux = content == "Linux Filesystem" || content == "Linux"
                if (isMountedExt || isLinux || isUserImage) && seen.insert(whole).inserted {
                    candidates.append((whole, content, whole))
                }
            }
        }

        // Also include any mounted ext4 device not already caught
        for (dev, vol) in mounts where vol.ext && seen.insert(dev).inserted {
            let whole = dev.components(separatedBy: "s").first ?? dev
            candidates.append((dev, "Linux Filesystem", whole))
        }

        var targets: [DiskTarget] = []
        for item in candidates {
            guard let di = try? info(item.disk) else { continue }
            let size = di["Size"] as? Int64 ?? 0
            let isInternal = di["Internal"] as? Bool ?? false
            let bus = di["BusProtocol"] as? String ?? ""
            let isVirtual = (di["VirtualOrPhysical"] as? String == "Virtual") || bus == "Disk Image" || images[item.disk] != nil
            let uuid = di["DiskUUID"] as? String
            let parentWhole = di["ParentWholeDisk"] as? String ?? item.whole
            let imgPath = images[item.disk] ?? images[parentWhole]
            let mountVol = mounts[item.disk]
            let cacheKey = uuid ?? imgPath ?? item.disk

            var meta = cachedMeta(for: cacheKey)
            if isUserReadable(item.disk), let head = readHeaderUnprivileged(item.disk) {
                if let probed = Header.probe(head) {
                    meta = probed
                    saveMeta(probed, for: cacheKey)
                } else if isVirtual && mountVol == nil && item.content.isEmpty {
                    // Skip unrelated mounted macOS DMG/disk images that are not ext2/3/4
                    continue
                }
            }

            let target = DiskTarget(
                id: cacheKey,
                disk: item.disk,
                wholeDisk: parentWhole,
                diskUUID: uuid,
                size: size,
                isInternal: isInternal,
                isVirtual: isVirtual,
                busProtocol: bus,
                content: item.content.isEmpty ? (meta?.fsType ?? "Linux Filesystem") : item.content,
                imagePath: imgPath,
                volume: mountVol,
                meta: meta
            )
            targets.append(target)
        }

        if !lvmCandidates.isEmpty {
            let sortedPVs = lvmCandidates.sorted { $0.disk < $1.disk }
            let uuidDigest = Data(sortedPVs.map { $0.uuid }.sorted().joined(separator: "|").utf8).digest
            let lvmID = "lvm-\(uuidDigest.prefix(16))"
            let totalPVSize = sortedPVs.reduce(Int64(0)) { $0 + $1.size }
            let cached = lvmManager.cachedMeta(for: lvmID)
            let activeSession = lvmManager.activeSession(for: lvmID)
            let activeVol = lvmManager.activeVolume(for: lvmID)

            let lvmTarget = DiskTarget(
                id: lvmID,
                disk: "LVM (\(sortedPVs.count) PV)",
                wholeDisk: sortedPVs[0].disk,
                diskUUID: nil,
                size: activeSession?.lvSize ?? cached?.lvSize ?? totalPVSize,
                isInternal: true,
                isVirtual: false,
                busProtocol: "LVM2",
                content: "Linux LVM",
                imagePath: nil,
                volume: activeVol,
                meta: activeSession?.extMeta ?? cached?.extMeta,
                lvmPVs: sortedPVs.map { $0.disk },
                lvmVGName: activeSession?.vgName ?? cached?.vgName,
                lvmLVName: activeSession?.lvName ?? cached?.lvName
            )
            targets.append(lvmTarget)
        }

        // Sort: mounted first, then ext4/unknown over known non-ext, then disk images/external, then larger size
        targets.sort { a, b in
            if (a.volume != nil) != (b.volume != nil) { return a.volume != nil }
            if a.isKnownNonExt != b.isKnownNonExt { return !a.isKnownNonExt }
            if a.isVirtual != b.isVirtual { return a.isVirtual }
            if a.isInternal != b.isInternal { return !a.isInternal }
            return a.size > b.size
        }
        return targets
    }

    func checkCLI() throws {
        guard fm.fileExists(atPath: cli) else {
            throw Problem("未找到随附的 ext4 命令行工具，请确认应用完整。")
        }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: cli))
        try require(bytes.digest == cliHash, "随附的 ext4 工具版本或校验值不符。")
    }

    func checkDriver() throws {
        try checkCLI()
        let bin = driver.appendingPathComponent("Contents/Extensions/Ext4FS.appex/Contents/MacOS/Ext4FS")
        guard fm.fileExists(atPath: bin.path) else {
            throw Problem("未找到随附的 Ext4.app 驱动组件，请确认应用完整。")
        }
        try require(try Data(contentsOf: bin).digest == moduleHash, "驱动校验值不符。")
        try run("/usr/bin/codesign", [
            "--verify", "--deep", "--strict",
            "-R=anchor apple generic and certificate leaf[subject.OU] = \"MB5789APU7\"",
            driver.path
        ])
    }

    func registerBundledDriverIfNeeded() {
        let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        if fm.fileExists(atPath: lsregister), fm.fileExists(atPath: driver.path) {
            _ = try? run(lsregister, ["-f", driver.path])
        }
    }

    // On macOS 26 (Tahoe) FSClient list may omit an installed third-party module.
    // pluginkit verifies registration; a scratch mount verifies activation.
    func registered() throws -> Bool {
        let lines = try run("/usr/bin/pluginkit", ["-m", "-v", "-p", "com.apple.fskit.fsmodule"])
        var accepted = false
        for row in lines.components(separatedBy: "\n") {
            let fields = row.components(separatedBy: "\t")
            guard fields.count >= 4, let file = fields.last else { continue }
            let location = URL(fileURLWithPath: file)
            if fields[0].contains(id + "(") {
                let exe = location.appendingPathComponent("Contents/MacOS/Ext4FS")
                if fm.fileExists(atPath: exe.path) {
                    try require(try Data(contentsOf: exe).digest == moduleHash, "登记的 ext4 驱动版本与本工具不一致。")
                    accepted = true
                }
            } else if !file.hasPrefix("/System/") {
                let pl = NSDictionary(contentsOf: location.appendingPathComponent("Contents/Info.plist"))
                if let a = pl?["EXAppExtensionAttributes"] as? [String: Any],
                   (a["FSShortName"] as? String)?.lowercased() == "ext4" {
                    throw Problem("发现另一个同名 ext4 文件系统扩展，请先在系统设置中关闭冲突扩展。")
                }
            }
        }
        return accepted
    }

    func isEnabledInFSKitSettings() -> Bool {
        let plistURL = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.fskit.settings/enabledModules.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String] else {
            return true // If file is unreadable/absent, don't false-negative; rely on pluginkit + mount test
        }
        return list.contains(id)
    }

    func ready() throws {
        try checkDriver()
        if try !registered() {
            registerBundledDriverIfNeeded()
        }
        try require(try registered(), "请先在系统设置中启用 Ext4 File System 扩展。")
        try require(isEnabledInFSKitSettings(), "Ext4 File System 尚未启用。请在“系统设置 → 通用 → 登录项与扩展 → 按类别 → 文件系统扩展”中打开。")
    }

    func status() throws -> String {
        let targets = try discoverTargets()
        try checkDriver()
        let isReg = try registered()
        if targets.isEmpty {
            return "未检测到 Linux / ext4 分区\n" + (isReg ? "驱动已注册，可挂载镜像或连接外置 ext4 磁盘。" : "请启用 Ext4 File System。")
        }
        let lines = targets.map { t -> String in
            let state: String
            if let v = t.volume {
                state = "已\(v.writable ? "读写" : "只读")挂载 · \(v.path)"
            } else if let m = t.meta, !m.isExt {
                state = "\(m.fsType)（不支持）"
            } else {
                state = "未挂载"
            }
            if t.isLVM {
                return "Linux LVM（\(t.lvmPVs.count) 个物理卷 · \(t.sizeText)）· \(state)"
            }
            return "\(t.disk)（\(t.sizeText) · \(t.locationLabel)）· \(state)"
        }
        let footer = isReg ? "驱动已注册，可在临时镜像上验证读写。" : "请启用 Ext4 File System。"
        return lines.joined(separator: "\n") + "\n" + footer
    }

    func checked(_ d: String, _ point: URL, _ rw: Bool) throws {
        guard let v = try mounted(d), v.ext,
              (v.path == point.path || (point.path.hasPrefix("/var/") && v.path == "/private" + point.path)) else {
            throw Problem("系统挂载表未显示预期的 ext4 本地卷。")
        }
        try require(v.writable == rw, "实际挂载模式与请求不符，已安全中止。")
    }

    func options(_ rw: Bool) -> String {
        (rw ? "" : "rdonly,") + "noowners,nodev,nosuid"
    }

    // Test only the bundled filesystem fixture, copied into a new private directory.
    func test(keep: Bool = false, progress: (Double, String) -> Void = { _, _ in }) throws -> String {
        progress(0.06, "正在核验驱动签名")
        try ready()
        try require(try Data(contentsOf: sample).digest == sampleHash, "测试镜像校验失败。")
        let dir = fm.temporaryDirectory.appendingPathComponent("Ext4RW-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let img = dir.appendingPathComponent("test.img"), mp = dir.appendingPathComponent("vol")
        try fm.createDirectory(at: mp, withIntermediateDirectories: false)
        var attached: String?
        var didMount = false
        defer {
            if let d = attached {
                if didMount { _ = try? run("/sbin/umount", [mp.path]) }
                if (try? run("/usr/bin/hdiutil", ["detach", "/dev/" + d])) != nil { attached = nil }
            }
            if attached == nil {
                _ = rmdir(mp.path)
                if !keep { _ = unlink(img.path); _ = rmdir(dir.path) }
            }
        }
        progress(0.15, "正在准备临时镜像")
        try run("/usr/bin/gzip", ["-dc", sample.path], to: img)
        let file = try FileHandle(forReadingFrom: img)
        let head = try file.read(upToCount: 4096) ?? Data()
        try file.close()
        try require(try Header(head).size == 134_217_728, "镜像容量不符。")
        let a = try plist("/usr/bin/hdiutil", [
            "attach", "-nomount", "-noautoopen", "-readwrite",
            "-imagekey", "diskimage-class=CRawDiskImage", "-plist", img.path
        ])
        guard let entries = a["system-entities"] as? [[String: Any]],
              entries.count == 1,
              let dev = entries[0]["dev-entry"] as? String,
              dev.range(of: "^/dev/disk[0-9]+$", options: .regularExpression) != nil else {
            throw Problem("无法确定测试设备。")
        }
        let d = String(dev.dropFirst(5))
        attached = d
        let di = try info(d)
        try require(
            di["BusProtocol"] as? String == "Disk Image" &&
            di["VirtualOrPhysical"] as? String == "Virtual" &&
            di["Size"] as? Int64 == 134_217_728 &&
            di["DeviceNode"] as? String == dev,
            "自检只允许挂载 128 MiB 虚拟磁盘。"
        )
        progress(0.30, "正在创建测试数据")
        let bytes = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0 * 19 + 7) })
        var content = Data()
        for _ in 0..<128 { content.append(bytes) }
        let source = mp.appendingPathComponent("读我.txt")
        let result = mp.appendingPathComponent("中文读写验证.bin")
        let tmp = mp.appendingPathComponent("partial.tmp")
        for rw in [true, false] {
            progress(rw ? 0.40 : 0.73, rw ? "正在验证目录和中文文件名" : "正在只读重挂并比对内容")
            try run("/sbin/mount", ["-F", "-t", "ext4", "-o", options(rw), d, mp.path])
            didMount = true
            try checked(d, mp, rw)
            let names = try fm.contentsOfDirectory(atPath: mp.appendingPathComponent("index").path)
            try require(names.filter { $0.hasSuffix(".txt") }.count == 1024, "索引目录枚举不完整。")
            try require(try String(contentsOf: source, encoding: .utf8) == "ext4 / Intel Mac / 读写验证\n", "中文文件读取不符。")
            if rw {
                progress(0.55, "正在验证写入、改名和删除")
                try content.write(to: tmp, options: .withoutOverwriting)
                let handle = try FileHandle(forWritingTo: tmp)
                try handle.synchronize()
                try handle.close()
                try fm.moveItem(at: tmp, to: result)
                let sub = mp.appendingPathComponent("临时目录")
                try fm.createDirectory(at: sub, withIntermediateDirectories: false)
                let tempFile = sub.appendingPathComponent("temp")
                try Data("delete me".utf8).write(to: tempFile, options: .withoutOverwriting)
                try fm.removeItem(at: tempFile)
                try fm.removeItem(at: sub)
            }
            try require(try Data(contentsOf: result).digest == content.digest, "写入数据回读不一致。")
            try run("/sbin/umount", [mp.path])
            didMount = false
        }
        try run("/usr/bin/hdiutil", ["detach", dev])
        attached = nil
        progress(0.94, "正在检查文件系统一致性")
        try run(cli, ["check", "-n", img.path])
        let note = keep ? "\n" + img.path : ""
        return "镜像自检通过 · 1,024 个目录项\n8 MiB 写入、改名、删除临时文件、只读重挂及内容校验通过。" + note
    }
}

extension Engine {
    func authorize(_ shell: String, _ message: String) throws -> String {
        let escapedCmd = shell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let escapedMsg = appleScriptEscape(message)
        let script = "do shell script \"\(escapedCmd)\" with prompt \"\(escapedMsg)\" with administrator privileges"
        return try run("/usr/bin/osascript", ["-e", script])
    }

    func identityGuard(for target: DiskTarget) -> String {
        var lines = ["set -eu"]
        if let uuid = target.diskUUID, !uuid.isEmpty {
            lines.append("test \"$(/usr/sbin/diskutil info -plist \(shellQuote(uuid)) | /usr/bin/plutil -extract DeviceIdentifier raw -)\" = \(shellQuote(target.disk))")
        }
        lines.append("test \"$(/usr/sbin/diskutil info -plist \(shellQuote(target.disk)) | /usr/bin/plutil -extract Size raw -)\" = '\(target.size)'")
        return lines.joined(separator: "\n")
    }

    // Validate 4 KiB header from stdin (used as unprivileged filter inside single-auth mount)
    static func validateHeaderCLI(args: [String]) -> Int32 {
        let rw = args.contains("--rw")
        var expectedSize: Int64 = 0
        if let idx = args.firstIndex(of: "--expected-size"), idx + 1 < args.count {
            expectedSize = Int64(args[idx + 1]) ?? 0
        }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        do {
            let header = try Header(data, validateState: true, forReadWrite: rw)
            if expectedSize > 0 {
                let tolerance: UInt64 = 64 * 1024 * 1024 // allow minor GPT/fs slack
                let exp = UInt64(expectedSize)
                try require(header.size > 0 && header.size <= exp + tolerance, "文件系统大小超出目标分区容量，已停止挂载。")
            }
            print(header.suggestedMountName(fallbackSize: expectedSize > 0 ? expectedSize : Int64(header.size)))
            return 0
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            return 1
        }
    }

    func mountTarget(
        _ target: DiskTarget,
        readWrite: Bool,
        runSelfTest: Bool,
        progress: (Double, String) -> Void = { _, _ in }
    ) throws -> String {
        if target.isLVM {
            if runSelfTest {
                _ = try test(progress: { p, s in progress(0.40 * p, s) })
            } else {
                progress(0.10, "正在核验驱动状态")
                try ready()
            }
            return try lvmManager.mountLVM(target: target, readWrite: readWrite, engine: self, progress: progress)
        }

        try require(try mounted(target.disk) == nil, "目标已经挂载。如需切换模式，请先安全卸载。")

        if runSelfTest {
            _ = try test(progress: { p, s in progress(0.62 * p, s) })
        } else {
            progress(0.15, "正在核验驱动状态")
            try ready()
        }

        // Raw unpartitioned virtual disk image (diskN with no partition slice) -> direct unprivileged mount -F
        if target.isVirtual && target.disk == target.wholeDisk && isUserReadable(target.disk) {
            return try mountUserOwnedRawImage(target, readWrite: readWrite, progress: progress)
        }

        // Physical partitions (internal/external) and GPT-partitioned disk images ->
        // Mount via Disk Arbitration (`ext4 mount`) in the console user's session.
        // Running `mount -F` as root fails on macOS 26 with "Unable to invoke task"
        // because third-party FSKit modules are enabled per-user in fskit_agent.
        return try mountViaDiskArbitration(target, readWrite: readWrite, progress: progress)
    }

    private func mountViaDiskArbitration(
        _ target: DiskTarget,
        readWrite: Bool,
        progress: (Double, String) -> Void
    ) throws -> String {
        progress(0.72, "正在通过系统 Disk Arbitration 挂载")
        try checkCLI()

        // If device is readable without root (e.g. GPT disk image), pre-validate header for crisp error messages
        if isUserReadable(target.disk), let head = readHeaderUnprivileged(target.disk) {
            let header = try Header(head, validateState: true, forReadWrite: readWrite)
            saveMeta(header.meta, for: target.id)
        }

        var args = ["mount"]
        if !readWrite { args.append("-r") }
        args.append(target.disk)

        do {
            _ = try run(cli, args)
        } catch {
            let msg = error.localizedDescription
            if msg.contains("0xf8da000c") || msg.lowercased().contains("unsupported") {
                if !isEnabledInFSKitSettings() {
                    throw Problem("Ext4 File System 尚未启用。请在“系统设置 → 通用 → 登录项与扩展 → 按类别 → 文件系统扩展”中开启后重试。")
                }
                throw Problem("系统 FSKit 未能识别该分区为可挂载的 ext2/ext3/ext4（常见原因：该分区实际为 XFS / Btrfs 等其他格式，或文件系统存在未修复错误）。")
            }
            if msg.contains("0xf8da0008") || msg.contains("0xf8da0009") {
                throw Problem("当前 macOS 账户没有挂载内置卷的权限（需要管理员账户），或系统拒绝了挂载请求。\n\n\(msg)")
            }
            throw error
        }

        progress(0.92, "正在核对系统挂载表")
        guard let v = try mounted(target.disk), v.ext else {
            throw Problem("挂载命令已返回，但系统挂载表未显示该 ext4 卷，请刷新状态检查。")
        }
        if !readWrite && v.writable {
            _ = try? unmountTarget(target, force: false)
            throw Problem("实际挂载模式为读写，与请求的只读模式不符，已自动卸载。")
        }
        return v.path
    }

    private func mountUserOwnedRawImage(
        _ target: DiskTarget,
        readWrite: Bool,
        progress: (Double, String) -> Void
    ) throws -> String {
        progress(0.70, "正在核验镜像超级块")
        guard let head = readHeaderUnprivileged(target.disk) else {
            throw Problem("无法读取镜像设备头。")
        }
        let header = try Header(head, validateState: true, forReadWrite: readWrite)
        saveMeta(header.meta, for: target.id)

        let baseName = header.suggestedMountName(fallbackSize: target.size)
        let mountRoot = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Ext4Console/Mounts", isDirectory: true)
        try fm.createDirectory(at: mountRoot, withIntermediateDirectories: true)

        var point = mountRoot.appendingPathComponent(baseName)
        var suffix = 2
        while fm.fileExists(atPath: point.path) {
            if (try? fm.contentsOfDirectory(atPath: point.path).isEmpty) == true {
                break
            }
            point = mountRoot.appendingPathComponent("\(baseName)-\(suffix)")
            suffix += 1
        }
        try fm.createDirectory(at: point, withIntermediateDirectories: true)

        progress(0.86, "正在通过 FSKit 挂载镜像")
        do {
            try run("/sbin/mount", ["-F", "-t", "ext4", "-o", options(readWrite), target.disk, point.path])
        } catch {
            Thread.sleep(forTimeInterval: 1.5)
            do {
                try run("/sbin/mount", ["-F", "-t", "ext4", "-o", options(readWrite), target.disk, point.path])
            } catch {
                _ = rmdir(point.path)
                throw error
            }
        }

        do {
            try checked(target.disk, point, readWrite)
        } catch {
            _ = try? run("/sbin/umount", [point.path])
            _ = rmdir(point.path)
            throw error
        }
        return point.path
    }

    func occupyingProcesses(at mountPath: String) -> [String] {
        guard let out = try? run("/usr/sbin/lsof", ["-F", "pc", "+f", "--", mountPath]) else {
            return []
        }
        var items: [String] = []
        var seen = Set<String>()
        var currentPid = ""
        for line in out.components(separatedBy: "\n") {
            if line.hasPrefix("p") {
                currentPid = String(line.dropFirst())
            } else if line.hasPrefix("c") {
                let cmd = String(line.dropFirst())
                let label = "\(cmd) (PID \(currentPid))"
                if !cmd.isEmpty && seen.insert(label).inserted {
                    items.append(label)
                }
            }
        }
        return Array(items.prefix(8))
    }

    func unmountTarget(_ target: DiskTarget, force: Bool = false) throws -> String {
        if target.isLVM {
            return try lvmManager.unmountLVM(targetID: target.id, engine: self, force: force)
        }
        guard let volume = try mounted(target.disk) else {
            if target.isVirtual {
                _ = try? run("/usr/bin/hdiutil", ["detach", "/dev/\(target.wholeDisk)"])
            }
            return "\(target.disk) 未挂载。"
        }

        let cleanPath = volume.path

        // 1. Raw unpartitioned user-owned virtual disk image -> unmount + detach without sudo
        if target.isVirtual && target.disk == target.wholeDisk && isUserReadable(target.disk) {
            let args = force ? ["-f", cleanPath] : [cleanPath]
            do {
                _ = try run("/sbin/umount", args)
            } catch {
                let procs = occupyingProcesses(at: cleanPath)
                if !procs.isEmpty || error.localizedDescription.lowercased().contains("busy") {
                    throw Problem("卷仍在使用中，请关闭占用进程后再试。", busyProcesses: procs)
                }
                throw error
            }
            _ = rmdir(cleanPath)
            _ = try? run("/usr/bin/hdiutil", ["detach", "/dev/\(target.wholeDisk)"])
            return "\(target.displayName) · 已安全卸载并弹出镜像"
        }

        // 2. Physical disks and GPT-partitioned virtual images -> Disk Arbitration unmount via bundled `ext4 unmount`
        if (try? checkCLI()) != nil {
            let daArgs = force ? ["unmount", "-f", target.disk] : ["unmount", target.disk]
            do {
                _ = try run(cli, daArgs)
                if try mounted(target.disk) == nil {
                    if target.isVirtual {
                        _ = try? run("/usr/bin/hdiutil", ["detach", "/dev/\(target.wholeDisk)"])
                        return "\(target.displayName) · 已安全卸载并弹出镜像"
                    }
                    return "\(target.disk) · 已安全卸载"
                }
            } catch {
                let msg = error.localizedDescription.lowercased()
                if msg.contains("0xf8da0002") || msg.contains("busy") || error.localizedDescription.contains("资源忙") {
                    let procs = occupyingProcesses(at: cleanPath)
                    throw Problem("卷仍在使用中，请关闭占用进程后再试。", busyProcesses: procs)
                }
                // Non-busy error (e.g. legacy root-mounted volume): fall through to privileged unmount
            }
        }

        // 3. Privileged unmount (for root-mounted internal partitions)
        let forceFlag = force ? "-f " : ""
        let rmDirLine = cleanPath.hasPrefix("/Volumes/") && cleanPath != "/Volumes/"
            ? "/bin/rmdir \(shellQuote(cleanPath)) 2>/dev/null || true"
            : ""
        let shell = """
        \(identityGuard(for: target))
        /sbin/umount \(forceFlag)\(shellQuote(cleanPath))
        \(rmDirLine)
        """
        do {
            _ = try authorize(shell, force
                ? "强制卸载 \(target.disk) 的 ext4 卷（未保存的数据可能丢失）。"
                : "安全卸载 \(target.disk) 的 ext4 卷。不会强制移除正在使用的卷。")
        } catch {
            let msg = error.localizedDescription
            if msg.lowercased().contains("busy") || msg.contains("资源忙") {
                let procs = occupyingProcesses(at: cleanPath)
                throw Problem("卷仍在使用中，请关闭占用进程后再试。", busyProcesses: procs)
            }
            throw error
        }

        if try mounted(target.disk) != nil {
            let procs = occupyingProcesses(at: cleanPath)
            throw Problem("卷仍在使用中，请关闭占用进程后再试。", busyProcesses: procs)
        }
        return "\(target.disk) · 已安全卸载"
    }

    func checkFilesystem(_ target: DiskTarget, progress: (Double, String) -> Void = { _, _ in }) throws -> String {
        progress(0.10, "正在校验检查工具签名")
        try checkCLI()
        try require(try mounted(target.disk) == nil, "请先安全卸载该分区，再执行只读一致性检查。")

        let rawDev = "/dev/r\(target.disk)"
        if target.isVirtual && isUserReadable(target.disk) {
            progress(0.40, "正在执行只读一致性检查（不修改数据）")
            let output = try run(cli, ["check", "-n", rawDev])
            progress(1.0, "检查完成")
            return output.isEmpty ? "文件系统状态正常（只读检查未发现错误）。" : output
        }

        progress(0.35, "等待授权执行只读一致性检查")
        let shell = """
        \(identityGuard(for: target))
        \(shellQuote(cli)) check -n \(shellQuote(rawDev)) 2>&1
        """
        let output = try authorize(shell, "对 \(target.disk)（\(target.sizeText)）执行只读一致性检查（ext4 check -n，不会写入数据）。")
        progress(1.0, "检查完成")
        return output.isEmpty ? "文件系统状态正常（只读检查未发现错误）。" : output
    }

    func attachImage(_ url: URL) throws -> String {
        guard fm.fileExists(atPath: url.path) else {
            throw Problem("镜像文件不存在。")
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        try require(fileSize >= 65536, "文件过小，不是有效的 ext 磁盘镜像。")

        let isWritable = fm.isWritableFile(atPath: url.path)
        let args = [
            "attach", "-nomount", "-noautoopen",
            isWritable ? "-readwrite" : "-readonly",
            "-imagekey", "diskimage-class=CRawDiskImage",
            "-plist", url.path
        ]
        let pl = try plist("/usr/bin/hdiutil", args)
        guard let entities = pl["system-entities"] as? [[String: Any]], !entities.isEmpty else {
            throw Problem("无法接入该磁盘镜像。")
        }

        // Find either a Linux partition or a raw whole-disk ext4 image
        let wholeDev = entities.first { ($0["dev-entry"] as? String)?.range(of: "^/dev/disk[0-9]+$", options: .regularExpression) != nil }?["dev-entry"] as? String
        var matchedDisk: String?

        for ent in entities {
            guard let dev = ent["dev-entry"] as? String, dev.hasPrefix("/dev/") else { continue }
            let bsd = String(dev.dropFirst(5))
            if let head = readHeaderUnprivileged(bsd), let probed = Header.probe(head), probed.isExt {
                saveMeta(probed, for: url.path)
                matchedDisk = bsd
                break
            }
        }

        if let found = matchedDisk {
            return found
        }

        if let w = wholeDev {
            _ = try? run("/usr/bin/hdiutil", ["detach", w])
        }
        throw Problem("未在该镜像中识别到有效的 ext2/ext3/ext4 文件系统。")
    }

    func detachImage(_ target: DiskTarget) throws {
        try require(target.isVirtual, "仅支持弹出虚拟磁盘镜像。")
        if target.volume != nil {
            _ = try unmountTarget(target, force: false)
        } else {
            _ = try run("/usr/bin/hdiutil", ["detach", "/dev/\(target.wholeDisk)"])
        }
    }

    // Privileged one-shot helper invoked via --lvm-open-pvs [--rw] <sockPath> <disk> <diskUUID> <size> ...
    // Re-verifies each partition's identity after authorization, opens it O_RDONLY
    // (or O_RDWR with --rw), and sends the FDs over SCM_RIGHTS.
    static func lvmOpenPVsCLI(args: [String]) -> Int32 {
        var remaining = args
        let readWrite = remaining.first == "--rw"
        if readWrite { remaining.removeFirst() }
        guard remaining.count >= 4, (remaining.count - 1) % 3 == 0 else {
            fputs("usage: --lvm-open-pvs [--rw] <sockPath> <disk> <diskUUID> <size> ...\n", stderr)
            return 2
        }
        let sockPath = remaining[0]
        let count = (remaining.count - 1) / 3
        let eng = Engine(Bundle.main.bundleURL.deletingLastPathComponent())
        var fds: [Int32] = []
        defer {
            for fd in fds where fd >= 0 { Darwin.close(fd) }
        }

        for i in 0..<count {
            let disk = remaining[1 + i * 3]
            let expectedUUID = remaining[2 + i * 3]
            let expectedSize = Int64(remaining[3 + i * 3]) ?? -1
            guard disk.range(of: "^disk[0-9]+s[0-9]+$", options: .regularExpression) != nil else {
                fputs("无效的分区标识：\(disk)\n", stderr)
                return 1
            }
            guard let di = try? eng.info(disk),
                  di["Content"] as? String == "Linux LVM",
                  (try? eng.mounted(disk)) == nil,
                  let actualSize = di["Size"] as? Int64, actualSize == expectedSize,
                  ((di["DiskUUID"] as? String) ?? disk) == expectedUUID else {
                fputs("分区 \(disk) 的身份、容量或挂载状态自授权以来已变化，已停止。\n", stderr)
                return 1
            }
            let devPath = "/dev/\(disk)"
            let openFlags = (readWrite ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC
            let fd = Darwin.open(devPath, openFlags)
            guard fd >= 0 else {
                fputs("无法打开 \(devPath)（errno=\(errno)）。\n", stderr)
                return 1
            }
            let valid = devPath.withCString { cPath in
                readWrite ? scm_verify_rw_blk(fd, cPath) == 1 : scm_verify_readonly_blk(fd, cPath) == 1
            }
            guard valid else {
                Darwin.close(fd)
                fputs("块设备模式校验失败：\(devPath)\n", stderr)
                return 1
            }
            fds.append(fd)
        }

        let rc = sockPath.withCString { sp in
            fds.withUnsafeBufferPointer { buf in
                scm_send_fds(sp, buf.baseAddress, Int32(buf.count))
            }
        }
        if rc != 0 {
            fputs("发送 LVM 只读句柄失败。\n", stderr)
            return 1
        }
        return 0
    }

    // Unprivileged diagnostic: --lvm-probe <pv-file> ...
    // Runs the real LVM2 metadata parser (label CRC, MDA CRC, segment map and
    // ext4 header check) on plain PV image files, without opening any device.
    static func lvmProbeCLI(args: [String]) -> Int32 {
        guard !args.isEmpty else {
            fputs("usage: --lvm-probe <pv-file> [<pv-file> ...]\n", stderr)
            return 2
        }
        var fds: [Int32] = []
        defer { for fd in fds { Darwin.close(fd) } }
        var entries: [(disk: String, fd: Int32, size: Int64)] = []
        for path in args {
            let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else {
                fputs("无法打开 \(path)（errno=\(errno)）。\n", stderr)
                return 1
            }
            fds.append(fd)
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_size > 0 else {
                fputs("无法取得 \(path) 的大小。\n", stderr)
                return 1
            }
            entries.append((disk: (path as NSString).lastPathComponent, fd: fd, size: Int64(st.st_size)))
        }
        do {
            let lvs = try LVMParser.parse(pvEntries: entries, forReadWrite: false)
            for lv in lvs {
                print("\(lv.vgName)/\(lv.lvName)\t\(lv.size) bytes\t\(lv.spans.count) span(s)\t\(lv.extMeta.fsType)\t\(lv.extMeta.volumeName)\tclean=\(lv.extMeta.clean)")
            }
            print("OK: \(lvs.count) ext4 LV(s) from \(args.count) PV file(s)")
            return 0
        } catch {
            fputs("LVM 元数据探测失败：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
