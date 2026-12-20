import Foundation
import Darwin

struct LVMProbeMeta: Codable, Equatable {
    var vgName: String
    var lvName: String
    var lvSize: Int64
    var pvCount: Int
    var extMeta: ProbedMeta
}

struct LVMSpan {
    let disk: String
    let fd: Int32
    let baseOffset: Int64
    let length: Int64
}

struct LVMLogicalVolume {
    let vgName: String
    let lvName: String
    let size: Int64
    let spans: [LVMSpan]
    let extMeta: ProbedMeta
}

final class LVMDisk {
    let spans: [LVMSpan]
    let totalSize: Int64

    init(spans: [LVMSpan]) {
        self.spans = spans
        self.totalSize = spans.reduce(0) { $0 + $1.length }
    }

    static func preadExact(fd: Int32, offset: Int64, count: Int) throws -> Data {
        guard offset >= 0 && count > 0 else {
            throw Problem("LVM 读取参数超出范围。")
        }
        let alignedStart = (offset / 512) * 512
        let skip = Int(offset - alignedStart)
        let alignedLen = ((skip + count + 511) / 512) * 512
        var buf = Data(count: alignedLen)
        let bytesRead: Int = buf.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return -1 }
            var total = 0
            while total < alignedLen {
                let n = Darwin.pread(fd, ptr.advanced(by: total), alignedLen - total, alignedStart + Int64(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if n == 0 { break }
                total += n
            }
            return total
        }
        guard bytesRead >= skip + count else {
            throw Problem("LVM 块设备读取不完整（offset=\(offset), count=\(count)）。")
        }
        return buf.subdata(in: skip..<(skip + count))
    }

    func read(offset: Int64, count: Int) throws -> Data {
        guard offset >= 0 && count > 0 && offset + Int64(count) <= totalSize else {
            throw Problem("LVM 逻辑卷读取越界。")
        }
        let end = offset + Int64(count)
        var out = Data()
        out.reserveCapacity(count)
        var logical: Int64 = 0
        for span in spans {
            let left = max(offset, logical)
            let right = min(end, logical + span.length)
            if left < right {
                let physPos = span.baseOffset + (left - logical)
                let len = Int(right - left)
                let chunk = try Self.preadExact(fd: span.fd, offset: physPos, count: len)
                out.append(chunk)
            }
            logical += span.length
            if logical >= end { break }
        }
        guard out.count == count else {
            throw Problem("LVM 逻辑卷分片拼装不完整。")
        }
        return out
    }
}

// MARK: - LVM2 Metadata Parser

enum LVMValue: Equatable {
    case string(String)
    case int(Int64)
    case array([LVMValue])
    case dict([String: LVMValue])

    var asString: String? {
        if case .string(let s) = self { return s }
        return nil
    }
    var asInt: Int64? {
        if case .int(let i) = self { return i }
        return nil
    }
    var asArray: [LVMValue]? {
        if case .array(let a) = self { return a }
        return nil
    }
    var asDict: [String: LVMValue]? {
        if case .dict(let d) = self { return d }
        return nil
    }
}

enum LVMParser {
    private static func le32(_ data: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(data[offset + $1]) << ($1 * 8) }
    }

    private static func le64(_ data: Data, _ offset: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 | UInt64(data[offset + $1]) << ($1 * 8) }
    }

    private static func lvmCRC(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return scm_lvm_crc32(ptr, data.count)
        }
    }

    private static func tokenize(_ text: String) throws -> [String] {
        var tokens: [String] = []
        let chars = Array(text.unicodeScalars)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.properties.isWhitespace {
                i += 1
                continue
            }
            if c == "#" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "{" || c == "}" || c == "=" || c == "[" || c == "]" || c == "," {
                tokens.append(String(c))
                i += 1
                continue
            }
            if c == "\"" {
                var s = "\""
                i += 1
                while i < chars.count {
                    let ch = chars[i]
                    if ch == "\\" && i + 1 < chars.count {
                        s.unicodeScalars.append(ch)
                        i += 1
                        s.unicodeScalars.append(chars[i])
                        i += 1
                    } else if ch == "\"" {
                        s.unicodeScalars.append(ch)
                        i += 1
                        break
                    } else {
                        s.unicodeScalars.append(ch)
                        i += 1
                    }
                }
                tokens.append(s)
                continue
            }
            var word = ""
            while i < chars.count {
                let ch = chars[i]
                if ch.properties.isWhitespace || ch == "#" || ch == "{" || ch == "}" || ch == "=" || ch == "[" || ch == "]" || ch == "," || ch == "\"" {
                    break
                }
                word.unicodeScalars.append(ch)
                i += 1
            }
            tokens.append(word)
        }
        return tokens
    }

    static func parseMetadataText(_ text: String) throws -> [String: LVMValue] {
        let tokens = try tokenize(text)
        var idx = 0

        func parseAtom() throws -> LVMValue {
            guard idx < tokens.count else { throw Problem("LVM2 元数据意外结束。") }
            let tok = tokens[idx]
            idx += 1
            if tok.hasPrefix("\"") && tok.hasSuffix("\"") && tok.count >= 2 {
                return .string(String(tok.dropFirst().dropLast()))
            }
            if tok == "[" {
                var arr: [LVMValue] = []
                while idx < tokens.count {
                    if tokens[idx] == "]" {
                        idx += 1
                        return .array(arr)
                    }
                    if tokens[idx] == "," {
                        idx += 1
                        continue
                    }
                    arr.append(try parseAtom())
                }
                throw Problem("LVM2 元数据数组未闭合。")
            }
            if let num = Int64(tok) {
                return .int(num)
            }
            return .string(tok)
        }

        func parseGroup(depth: Int) throws -> [String: LVMValue] {
            guard depth < 20 else { throw Problem("LVM2 元数据嵌套过深。") }
            var dict: [String: LVMValue] = [:]
            while idx < tokens.count {
                let key = tokens[idx]
                idx += 1
                if key == "}" {
                    guard depth > 0 else { throw Problem("LVM2 元数据出现多余的 '}'。") }
                    return dict
                }
                guard idx < tokens.count else { throw Problem("LVM2 元数据缺少运算符。") }
                let op = tokens[idx]
                idx += 1
                guard op == "{" || op == "=" else { throw Problem("LVM2 元数据运算符无效：\(op)") }
                guard dict[key] == nil else { throw Problem("LVM2 元数据键重复：\(key)") }
                if op == "{" {
                    dict[key] = .dict(try parseGroup(depth: depth + 1))
                } else {
                    dict[key] = try parseAtom()
                }
            }
            guard depth == 0 else { throw Problem("LVM2 元数据分组未闭合。") }
            return dict
        }

        return try parseGroup(depth: 0)
    }

    private struct PVRecord {
        let disk: String
        let fd: Int32
        let size: Int64
        let id: String
        let dataStart: Int64
    }

    private struct VGRecord {
        let name: String
        let seqno: Int64
        let dict: [String: LVMValue]
    }

    static func parse(pvEntries: [(disk: String, fd: Int32, size: Int64)], forReadWrite: Bool = false) throws -> [LVMLogicalVolume] {
        guard !pvEntries.isEmpty else {
            throw Problem("没有可用的 LVM2 物理卷。")
        }

        var pvMap: [String: PVRecord] = [:]
        var groups: [String: [VGRecord]] = [:]

        for entry in pvEntries {
            let prefix = try LVMDisk.preadExact(fd: entry.fd, offset: 0, count: 2048)
            var matched: Data?
            for sectorStart in stride(from: 0, to: 2048, by: 512) {
                let sec = prefix.subdata(in: sectorStart..<(sectorStart + 512))
                if sec.subdata(in: 0..<8) == Data("LABELONE".utf8) &&
                   sec.subdata(in: 24..<32) == Data("LVM2 001".utf8) {
                    guard matched == nil else {
                        throw Problem("\(entry.disk) 存在多个 LVM2 标签。")
                    }
                    matched = sec
                }
            }
            guard let label = matched else {
                throw Problem("\(entry.disk) 未找到有效的 LVM2 标签。")
            }
            let expectedLabelCRC = le32(label, 16)
            let actualLabelCRC = lvmCRC(label.subdata(in: 20..<512))
            guard expectedLabelCRC == actualLabelCRC else {
                throw Problem("\(entry.disk) 的 LVM2 标签校验失败。")
            }
            let qStart = Int(le32(label, 20))
            guard qStart >= 32 && qStart <= 400 else {
                throw Problem("\(entry.disk) 的 LVM2 PV 头偏移无效。")
            }
            let pvIDData = label.subdata(in: qStart..<(qStart + 32))
            guard let pvID = String(data: pvIDData, encoding: .ascii),
                  pvID.range(of: "^[0-9a-zA-Z]{32}$", options: .regularExpression) != nil else {
                throw Problem("\(entry.disk) 的 LVM2 PV ID 无效。")
            }
            guard pvMap[pvID] == nil else {
                throw Problem("检测到重复的 LVM2 PV ID：\(pvID)")
            }

            var q = qStart + 40
            func readAreas() throws -> [(UInt64, UInt64)] {
                var result: [(UInt64, UInt64)] = []
                while q + 16 <= 512 {
                    let off = le64(label, q)
                    let len = le64(label, q + 8)
                    q += 16
                    if off == 0 { return result }
                    result.append((off, len))
                }
                throw Problem("\(entry.disk) 的 LVM2 区域表未终止。")
            }

            let dataAreas = try readAreas()
            let mdaAreas = try readAreas()
            guard dataAreas.count == 1 else {
                throw Problem("\(entry.disk) 的 LVM2 数据区数量不受支持（\(dataAreas.count)）。")
            }

            pvMap[pvID] = PVRecord(
                disk: entry.disk,
                fd: entry.fd,
                size: entry.size,
                id: pvID,
                dataStart: Int64(dataAreas[0].0)
            )

            for (rawOff, rawSize) in mdaAreas {
                let mdaOff = Int64(rawOff)
                let mdaSize = Int64(rawSize)
                guard mdaOff >= 2048 && mdaSize >= 1024 && mdaOff + mdaSize <= entry.size else {
                    throw Problem("\(entry.disk) 的 LVM2 MDA 区域越界。")
                }
                let mdaHdr = try LVMDisk.preadExact(fd: entry.fd, offset: mdaOff, count: 512)
                guard lvmCRC(mdaHdr.subdata(in: 4..<512)) == le32(mdaHdr, 0),
                      le32(mdaHdr, 20) == 1,
                      Int64(le64(mdaHdr, 24)) == mdaOff,
                      Int64(le64(mdaHdr, 32)) == mdaSize else {
                    throw Problem("\(entry.disk) 的 LVM2 MDA 头校验失败。")
                }
                let relOff = Int64(le64(mdaHdr, 40))
                let textLen = Int64(le64(mdaHdr, 48))
                let textCRC = le32(mdaHdr, 56)
                let flags = le32(mdaHdr, 60)
                if (flags & 1) != 0 || textLen == 0 { continue }
                guard relOff >= 512 && relOff < mdaSize && textLen > 0 && textLen <= min(1_048_576, mdaSize - 512) else {
                    throw Problem("\(entry.disk) 的 LVM2 元数据指针无效。")
                }
                let firstLen = min(textLen, mdaSize - relOff)
                var rawText = try LVMDisk.preadExact(fd: entry.fd, offset: mdaOff + relOff, count: Int(firstLen))
                if firstLen < textLen {
                    let wrapped = try LVMDisk.preadExact(fd: entry.fd, offset: mdaOff + 512, count: Int(textLen - firstLen))
                    rawText.append(wrapped)
                }
                guard lvmCRC(rawText) == textCRC else {
                    throw Problem("\(entry.disk) 的 LVM2 元数据 CRC32 校验失败。")
                }
                let trimmed = rawText.prefix { $0 != 0 }
                let text = String(decoding: trimmed, as: UTF8.self)
                let tree = try parseMetadataText(text)
                for (vgName, val) in tree {
                    guard let vgDict = val.asDict,
                          let pvsDict = vgDict["physical_volumes"]?.asDict,
                          let vgID = vgDict["id"]?.asString,
                          let seqno = vgDict["seqno"]?.asInt else { continue }
                    let listedIDs = pvsDict.values.compactMap { $0.asDict?["id"]?.asString?.replacingOccurrences(of: "-", with: "") }
                    guard listedIDs.contains(pvID) else {
                        throw Problem("\(entry.disk) 未在卷组 \(vgName) 的物理卷列表中。")
                    }
                    groups[vgID, default: []].append(VGRecord(name: vgName, seqno: seqno, dict: vgDict))
                }
            }
        }

        guard !groups.isEmpty else {
            throw Problem("未在 LVM2 物理卷中找到有效的卷组元数据。")
        }

        var volumes: [LVMLogicalVolume] = []
        var skippedLVs: [String] = []
        for records in groups.values {
            guard let latest = records.max(by: { $0.seqno < $1.seqno }) else { continue }
            let latestRecords = records.filter { $0.seqno == latest.seqno }
            guard latestRecords.allSatisfy({ $0.name == latest.name && $0.dict == latest.dict }) else {
                throw Problem("卷组 \(latest.name) 在不同分区上的元数据副本不一致，已停止。")
            }
            guard let extentSizeSectors = latest.dict["extent_size"]?.asInt, extentSizeSectors > 0,
                  let vgPVs = latest.dict["physical_volumes"]?.asDict,
                  let lvsDict = latest.dict["logical_volumes"]?.asDict else {
                continue
            }

            let extentBytes = extentSizeSectors * 512
            for (lvName, lvVal) in lvsDict {
                guard let lvDict = lvVal.asDict,
                      let segCount = lvDict["segment_count"]?.asInt else { continue }
                let segPairs = lvDict.compactMap { (k, v) -> (Int64, [String: LVMValue])? in
                    guard k.range(of: "^segment[0-9]+$", options: .regularExpression) != nil,
                          let d = v.asDict,
                          let startExt = d["start_extent"]?.asInt else { return nil }
                    return (startExt, d)
                }.sorted { $0.0 < $1.0 }

                guard !segPairs.isEmpty && Int64(segPairs.count) == segCount else { continue }
                var spans: [LVMSpan] = []
                var expectedStartExt: Int64 = 0
                var supported = true

                for (startExt, seg) in segPairs {
                    guard seg["type"]?.asString == "striped",
                          seg["stripe_count"]?.asInt == 1,
                          let extCount = seg["extent_count"]?.asInt, extCount > 0,
                          let stripes = seg["stripes"]?.asArray, stripes.count == 2,
                          let pvKey = stripes[0].asString,
                          let pvStartExt = stripes[1].asInt, pvStartExt >= 0,
                          let vgPV = vgPVs[pvKey]?.asDict,
                          let rawPVID = vgPV["id"]?.asString,
                          let peStartSectors = vgPV["pe_start"]?.asInt,
                          let peCount = vgPV["pe_count"]?.asInt else {
                        supported = false
                        break
                    }
                    let cleanPVID = rawPVID.replacingOccurrences(of: "-", with: "")
                    guard let rec = pvMap[cleanPVID] else {
                        supported = false
                        break
                    }
                    let peStartBytes = peStartSectors * 512
                    let byteOffset = peStartBytes + pvStartExt * extentBytes
                    let byteLen = extCount * extentBytes
                    guard startExt == expectedStartExt,
                          pvStartExt + extCount <= peCount,
                          rec.dataStart == peStartBytes,
                          byteOffset + byteLen <= rec.size else {
                        throw Problem("逻辑卷 \(lvName) 的分片范围校验失败。")
                    }
                    spans.append(LVMSpan(disk: rec.disk, fd: rec.fd, baseOffset: byteOffset, length: byteLen))
                    expectedStartExt += extCount
                }

                guard supported && !spans.isEmpty else { continue }
                let totalSize = spans.reduce(0) { $0 + $1.length }
                guard totalSize >= 4096 else { continue }

                do {
                    let tempDisk = LVMDisk(spans: spans)
                    let head = try tempDisk.read(offset: 0, count: 4096)
                    // ext4-core replays the jbd2 journal and processes orphans on a RW
                    // mount, and uses an in-memory overlay for a RO mount, so LVM volumes
                    // may be dirty here. A bad LV must not hide other valid LVs.
                    let header = try Header(head, validateState: true, forReadWrite: forReadWrite, allowDirty: true)
                    volumes.append(LVMLogicalVolume(
                        vgName: latest.name,
                        lvName: lvName,
                        size: totalSize,
                        spans: spans,
                        extMeta: header.meta
                    ))
                } catch {
                    skippedLVs.append("\(lvName): \(error.localizedDescription)")
                }
            }
        }

        guard !volumes.isEmpty else {
            let detail = skippedLVs.isEmpty ? "" : "\n" + skippedLVs.joined(separator: "\n")
            throw Problem("已在 LVM2 卷组中找到元数据，但未发现可挂载的线性 ext2/ext3/ext4 逻辑卷。\(detail)")
        }
        return volumes
    }
}

// MARK: - Active LVM Session Manager (macFUSE 5 FSKit Backend, Zero 127.0.0.1)

final class LVMSession {
    let targetID: String
    let process: Process
    let mountPath: String
    let writable: Bool
    let vgName: String
    let lvName: String
    let lvSize: Int64
    let pvDisks: [String]
    let extMeta: ProbedMeta
    let tempDir: URL
    let logURL: URL

    init(targetID: String, process: Process, mountPath: String, writable: Bool, vgName: String, lvName: String, lvSize: Int64, pvDisks: [String], extMeta: ProbedMeta, tempDir: URL, logURL: URL) {
        self.targetID = targetID
        self.process = process
        self.mountPath = mountPath
        self.writable = writable
        self.vgName = vgName
        self.lvName = lvName
        self.lvSize = lvSize
        self.pvDisks = pvDisks
        self.extMeta = extMeta
        self.tempDir = tempDir
        self.logURL = logURL
    }
}

final class LVMManager {
    private let lock = NSLock()
    private var sessions: [String: LVMSession] = [:]
    private let cacheKey = "ext4.lvmProbeMetaCache.v1"
    private var probeCache: [String: LVMProbeMeta] = [:]

    // Unix domain socket paths are limited to 104 bytes on Darwin. $TMPDIR on
    // macOS is already ~49 characters, so the old Ext4LVM-<UUID>/pvs-in.sock
    // name (105 chars) made scm_listen_unix fail before any mount could start.
    private static func makeShortSocketDirectory() throws -> URL {
        var template = Array("/tmp/Ext4LVM.XXXXXX".utf8CString)
        let path = template.withUnsafeMutableBufferPointer { buf -> String? in
            guard let base = buf.baseAddress, let made = mkdtemp(base) else { return nil }
            return String(cString: made)
        }
        guard let path else { throw Problem("无法创建临时 IPC 目录。") }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    // Stop a helper that did not exit on its own. Returns only after the process
    // is gone or after the final deadline; callers must still check isRunning.
    private func stopHelper(_ proc: Process) {
        if proc.isRunning { proc.terminate() }
        let termDeadline = Date().addingTimeInterval(4.0)
        while proc.isRunning && Date() < termDeadline { Thread.sleep(forTimeInterval: 0.1) }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            let killDeadline = Date().addingTimeInterval(3.0)
            while proc.isRunning && Date() < killDeadline { Thread.sleep(forTimeInterval: 0.1) }
        }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let decoded = try? JSONDecoder().decode([String: LVMProbeMeta].self, from: data) {
            probeCache = decoded
        }
    }

    func cachedMeta(for targetID: String) -> LVMProbeMeta? {
        lock.lock()
        defer { lock.unlock() }
        return probeCache[targetID]
    }

    private func saveMeta(_ meta: LVMProbeMeta, for targetID: String) {
        lock.lock()
        probeCache[targetID] = meta
        let snapshot = probeCache
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    func activeSession(for targetID: String) -> LVMSession? {
        lock.lock()
        defer { lock.unlock() }
        guard let session = sessions[targetID] else { return nil }
        if !session.process.isRunning {
            sessions.removeValue(forKey: targetID)
            try? FileManager.default.removeItem(at: session.tempDir)
            return nil
        }
        return session
    }

    func activeTargetIDs() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(sessions.keys)
    }

    func activeVolume(for targetID: String) -> Volume? {
        guard let session = activeSession(for: targetID) else { return nil }
        var total: Int64?
        var avail: Int64?
        let url = URL(fileURLWithPath: session.mountPath, isDirectory: true)
        if let vals = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]) {
            if let t = vals.volumeTotalCapacity { total = Int64(t) }
            if let a = vals.volumeAvailableCapacity { avail = Int64(a) }
        }
        return Volume(
            path: session.mountPath,
            writable: session.writable,
            ext: true,
            totalBytes: total ?? session.lvSize,
            availableBytes: avail
        )
    }

    func mountLVM(target: DiskTarget, readWrite: Bool, engine: Engine, progress: (Double, String) -> Void) throws -> String {
        guard activeSession(for: target.id) == nil else {
            throw Problem("该 LVM 卷已经挂载。")
        }

        switch engine.macFUSEState() {
        case .notInstalled:
            throw Problem("尚未安装 macFUSE 5（FSKit 后端）。请先点击主按钮安装随附的 macfuse-5.5.0.dmg。")
        case .extensionDisabled:
            throw Problem("macFUSE FSKit 扩展尚未启用。请在“系统设置 → 通用 → 登录项与扩展 → 按类别 → 文件系统扩展”中开启 macFUSE。")
        case .ready:
            break
        }

        let fuseHelper = engine.lvmFuseHelper
        guard engine.fm.fileExists(atPath: fuseHelper) else {
            throw Problem("未找到内嵌的 ext4-lvm-fuse 引擎组件，请重新构建应用。")
        }

        let pvDisks = target.lvmPVs
        guard !pvDisks.isEmpty else {
            throw Problem("未找到 LVM 物理卷成员。")
        }

        let modeText = readWrite ? "读写" : "只读"
        progress(0.15, "正在校验 \(pvDisks.count) 个 LVM 物理卷")
        var pvSizes: [String: Int64] = [:]
        var pvUUIDs: [String: String] = [:]
        for d in pvDisks {
            let di = try engine.info(d)
            guard di["Content"] as? String == "Linux LVM",
                  let size = di["Size"] as? Int64, size > 0,
                  (try engine.mounted(d)) == nil else {
                throw Problem("物理卷 \(d) 状态已变化或已挂载，已停止。")
            }
            pvSizes[d] = size
            pvUUIDs[d] = (di["DiskUUID"] as? String) ?? d
        }

        let ipcDir = try Self.makeShortSocketDirectory()
        let parentSock = ipcDir.appendingPathComponent("pvs-in.sock").path
        guard parentSock.utf8.count < 104 else {
            try? engine.fm.removeItem(at: ipcDir)
            throw Problem("临时 IPC 路径过长，无法建立 LVM 句柄通道。")
        }
        let listenFD = parentSock.withCString { scm_listen_unix($0) }
        guard listenFD >= 0 else {
            try? engine.fm.removeItem(at: ipcDir)
            throw Problem("无法创建临时 IPC 通道。")
        }

        var receivedFDs = [Int32](repeating: -1, count: pvDisks.count)
        var recvCount: Int32 = -1
        let recvGroup = DispatchGroup()
        recvGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            recvCount = receivedFDs.withUnsafeMutableBufferPointer { buf in
                scm_recv_fds(listenFD, buf.baseAddress, Int32(pvDisks.count), 120_000)
            }
            recvGroup.leave()
        }

        progress(0.30, "等待授权以\(modeText)方式打开 \(pvDisks.count) 个 LVM 物理卷")
        var cmdParts = [shellQuote(engine.selfExecutable), "--lvm-open-pvs"]
        if readWrite { cmdParts.append("--rw") }
        cmdParts.append(shellQuote(parentSock))
        for d in pvDisks {
            // The privileged helper re-checks these after the password prompt so
            // a disk renumber or hot-plug during authorization cannot open a
            // different partition than the one the user approved.
            cmdParts.append(shellQuote(d))
            cmdParts.append(shellQuote(pvUUIDs[d] ?? d))
            cmdParts.append(shellQuote(String(pvSizes[d] ?? 0)))
        }
        let shell = cmdParts.joined(separator: " ")

        do {
            let prompt = readWrite
                ? "以读写方式打开 \(pvDisks.count) 个 LVM2 物理卷（\(pvDisks.joined(separator: ", "))），通过 macFUSE FSKit 后端与 ext4-core 原生挂载。"
                : "以只读方式打开 \(pvDisks.count) 个 LVM2 物理卷（\(pvDisks.joined(separator: ", "))），通过 macFUSE FSKit 后端原生只读挂载。"
            _ = try engine.authorize(shell, prompt)
        } catch {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            recvGroup.wait()
            Darwin.close(listenFD)
            unlink(parentSock)
            try? engine.fm.removeItem(at: ipcDir)
            for fd in receivedFDs where fd >= 0 { Darwin.close(fd) }
            throw error
        }

        recvGroup.wait()
        Darwin.close(listenFD)
        unlink(parentSock)

        guard Int(recvCount) == pvDisks.count else {
            try? engine.fm.removeItem(at: ipcDir)
            for fd in receivedFDs where fd >= 0 { Darwin.close(fd) }
            throw Problem("未能接收全部 LVM 物理卷句柄（收到 \(recvCount)/\(pvDisks.count)）。")
        }

        var entries: [(disk: String, fd: Int32, size: Int64)] = []
        var diskIndexByName: [String: Int] = [:]
        for (i, disk) in pvDisks.enumerated() {
            let fd = receivedFDs[i]
            let devPath = "/dev/\(disk)"
            let ok = devPath.withCString { cPath in
                readWrite ? scm_verify_rw_blk(fd, cPath) == 1 : scm_verify_readonly_blk(fd, cPath) == 1
            }
            guard ok, let sz = pvSizes[disk] else {
                try? engine.fm.removeItem(at: ipcDir)
                for f in receivedFDs where f >= 0 { Darwin.close(f) }
                throw Problem("物理卷 \(disk) 的\(modeText)句柄校验失败。")
            }
            entries.append((disk: disk, fd: fd, size: sz))
            diskIndexByName[disk] = i
        }

        defer {
            for fd in receivedFDs where fd >= 0 { Darwin.close(fd) }
        }

        progress(0.52, "正在解析 LVM2 卷组与逻辑卷元数据")
        let lvs: [LVMLogicalVolume]
        do {
            lvs = try LVMParser.parse(pvEntries: entries, forReadWrite: readWrite)
        } catch {
            try? engine.fm.removeItem(at: ipcDir)
            throw error
        }
        guard let lv = lvs.sorted(by: { $0.size > $1.size }).first else {
            try? engine.fm.removeItem(at: ipcDir)
            throw Problem("未找到可挂载的 ext4 逻辑卷。")
        }

        // Write span map file: "fd_index base_offset length" per line
        let spansFile = ipcDir.appendingPathComponent("spans.txt")
        let spanLines = lv.spans.compactMap { s -> String? in
            guard let idx = diskIndexByName[s.disk] else { return nil }
            return "\(idx) \(s.baseOffset) \(s.length)"
        }
        guard spanLines.count == lv.spans.count else {
            try? engine.fm.removeItem(at: ipcDir)
            throw Problem("LVM 分片索引构建失败。")
        }
        try (spanLines.joined(separator: "\n") + "\n").write(to: spansFile, atomically: true, encoding: .utf8)

        let safeBase = lv.lvName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = safeBase.isEmpty ? "LVM-\(shortSizeTag(lv.size))" : safeBase
        let mountRoot = engine.fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Ext4Console/Mounts", isDirectory: true)
        try engine.fm.createDirectory(at: mountRoot, withIntermediateDirectories: true)

        var mp = mountRoot.appendingPathComponent(folderName)
        var suffix = 2
        while engine.fm.fileExists(atPath: mp.path) {
            if (try? engine.fm.contentsOfDirectory(atPath: mp.path).isEmpty) == true { break }
            mp = mountRoot.appendingPathComponent("\(folderName)-\(suffix)")
            suffix += 1
        }
        try engine.fm.createDirectory(at: mp, withIntermediateDirectories: true)

        let childSock = ipcDir.appendingPathComponent("fuse-in.sock").path
        let logURL = ipcDir.appendingPathComponent("fuse.log")
        engine.fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let logHandle = try FileHandle(forWritingTo: logURL)

        var fuseArgs = [
            "--ipc", childSock,
            "--spans", spansFile.path,
            "--mount", mp.path,
            "--pv-count", "\(pvDisks.count)",
            "--volname", folderName
        ]
        if !readWrite { fuseArgs.append("--ro") }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: fuseHelper)
        proc.arguments = fuseArgs
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = logHandle
        proc.standardError = logHandle

        progress(0.66, "正在启动 ext4-lvm-fuse（FSKit 后端）")
        try proc.run()
        try? logHandle.close()

        // Send PV FDs to child once its Unix socket is ready (retry up to 4 seconds)
        var sent = false
        for _ in 0..<40 {
            if !proc.isRunning { break }
            let rc = childSock.withCString { sp in
                receivedFDs.withUnsafeBufferPointer { buf in
                    scm_send_fds(sp, buf.baseAddress, Int32(buf.count))
                }
            }
            if rc == 0 {
                sent = true
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        guard sent else {
            stopHelper(proc)
            let errText = (try? String(contentsOf: logURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            _ = rmdir(mp.path)
            try? engine.fm.removeItem(at: ipcDir)
            throw Problem(errText.isEmpty ? "无法向 ext4-lvm-fuse 传递物理卷句柄。" : errText)
        }

        progress(0.84, "等待 macFUSE FSKit 挂载 \(lv.lvName)")
        var mountedPath: String?
        let deadline = Date().addingTimeInterval(20.0)
        while Date() < deadline {
            if !proc.isRunning {
                let errText = (try? String(contentsOf: logURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                _ = rmdir(mp.path)
                try? engine.fm.removeItem(at: ipcDir)
                throw Problem(errText.isEmpty ? "ext4-lvm-fuse 意外退出（状态码 \(proc.terminationStatus)）。" : errText)
            }
            if let text = try? engine.run("/sbin/mount", []) {
                if text.contains(" on \(mp.path) (") || text.contains(" on /private\(mp.path) (") {
                    mountedPath = mp.path
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }

        guard let finalPath = mountedPath else {
            stopHelper(proc)
            // The helper may have completed the mount just as the timeout fired.
            if let text = try? engine.run("/sbin/mount", []),
               text.contains(" on \(mp.path) (") || text.contains(" on /private\(mp.path) (") {
                _ = try? engine.run("/sbin/umount", [mp.path])
            }
            let errText = (try? String(contentsOf: logURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !proc.isRunning else {
                throw Problem("等待 macFUSE FSKit 挂载超时，ext4-lvm-fuse 仍未退出（PID \(proc.processIdentifier)）。已保留临时目录 \(ipcDir.path) 以便排查；请确认没有残留挂载后再重试。")
            }
            _ = rmdir(mp.path)
            try? engine.fm.removeItem(at: ipcDir)
            throw Problem(errText.isEmpty ? "等待 macFUSE FSKit 挂载超时，请确认 macFUSE 扩展已启用。" : errText)
        }

        let session = LVMSession(
            targetID: target.id,
            process: proc,
            mountPath: finalPath,
            writable: readWrite,
            vgName: lv.vgName,
            lvName: lv.lvName,
            lvSize: lv.size,
            pvDisks: pvDisks,
            extMeta: lv.extMeta,
            tempDir: ipcDir,
            logURL: logURL
        )

        lock.lock()
        sessions[target.id] = session
        lock.unlock()

        saveMeta(LVMProbeMeta(
            vgName: lv.vgName,
            lvName: lv.lvName,
            lvSize: lv.size,
            pvCount: pvDisks.count,
            extMeta: lv.extMeta
        ), for: target.id)

        return finalPath
    }

    func unmountLVM(targetID: String, engine: Engine, force: Bool = false) throws -> String {
        guard let session = activeSession(for: targetID) else {
            return "LVM 卷未挂载。"
        }

        // A previous attempt may already have detached the volume while the
        // helper was still committing its journal. Only call umount when the
        // path is still present in the mount table, so a retry can finish the
        // wait instead of failing with "not mounted".
        let table: String
        do {
            table = try engine.run("/sbin/mount", [])
        } catch {
            throw Problem("无法查询当前挂载表，未执行卸载：\(error.localizedDescription)")
        }
        let stillMounted = table.contains(" on \(session.mountPath) (")
            || table.contains(" on /private\(session.mountPath) (")
        if stillMounted {
            let args = force ? ["-f", session.mountPath] : [session.mountPath]
            do {
                _ = try engine.run("/sbin/umount", args)
            } catch {
                let procs = engine.occupyingProcesses(at: session.mountPath)
                if !procs.isEmpty || error.localizedDescription.lowercased().contains("busy") || error.localizedDescription.contains("资源忙") {
                    throw Problem("卷仍在使用中，请关闭占用进程后再试。", busyProcesses: procs)
                }
                throw error
            }
        }

        // Give ext4-lvm-fuse time to commit journal and execute ext4fs_unmount
        let deadline = Date().addingTimeInterval(20.0)
        while session.process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.15)
        }
        guard !session.process.isRunning else {
            throw Problem("卷已卸载，但 ext4-lvm-fuse 仍在提交日志（进程 \(session.process.processIdentifier)）。请稍后再次点“安全卸载”，期间不要退出应用或断电。")
        }

        let status = session.process.terminationStatus
        let logText = ((try? String(contentsOf: session.logURL, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        _ = rmdir(session.mountPath)
        try? engine.fm.removeItem(at: session.tempDir)

        lock.lock()
        sessions.removeValue(forKey: targetID)
        lock.unlock()

        if status != 0 {
            let tail = logText.isEmpty ? "没有可用日志" : String(logText.suffix(500))
            throw Problem("卷已卸载，但 ext4-lvm-fuse 退出码为 \(status)，日志提交可能未完成。请先在 Linux 中检查文件系统。\n\(tail)")
        }
        return "\(session.lvName) · 已安全卸载并提交日志"
    }

    func unmountAll(engine: Engine, force: Bool = false) throws {
        for id in activeTargetIDs() {
            _ = try unmountLVM(targetID: id, engine: engine, force: force)
        }
    }
}
