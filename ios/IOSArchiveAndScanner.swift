import Foundation
import UIKit
import Compression
import CoreFoundation

enum ArchiveProbeResult {
    case ready(uncompressedBytes: Int64)
    case unlockedWithSavedPassword(password: String, uncompressedBytes: Int64)
    case requiresPassword
    case missingVolumes([String])
    case failed(String)
}

enum ExtractionOutcome {
    case installedBundle(InstalledArchiveBundle)
    case nestedNeedsPassword(nestedGroup: ArchiveGroup, stagingDir: URL)
}

final class ArchiveEngine {
    static let shared = ArchiveEngine()

    private let knownDisguiseExts: Set<String> = [
        "mp4", "mkv", "avi", "mov", "mp3", "wav", "flac",
        "jpg", "jpeg", "png", "gif", "bmp", "webp",
        "pdf", "txt", "doc", "docx", "dat", "bin", "bak", "del"
    ]

    // MARK: - Magic Bytes Sniffer

    func sniffMagicKind(at url: URL) -> ArchiveKind? {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 32768), data.count >= 4 else { return nil }
        let bytes = [UInt8](data)

        let checkOffsets = [0] + stride(from: 512, to: min(bytes.count - 8, 32768), by: 512)
        for off in checkOffsets {
            guard off + 8 <= bytes.count else { break }
            if bytes[off] == 0x37 && bytes[off+1] == 0x7A && bytes[off+2] == 0xBC &&
               bytes[off+3] == 0xAF && bytes[off+4] == 0x27 && bytes[off+5] == 0x1C {
                return .sevenZip
            }
            if bytes[off] == 0x52 && bytes[off+1] == 0x61 && bytes[off+2] == 0x72 &&
               bytes[off+3] == 0x21 && bytes[off+4] == 0x1A && bytes[off+5] == 0x07 {
                return .rar
            }
            if off == 0 && bytes[0] == 0x50 && bytes[1] == 0x4B &&
               (bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07) {
                return .zip
            }
        }
        if bytes[0] == 0x1F && bytes[1] == 0x8B { return .generic }
        if bytes[0] == 0x42 && bytes[1] == 0x5A && bytes[2] == 0x68 { return .generic }
        if bytes.count >= 6 && bytes[0] == 0xFD && bytes[1] == 0x37 && bytes[2] == 0x7A &&
           bytes[3] == 0x58 && bytes[4] == 0x5A { return .generic }
        return nil
    }

    // MARK: - Multi-Volume Grouping & Missing Volume Detection

    private struct ParsedVolume {
        let url: URL
        let groupKey: String
        let baseTitle: String
        let kindHint: ArchiveKind?
        let volumeIndex: Int?
        let padWidth: Int
        let patternStyle: PatternStyle
        let strippedDisguise: Bool
    }

    private enum PatternStyle {
        case single
        case numericSplit(innerExt: String)
        case partRar
        case oldRar
        case splitZip
    }

    func scanArchiveGroups(in urls: [URL], isExternal: Bool) -> [ArchiveGroup] {
        let fm = FileManager.default
        var candidateFiles: [URL] = []

        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }

            var isDir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    if let items = try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                        for item in items {
                            var subDir: ObjCBool = false
                            if fm.fileExists(atPath: item.path, isDirectory: &subDir), !subDir.boolValue {
                                candidateFiles.append(item)
                            }
                        }
                    }
                } else {
                    candidateFiles.append(u)
                }
            }
        }

        var seen = Set<String>()
        candidateFiles = candidateFiles.filter { seen.insert($0.standardizedFileURL.path).inserted }

        var parsedList: [ParsedVolume] = []
        for fileURL in candidateFiles {
            if let pv = parseCandidateFile(fileURL) {
                parsedList.append(pv)
            }
        }

        let grouped = Dictionary(grouping: parsedList, by: { $0.groupKey })
        var results: [ArchiveGroup] = []

        for (key, members) in grouped {
            let sorted = members.sorted { ($0.volumeIndex ?? 1) < ($1.volumeIndex ?? 1) }
            guard let first = sorted.first else { continue }

            var missing: [String] = []
            if sorted.count > 1 || (first.volumeIndex != nil && first.volumeIndex! > 1) {
                let indices = Set(sorted.compactMap { $0.volumeIndex })
                if let maxIdx = indices.max(), maxIdx >= 1 {
                    for expected in 1...maxIdx where !indices.contains(expected) {
                        missing.append(expectedVolumeName(sample: first, index: expected))
                    }
                }
            }

            let primary = sorted.first(where: { $0.volumeIndex == 1 })?.url ?? first.url
            let magic = sniffMagicKind(at: primary)
            let resolvedKind = magic ?? first.kindHint ?? .generic

            if sorted.count == 1 && first.kindHint == nil && magic == nil {
                continue
            }

            let totalBytes = sorted.reduce(Int64(0)) { acc, item in
                let sc = item.url.startAccessingSecurityScopedResource()
                defer { if sc { item.url.stopAccessingSecurityScopedResource() } }
                let sz = (try? item.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return acc + Int64(sz)
            }

            let isDisguised = sorted.contains(where: { $0.strippedDisguise }) || (first.kindHint == nil && magic != nil)

            results.append(ArchiveGroup(
                id: key,
                baseTitle: first.baseTitle,
                kind: resolvedKind,
                primaryURL: primary,
                volumeURLs: sorted.map { $0.url },
                missingVolumeNames: missing,
                totalBytes: totalBytes,
                isDisguised: isDisguised,
                isExternal: isExternal
            ))
        }

        return results.sorted { $0.baseTitle.localizedStandardCompare($1.baseTitle) == .orderedAscending }
    }

    private func parseCandidateFile(_ url: URL) -> ParsedVolume? {
        let dirPath = url.deletingLastPathComponent().standardizedFileURL.path
        var name = url.lastPathComponent
        var strippedDisguise = false

        let ext = (name as NSString).pathExtension.lowercased()
        if knownDisguiseExts.contains(ext) {
            let withoutExt = (name as NSString).deletingPathExtension
            let underExt = (withoutExt as NSString).pathExtension.lowercased()
            if ["7z", "rar", "zip"].contains(underExt) || Int(underExt) != nil {
                name = withoutExt
                strippedDisguise = true
            } else if sniffMagicKind(at: url) != nil {
                name = withoutExt
                strippedDisguise = true
            } else {
                return nil
            }
        }

        let lower = name.lowercased()

        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.part0*([0-9]+)\.rar$"#, options: .caseInsensitive),
           let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let baseRange = Range(m.range(at: 1), in: name),
           let numRange = Range(m.range(at: 2), in: name) {
            let base = String(name[baseRange])
            let fullNumRange = Range(m.range(at: 0), in: name)!
            let partSegment = String(name[fullNumRange])
            let digitsCount = partSegment.components(separatedBy: ".part").last?.replacingOccurrences(of: ".rar", with: "", options: .caseInsensitive).count ?? 1
            let idx = Int(name[numRange]) ?? 1
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(base.lowercased())::partrar", baseTitle: base, kindHint: .rar, volumeIndex: idx, padWidth: digitsCount, patternStyle: .partRar, strippedDisguise: strippedDisguise)
        }

        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.(7z|zip|rar|tar)\.([0-9]{3,4})$"#, options: .caseInsensitive),
           let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let baseRange = Range(m.range(at: 1), in: name),
           let extRange = Range(m.range(at: 2), in: name),
           let numRange = Range(m.range(at: 3), in: name) {
            let base = String(name[baseRange])
            let innerExt = String(name[extRange]).lowercased()
            let numStr = String(name[numRange])
            let idx = Int(numStr) ?? 1
            let kind: ArchiveKind = innerExt == "7z" ? .sevenZip : (innerExt == "rar" ? .rar : (innerExt == "zip" ? .zip : .generic))
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(base.lowercased()).\(innerExt)::numsplit", baseTitle: base, kindHint: kind, volumeIndex: idx, padWidth: numStr.count, patternStyle: .numericSplit(innerExt: innerExt), strippedDisguise: strippedDisguise)
        }

        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.r([0-9]{2,3})$"#, options: .caseInsensitive),
           let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let baseRange = Range(m.range(at: 1), in: name),
           let numRange = Range(m.range(at: 2), in: name) {
            let base = String(name[baseRange])
            let numStr = String(name[numRange])
            let idx = (Int(numStr) ?? 0) + 2
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(base.lowercased())::oldrar", baseTitle: base, kindHint: .rar, volumeIndex: idx, padWidth: numStr.count, patternStyle: .oldRar, strippedDisguise: strippedDisguise)
        }

        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.z([0-9]{2,3})$"#, options: .caseInsensitive),
           let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let baseRange = Range(m.range(at: 1), in: name),
           let numRange = Range(m.range(at: 2), in: name) {
            let base = String(name[baseRange])
            let numStr = String(name[numRange])
            let idx = Int(numStr) ?? 1
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(base.lowercased())::splitzip", baseTitle: base, kindHint: .zip, volumeIndex: idx, padWidth: numStr.count, patternStyle: .splitZip, strippedDisguise: strippedDisguise)
        }

        if lower.hasSuffix(".rar") {
            let base = String(name.dropLast(4))
            let r00 = url.deletingLastPathComponent().appendingPathComponent("\(base).r00")
            if FileManager.default.fileExists(atPath: r00.path) {
                return ParsedVolume(url: url, groupKey: "\(dirPath)/\(base.lowercased())::oldrar", baseTitle: base, kindHint: .rar, volumeIndex: 1, padWidth: 2, patternStyle: .oldRar, strippedDisguise: strippedDisguise)
            }
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(lower)", baseTitle: base, kindHint: .rar, volumeIndex: 1, padWidth: 1, patternStyle: .single, strippedDisguise: strippedDisguise)
        }

        if lower.hasSuffix(".zip") {
            let base = String(name.dropLast(4))
            let z01 = url.deletingLastPathComponent().appendingPathComponent("\(base).z01")
            if FileManager.default.fileExists(atPath: z01.path) {
                var zCount = 1
                while FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(String(format: "%@.z%02d", base, zCount)).path) {
                    zCount += 1
                }
                return ParsedVolume(url: url, groupKey: "\(dirPath)/\(base.lowercased())::splitzip", baseTitle: base, kindHint: .zip, volumeIndex: zCount, padWidth: 2, patternStyle: .splitZip, strippedDisguise: strippedDisguise)
            }
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(lower)", baseTitle: base, kindHint: .zip, volumeIndex: 1, padWidth: 1, patternStyle: .single, strippedDisguise: strippedDisguise)
        }

        if lower.hasSuffix(".7z") {
            let base = String(name.dropLast(3))
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(lower)", baseTitle: base, kindHint: .sevenZip, volumeIndex: 1, padWidth: 1, patternStyle: .single, strippedDisguise: strippedDisguise)
        }

        for suffix in [".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tar.xz", ".txz"] {
            if lower.hasSuffix(suffix) {
                let base = String(name.dropLast(suffix.count))
                return ParsedVolume(url: url, groupKey: "\(dirPath)/\(lower)", baseTitle: base, kindHint: .generic, volumeIndex: 1, padWidth: 1, patternStyle: .single, strippedDisguise: strippedDisguise)
            }
        }

        if let magic = sniffMagicKind(at: url) {
            let base = (name as NSString).deletingPathExtension
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(lower)", baseTitle: base.isEmpty ? name : base, kindHint: magic, volumeIndex: 1, padWidth: 1, patternStyle: .single, strippedDisguise: true)
        }

        return nil
    }

    private func expectedVolumeName(sample: ParsedVolume, index: Int) -> String {
        switch sample.patternStyle {
        case .partRar: return String(format: "%@.part%0*d.rar", sample.baseTitle, sample.padWidth, index)
        case .numericSplit(let innerExt): return String(format: "%@.%@.%0*d", sample.baseTitle, innerExt, sample.padWidth, index)
        case .oldRar: return index == 1 ? "\(sample.baseTitle).rar" : String(format: "%@.r%0*d", sample.baseTitle, sample.padWidth, index - 2)
        case .splitZip: return String(format: "%@.z%0*d", sample.baseTitle, sample.padWidth, index)
        case .single: return sample.url.lastPathComponent
        }
    }

    // MARK: - ZIP GBK / Shift-JIS / Big5 CodePage Detection

    func detectZipCodePage(at url: URL) -> Int? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize), fileSize > 22 else { return nil }

        let tailSize = min(fileSize, 65557)
        try? fh.seek(toOffset: UInt64(fileSize - tailSize))
        guard let tailData = try? fh.readToEnd() else { return nil }
        let tail = [UInt8](tailData)

        var eocdOffset = -1
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail[i] == 0x50 && tail[i+1] == 0x4B && tail[i+2] == 0x05 && tail[i+3] == 0x06 {
                    eocdOffset = i
                    break
                }
            }
        }
        guard eocdOffset >= 0, eocdOffset + 20 <= tail.count else { return nil }

        let cdSize = Int(UInt32(tail[eocdOffset+12]) | (UInt32(tail[eocdOffset+13]) << 8) | (UInt32(tail[eocdOffset+14]) << 16) | (UInt32(tail[eocdOffset+15]) << 24))
        let cdOffset = Int(UInt32(tail[eocdOffset+16]) | (UInt32(tail[eocdOffset+17]) << 8) | (UInt32(tail[eocdOffset+18]) << 16) | (UInt32(tail[eocdOffset+19]) << 24))
        guard cdOffset >= 0, cdSize > 0, cdOffset < fileSize else { return nil }

        try? fh.seek(toOffset: UInt64(cdOffset))
        guard let cdData = try? fh.read(upToCount: min(cdSize, 131072)) else { return nil }
        let cd = [UInt8](cdData)

        var pos = 0
        var nonUtf8Samples: [Data] = []
        while pos + 46 <= cd.count && nonUtf8Samples.count < 40 {
            guard cd[pos] == 0x50 && cd[pos+1] == 0x4B && cd[pos+2] == 0x01 && cd[pos+3] == 0x02 else { break }
            let flags = UInt16(cd[pos+8]) | (UInt16(cd[pos+9]) << 8)
            let nameLen = Int(UInt16(cd[pos+28]) | (UInt16(cd[pos+29]) << 8))
            let extraLen = Int(UInt16(cd[pos+30]) | (UInt16(cd[pos+31]) << 8))
            let commentLen = Int(UInt16(cd[pos+32]) | (UInt16(cd[pos+33]) << 8))
            guard pos + 46 + nameLen <= cd.count else { break }

            let isUTF8Flag = (flags & (1 << 11)) != 0
            if !isUTF8Flag && nameLen > 0 {
                let rawName = Data(cd[(pos+46)..<(pos+46+nameLen)])
                if rawName.contains(where: { $0 >= 0x80 }) && String(data: rawName, encoding: .utf8) == nil {
                    nonUtf8Samples.append(rawName)
                }
            }
            pos += 46 + nameLen + extraLen + commentLen
        }
        guard !nonUtf8Samples.isEmpty else { return nil }

        let candidates: [(Int, CFStringEncodings)] = [(936, .GB_18030_2000), (932, .shiftJIS), (950, .big5)]
        var bestCP = 936
        var bestScore = -1
        for (cp, cfEnc) in candidates {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEnc.rawValue)))
            var score = 0
            for s in nonUtf8Samples {
                if let dec = String(data: s, encoding: enc) {
                    score += 10
                    for u in dec.unicodeScalars {
                        if (0x4E00...0x9FFF).contains(u.value) { score += 3 }
                        else if (0x3040...0x30FF).contains(u.value) && cp == 932 { score += 5 }
                        else if u.value == 0xFFFD || u.value < 0x20 { score -= 8 }
                    }
                } else { score -= 20 }
            }
            if score > bestScore { bestScore = score; bestCP = cp }
        }
        return bestCP
    }

    // MARK: - In-Process Probe & Silent Password Trial

    private func withScopedGroupAccess<T>(_ group: ArchiveGroup, body: () throws -> T) rethrows -> T {
        var started: [URL] = []
        for u in group.volumeURLs {
            if u.startAccessingSecurityScopedResource() {
                started.append(u)
            }
        }
        let parent = group.primaryURL.deletingLastPathComponent()
        let pStarted = parent.startAccessingSecurityScopedResource()
        defer {
            if pStarted { parent.stopAccessingSecurityScopedResource() }
            for u in started { u.stopAccessingSecurityScopedResource() }
        }
        return try body()
    }

    private func prepareInputURL(for group: ArchiveGroup, tempRoot: URL) throws -> URL {
        if !group.isDisguised {
            if group.kind == .zip, let zm = group.volumeURLs.first(where: { $0.pathExtension.lowercased() == "zip" }) {
                return zm
            }
            return group.primaryURL
        }
        let linksDir = tempRoot.appendingPathComponent(".input_links", isDirectory: true)
        try FileManager.default.createDirectory(at: linksDir, withIntermediateDirectories: true)
        var mappedPrimary: URL?
        for volURL in group.volumeURLs {
            var cleanName = volURL.lastPathComponent
            let ext = (cleanName as NSString).pathExtension.lowercased()
            if knownDisguiseExts.contains(ext) {
                cleanName = (cleanName as NSString).deletingPathExtension
            }
            if group.volumeURLs.count == 1 {
                let curExt = (cleanName as NSString).pathExtension.lowercased()
                let desiredExt = group.kind == .sevenZip ? "7z" : (group.kind == .rar ? "rar" : (group.kind == .zip ? "zip" : curExt))
                if !desiredExt.isEmpty && curExt != desiredExt {
                    cleanName += ".\(desiredExt)"
                }
            }
            let linkURL = linksDir.appendingPathComponent(cleanName)
            try? FileManager.default.removeItem(at: linkURL)
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: volURL)
            if volURL == group.primaryURL { mappedPrimary = linkURL }
        }
        return mappedPrimary ?? group.primaryURL
    }

    func probeArchive(group: ArchiveGroup, savedPasswords: [String]) -> ArchiveProbeResult {
        if !group.missingVolumeNames.isEmpty {
            return .missingVolumes(group.missingVolumeNames)
        }
        return withScopedGroupAccess(group) {
            let probeTmp = AppPaths.runDir.appendingPathComponent("probe_\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: probeTmp) }

            guard let targetURL = try? prepareInputURL(for: group, tempRoot: probeTmp) else {
                return .failed("无法准备压缩包访问路径")
            }

            switch testInProcessPassword(kind: group.kind, archiveURL: targetURL, password: nil) {
            case .ok(let bytes):
                return .ready(uncompressedBytes: bytes)
            case .wrongPassword:
                for pw in savedPasswords where !pw.isEmpty {
                    if case .ok(let sz) = testInProcessPassword(kind: group.kind, archiveURL: targetURL, password: pw) {
                        return .unlockedWithSavedPassword(password: pw, uncompressedBytes: sz)
                    }
                }
                return .requiresPassword
            case .error(let msg):
                return .failed(msg)
            }
        }
    }

    private enum PwStatus {
        case ok(Int64)
        case wrongPassword
        case error(String)
    }

    private func testInProcessPassword(kind: ArchiveKind, archiveURL: URL, password: String?) -> PwStatus {
        if kind == .rar {
            var totalBytes: Int64 = 0
            let rc = FBProbeRarInProcess(archiveURL.path, password, &totalBytes)
            if rc == 0 { return .ok(totalBytes) }
            if rc == 401 { return .wrongPassword }
            return .error("RAR 预检失败 (code \(rc))")
        } else {
            let pwArg = password.map { "-p\($0)" } ?? "-p-"
            let logFile = AppPaths.runDir.appendingPathComponent("7z_probe_\(UUID().uuidString).log")
            defer { try? FileManager.default.removeItem(at: logFile) }

            let code = FBRun7zzInProcess(["l", "-slt", "-y", pwArg, archiveURL.path], logFile.path)
            let out = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            let lower = out.lowercased()
            if code != 0 {
                if lower.contains("wrong password") || lower.contains("encrypted") {
                    return .wrongPassword
                }
                return .error("压缩包读取失败 (code \(code))")
            }

            var totalBytes: Int64 = 0
            var hasEncryptedEntry = false
            var smallestPath: String?
            var smallestSize = Int64.max
            var curPath: String?
            var curIsFolder = false

            for line in out.components(separatedBy: .newlines) {
                if line.hasPrefix("Path = ") {
                    curPath = String(line.dropFirst(7))
                    curIsFolder = false
                } else if line.hasPrefix("Folder = +") {
                    curIsFolder = true
                } else if line.hasPrefix("Size = "), let sz = Int64(line.dropFirst(7).trimmingCharacters(in: .whitespaces)), !curIsFolder {
                    totalBytes += sz
                    if sz > 0 && sz < smallestSize, let cp = curPath {
                        smallestSize = sz
                        smallestPath = cp
                    }
                } else if line.hasPrefix("Encrypted = +") {
                    hasEncryptedEntry = true
                }
            }

            if hasEncryptedEntry {
                guard password != nil else { return .wrongPassword }
                let tLog = AppPaths.runDir.appendingPathComponent("7z_test_\(UUID().uuidString).log")
                defer { try? FileManager.default.removeItem(at: tLog) }
                var tArgs = ["t", "-y", pwArg, archiveURL.path]
                if let sp = smallestPath { tArgs.append(sp) }
                let tCode = FBRun7zzInProcess(tArgs, tLog.path)
                let tOut = (try? String(contentsOf: tLog, encoding: .utf8))?.lowercased() ?? ""
                if tCode != 0 || tOut.contains("wrong password") {
                    return .wrongPassword
                }
            }
            return .ok(totalBytes)
        }
    }

    // MARK: - In-Process Full Extraction + Space Precheck + Keep-Awake + Nested Relay

    final class CancellationToken {
        var isCancelled = false
        func cancel() {
            isCancelled = true
            FBCancel7zzInProcess()
            FBCancelUnrarInProcess()
        }
    }

    func extractGroup(
        group: ArchiveGroup,
        password: String?,
        savedPasswords: [String],
        uncompressedEstimate: Int64,
        targetLibraryDir: URL,
        stripRedundantShell: Bool,
        token: CancellationToken,
        onProgress: @escaping (Double, String) -> Void
    ) throws -> ExtractionOutcome {
        return try withScopedGroupAccess(group) {
            try? FileManager.default.createDirectory(at: targetLibraryDir, withIntermediateDirectories: true)

            if uncompressedEstimate > 0,
               let vals = try? targetLibraryDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
               let freeBytes = vals.volumeAvailableCapacityForImportantUsage {
                let required = Int64(Double(uncompressedEstimate) * 1.05)
                if freeBytes < required {
                    let needStr = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
                    let freeStr = ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)
                    throw NSError(domain: "FileBox", code: 101, userInfo: [
                        NSLocalizedDescriptionKey: "剩余存储空间不足：解压约需 \(needStr)，当前可用 \(freeStr)。"
                    ])
                }
            }

            // Prevent iOS auto-lock & request background execution grace period
            var bgTask: UIBackgroundTaskIdentifier = .invalid
            DispatchQueue.main.sync {
                UIApplication.shared.isIdleTimerDisabled = true
                bgTask = UIApplication.shared.beginBackgroundTask(withName: "FileBoxExtract") {
                    if bgTask != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTask)
                        bgTask = .invalid
                    }
                }
            }
            defer {
                DispatchQueue.main.async {
                    UIApplication.shared.isIdleTimerDisabled = false
                    if bgTask != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTask)
                    }
                }
            }

            let stagingDir = targetLibraryDir.appendingPathComponent(".extract_\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            var keepStaging = false
            defer {
                if !keepStaging { try? FileManager.default.removeItem(at: stagingDir) }
            }

            try runSingleLayerInProcess(
                group: group,
                password: password,
                estimatedBytes: uncompressedEstimate,
                destination: stagingDir,
                token: token,
                onProgress: onProgress
            )

            try? FileManager.default.removeItem(at: stagingDir.appendingPathComponent(".input_links"))

            var currentDir = stagingDir
            var candidatePWs = [String]()
            if let pw = password, !pw.isEmpty { candidatePWs.append(pw) }
            for sp in savedPasswords where !candidatePWs.contains(sp) { candidatePWs.append(sp) }

            for layer in 1...3 {
                let foundGames = RenPyScanner.findGameRoots(inside: currentDir)
                if !foundGames.isEmpty {
                    let archiveLabel = group.isMultiVolume
                        ? "\(group.primaryURL.lastPathComponent) (共\(group.volumeURLs.count)卷)"
                        : group.primaryURL.lastPathComponent
                    let bundle = try finalizeExtractedDirectory(
                        extractedLayerDir: currentDir,
                        fallbackTitle: group.baseTitle,
                        sourceArchiveName: archiveLabel,
                        targetLibraryDir: targetLibraryDir,
                        stripRedundantShell: stripRedundantShell
                    )
                    return .installedBundle(bundle)
                }

                let innerFiles = collectAllFiles(inside: currentDir)
                let innerGroups = scanArchiveGroups(in: innerFiles, isExternal: false)
                guard let firstInner = innerGroups.first else { break }

                onProgress(0.02, "检测到第 \(layer + 1) 层嵌套压缩包：\(firstInner.baseTitle)…")
                let innerProbe = probeArchive(group: firstInner, savedPasswords: candidatePWs)
                let nextLayerDir = stagingDir.appendingPathComponent("_layer_\(layer)", isDirectory: true)
                try FileManager.default.createDirectory(at: nextLayerDir, withIntermediateDirectories: true)

                switch innerProbe {
                case .ready(let sz):
                    try runSingleLayerInProcess(group: firstInner, password: nil, estimatedBytes: sz, destination: nextLayerDir, token: token, onProgress: onProgress)
                    for v in firstInner.volumeURLs { try? FileManager.default.removeItem(at: v) }
                    currentDir = nextLayerDir
                case .unlockedWithSavedPassword(let mpw, let sz):
                    try runSingleLayerInProcess(group: firstInner, password: mpw, estimatedBytes: sz, destination: nextLayerDir, token: token, onProgress: onProgress)
                    for v in firstInner.volumeURLs { try? FileManager.default.removeItem(at: v) }
                    currentDir = nextLayerDir
                case .requiresPassword:
                    keepStaging = true
                    return .nestedNeedsPassword(nestedGroup: firstInner, stagingDir: stagingDir)
                case .missingVolumes(let m):
                    throw NSError(domain: "FileBox", code: 104, userInfo: [NSLocalizedDescriptionKey: "内层压缩包缺卷：\(m.joined(separator: ", "))"])
                case .failed(let msg):
                    throw NSError(domain: "FileBox", code: 105, userInfo: [NSLocalizedDescriptionKey: msg])
                }
            }

            throw NSError(domain: "FileBox", code: 106, userInfo: [
                NSLocalizedDescriptionKey: "解压完成，但包内未找到标准 Ren'Py 游戏目录（含 game/ 文件夹）。"
            ])
        }
    }

    private func runSingleLayerInProcess(
        group: ArchiveGroup,
        password: String?,
        estimatedBytes: Int64,
        destination: URL,
        token: CancellationToken,
        onProgress: @escaping (Double, String) -> Void
    ) throws {
        let inputURL = try prepareInputURL(for: group, tempRoot: destination)

        if group.kind == .rar {
            let totalEst = estimatedBytes > 0 ? estimatedBytes : max(group.totalBytes, 1)
            let rc = FBExtractRarInProcess(inputURL.path, destination.path + "/", password, totalEst) { pct in
                onProgress(pct, "正在解压 \(group.baseTitle)… \(Int(pct * 100))%")
            }
            if token.isCancelled || rc == -999 {
                throw NSError(domain: "FileBox", code: -999, userInfo: [NSLocalizedDescriptionKey: "已取消解压，临时文件已清理。"])
            }
            if rc == 401 {
                throw NSError(domain: "FileBox", code: 401, userInfo: [NSLocalizedDescriptionKey: "RAR 解压密码错误。"])
            }
            if rc != 0 {
                throw NSError(domain: "FileBox", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "RAR 解压出错 (code \(rc))。"])
            }
        } else {
            let pwArg = password.map { "-p\($0)" } ?? "-p-"
            let logFile = AppPaths.runDir.appendingPathComponent("7z_extract_\(UUID().uuidString).log")
            defer { try? FileManager.default.removeItem(at: logFile) }

            var args = ["x", "-y", "-bsp1", pwArg, "-o\(destination.path)"]
            if group.kind == .zip, let cp = detectZipCodePage(at: inputURL) {
                args.append("-mcp=\(cp)")
            }
            args.append(inputURL.path)

            // Tail capture log every 150ms for live percentage
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 0.12, repeating: 0.15)
            timer.setEventHandler {
                guard let data = try? Data(contentsOf: logFile), !data.isEmpty else { return }
                let tail = String(decoding: data.suffix(2048), as: UTF8.self)
                if let regex = try? NSRegularExpression(pattern: #"([0-9]{1,3})%"#),
                   let m = regex.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
                   let r = Range(m.range(at: 1), in: tail),
                   let pct = Double(tail[r]) {
                    onProgress(min(max(pct / 100.0, 0.01), 0.99), "正在解压 \(group.baseTitle)… \(Int(pct))%")
                }
            }
            timer.resume()

            let rc = FBRun7zzInProcess(args, logFile.path)
            timer.cancel()

            if token.isCancelled || rc == 255 {
                throw NSError(domain: "FileBox", code: -999, userInfo: [NSLocalizedDescriptionKey: "已取消解压，临时文件已清理。"])
            }
            if rc != 0 {
                let errLog = (try? String(contentsOf: logFile, encoding: .utf8))?.lowercased() ?? ""
                if errLog.contains("wrong password") || errLog.contains("password") {
                    throw NSError(domain: "FileBox", code: 401, userInfo: [NSLocalizedDescriptionKey: "解压密码错误，请重新核对密码。"])
                }
                throw NSError(domain: "FileBox", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "解压失败 (退出码 \(rc))。"])
            }
        }
        onProgress(1.0, "解压完成")
    }

    private func finalizeExtractedDirectory(
        extractedLayerDir: URL,
        fallbackTitle: String,
        sourceArchiveName: String,
        targetLibraryDir: URL,
        stripRedundantShell: Bool
    ) throws -> InstalledArchiveBundle {
        let fm = FileManager.default
        let topItems = (try? fm.contentsOfDirectory(at: extractedLayerDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []

        let sourceFolderToMove: URL
        let desiredFolderName: String
        if topItems.count == 1,
           let onlyItem = topItems.first,
           (try? onlyItem.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            sourceFolderToMove = onlyItem
            desiredFolderName = onlyItem.lastPathComponent
        } else {
            sourceFolderToMove = extractedLayerDir
            desiredFolderName = fallbackTitle
        }

        let safeName = desiredFolderName.replacingOccurrences(of: "/", with: "_")
        var targetRootURL = targetLibraryDir.appendingPathComponent(safeName, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: targetRootURL.path) {
            targetRootURL = targetLibraryDir.appendingPathComponent("\(safeName)_\(suffix)", isDirectory: true)
            suffix += 1
        }

        try fm.moveItem(at: sourceFolderToMove, to: targetRootURL)
        let relocatedGameRoots = RenPyScanner.findGameRoots(inside: targetRootURL)

        var strippedBytes: Int64 = 0
        if stripRedundantShell {
            for gRoot in relocatedGameRoots {
                strippedBytes += RenPyScanner.persistEngineHintAndStripShell(in: gRoot)
            }
        }

        return InstalledArchiveBundle(
            extractedRootURL: targetRootURL,
            gameRootURLs: relocatedGameRoots,
            sourceArchiveName: sourceArchiveName,
            strippedShellBytes: strippedBytes
        )
    }

    private func collectAllFiles(inside dir: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let u as URL in enumerator {
            if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { out.append(u) }
        }
        return out
    }
}

// MARK: - In-Process Hardware WebP Space Slimmer (Loose PNG/BMP)

enum IOSSpaceSlimmer {
    static func slimGameDirectory(at gameDir: URL, quality: Float = 85.0, onProgress: @escaping (Double, String) -> Void) -> (converted: Int, savedBytes: Int64) {
        let fm = FileManager.default
        var candidateFiles: [URL] = []
        if let enumerator = fm.enumerator(at: gameDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
            for case let u as URL in enumerator {
                let ext = u.pathExtension.lowercased()
                if (ext == "png" || ext == "bmp"),
                   let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   sz >= 32768 {
                    candidateFiles.append(u)
                }
            }
        }
        guard !candidateFiles.isEmpty else { return (0, 0) }

        let total = candidateFiles.count
        let lock = NSLock()
        var converted = 0
        var savedBytes: Int64 = 0
        var processed = 0

        DispatchQueue.concurrentPerform(iterations: total) { idx in
            let fileURL = candidateFiles[idx]
            if let origData = try? Data(contentsOf: fileURL),
               let webpData = FBEncodeImageDataToWebP(origData, quality) {
                let diff = Int64(origData.count - webpData.count)
                if diff > 0, (try? webpData.write(to: fileURL, options: .atomic)) != nil {
                    lock.lock()
                    converted += 1
                    savedBytes += diff
                    lock.unlock()
                }
            }
            lock.lock()
            processed += 1
            let p = processed
            let sb = savedBytes
            lock.unlock()
            if p % 15 == 0 || p == total {
                let savedStr = ByteCountFormatter.string(fromByteCount: sb, countStyle: .file)
                onProgress(Double(p) / Double(total), "已重编码 \(p)/\(total) 张图片（节省 \(savedStr)）")
            }
        }
        return (converted, savedBytes)
    }
}

// MARK: - RenPy Scanner & 3-Tier Detector

enum RenPyScanner {
    static func findGameRoots(inside rootDir: URL) -> [URL] {
        let fm = FileManager.default
        if isValidGameRoot(rootDir) { return [rootDir] }
        guard let children = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var results: [URL] = []
        for child in children {
            guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let name = child.lastPathComponent.lowercased()
            if name == "renpy" || name == "lib" || name.hasPrefix(".input_links") { continue }
            if isValidGameRoot(child) {
                results.append(child)
            } else {
                results.append(contentsOf: findGameRootsDepth(inside: child, depth: 1, maxDepth: 3))
            }
        }
        return results
    }

    private static func findGameRootsDepth(inside dir: URL, depth: Int, maxDepth: Int) -> [URL] {
        guard depth <= maxDepth else { return [] }
        guard let children = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var found: [URL] = []
        for child in children {
            guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let name = child.lastPathComponent.lowercased()
            if name == "renpy" || name == "lib" || name == "game" { continue }
            if isValidGameRoot(child) { found.append(child) }
            else { found.append(contentsOf: findGameRootsDepth(inside: child, depth: depth + 1, maxDepth: maxDepth)) }
        }
        return found
    }

    static func isValidGameRoot(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let gameDir = dir.appendingPathComponent("game", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: gameDir.path, isDirectory: &isDir), isDir.boolValue,
              let enumerator = fm.enumerator(at: gameDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return false
        }
        var count = 0
        for case let fileURL as URL in enumerator {
            count += 1
            if ["rpy", "rpyc", "rpa", "rpym", "rpymc"].contains(fileURL.pathExtension.lowercased()) {
                return true
            }
            if count > 400 { break }
        }
        return false
    }

    static func detectEngine(for gameRoot: URL) -> (EngineVersion, String) {
        let fm = FileManager.default
        let hintURL = gameRoot.appendingPathComponent(AppPaths.engineHintFilename)
        if let hData = try? Data(contentsOf: hintURL),
           let hint = try? JSONDecoder().decode(PersistedEngineHint.self, from: hData) {
            return (hint.engine, hint.reason)
        }

        let gameDir = gameRoot.appendingPathComponent("game", isDirectory: true)
        let vcFile = gameRoot.appendingPathComponent("renpy/vc_version.py")
        if let content = try? String(contentsOf: vcFile, encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #"version\s*=\s*['"]([0-9]+)\.([0-9]+)"#),
           let m = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
           let majorR = Range(m.range(at: 1), in: content),
           let minorR = Range(m.range(at: 2), in: content),
           let major = Int(content[majorR]) {
            let vStr = "\(major).\(content[minorR])"
            return major <= 7 ? (.renpy7, "随包 vc_version (\(vStr))") : (.renpy8, "随包 vc_version (\(vStr))")
        }

        let libDir = gameRoot.appendingPathComponent("lib", isDirectory: true)
        if let libs = try? fm.contentsOfDirectory(atPath: libDir.path) {
            let lowerLibs = libs.map { $0.lowercased() }
            if lowerLibs.contains(where: { $0.contains("python3") || $0.hasPrefix("py3-") }) {
                return (.renpy8, "随包运行库特征 (Python 3)")
            }
            if lowerLibs.contains(where: { $0.contains("python2") || $0.hasPrefix("py2-") || $0.contains("windows-i686") }) {
                return (.renpy7, "随包运行库特征 (Python 2)")
            }
        }

        let svFile = gameDir.appendingPathComponent("script_version.txt")
        if let svContent = try? String(contentsOf: svFile, encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #"\(\s*([0-9]+)\s*,\s*([0-9]+)"#),
           let m = regex.firstMatch(in: svContent, range: NSRange(svContent.startIndex..., in: svContent)),
           let majorR = Range(m.range(at: 1), in: svContent),
           let minorR = Range(m.range(at: 2), in: svContent),
           let major = Int(svContent[majorR]) {
            let vStr = "\(major).\(svContent[minorR])"
            return major <= 7 ? (.renpy7, "script_version (\(vStr))") : (.renpy8, "script_version (\(vStr))")
        }

        if let enumerator = fm.enumerator(at: gameDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                if fileURL.pathExtension.lowercased() == "rpyc" {
                    if let det = inspectRpycVersion(at: fileURL) { return det }
                    break
                }
            }
        }

        return (.renpy8, "默认引擎 (Ren'Py 8)")
    }

    private static func inspectRpycVersion(at url: URL) -> (EngineVersion, String)? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 34 else { return nil }
        let magic = String(data: data.prefix(10), encoding: .ascii)
        guard magic == "RENPY RPC2" else { return (.renpy7, "旧版 RPC1 字节码") }
        let bytes = [UInt8](data.prefix(64))
        let start = Int((UInt32(bytes[14]) << 24) | (UInt32(bytes[15]) << 16) | (UInt32(bytes[16]) << 8) | UInt32(bytes[17]))
        let length = Int((UInt32(bytes[18]) << 24) | (UInt32(bytes[19]) << 16) | (UInt32(bytes[20]) << 8) | UInt32(bytes[21]))
        guard start > 0, length > 4, start + min(length, 4096) <= data.count else { return nil }

        let slice = data.subdata(in: (start + 2)..<min(start + length, start + 4096))
        var dst = [UInt8](repeating: 0, count: 512)
        let decodedCount = slice.withUnsafeBytes { srcPtr -> Int in
            guard let base = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(&dst, 512, base, slice.count, nil, COMPRESSION_ZLIB)
        }
        guard decodedCount >= 2, dst[0] == 0x80 else { return nil }
        return dst[1] <= 2 ? (.renpy7, "字节码 Pickle v\(dst[1]) (Py2)") : (.renpy8, "字节码 Pickle v\(dst[1]) (Py3)")
    }

    static func persistEngineHintAndStripShell(in gameRoot: URL) -> Int64 {
        let fm = FileManager.default
        let (ver, reason) = detectEngine(for: gameRoot)
        if let hData = try? JSONEncoder().encode(PersistedEngineHint(engine: ver, reason: reason)) {
            try? hData.write(to: gameRoot.appendingPathComponent(AppPaths.engineHintFilename), options: .atomic)
        }

        var freed: Int64 = 0
        for dName in ["lib", "renpy", "recovery-metadata"] {
            let dirURL = gameRoot.appendingPathComponent(dName, isDirectory: true)
            if fm.fileExists(atPath: dirURL.path) {
                let sz = AppPaths.directorySize(at: dirURL)
                if (try? fm.removeItem(at: dirURL)) != nil { freed += sz }
            }
        }
        if let topFiles = try? fm.contentsOfDirectory(at: gameRoot, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
            for fileURL in topFiles {
                guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                if ["exe", "dll", "bat", "sh", "so", "pyd"].contains(fileURL.pathExtension.lowercased()) {
                    let sz = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    if (try? fm.removeItem(at: fileURL)) != nil { freed += sz }
                }
            }
        }
        return freed
    }

    static func parseTitleAndIcon(for gameRoot: URL) -> (String, URL?) {
        let gameDir = gameRoot.appendingPathComponent("game", isDirectory: true)
        var detectedTitle: String?
        var iconRelPath: String?

        let reportURL = gameRoot.appendingPathComponent("recovery-report.json")
        if let data = try? Data(contentsOf: reportURL, options: .mappedIfSafe),
           let headChunk = String(data: data.prefix(2048), encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #""title"\s*:\s*"([^"]+)""#),
           let m = regex.firstMatch(in: headChunk, range: NSRange(headChunk.startIndex..., in: headChunk)),
           let r = Range(m.range(at: 1), in: headChunk) {
            detectedTitle = String(headChunk[r])
        }

        for optFile in [
            gameDir.appendingPathComponent("tl/chinese/options.rpy"),
            gameDir.appendingPathComponent("tl/schinese/options.rpy"),
            gameDir.appendingPathComponent("options.rpy")
        ] {
            guard let text = try? String(contentsOf: optFile, encoding: .utf8) else { continue }
            if detectedTitle == nil {
                if optFile.path.contains("/tl/"),
                   let regex = try? NSRegularExpression(pattern: #"new\s+"([^"]+)""#),
                   let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let r = Range(m.range(at: 1), in: text) {
                    let c = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !c.isEmpty { detectedTitle = c }
                }
                if detectedTitle == nil,
                   let regex = try? NSRegularExpression(pattern: #"config\.name\s*=\s*(?:_\(\s*)?['"]([^'"]+)['"]"#),
                   let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let r = Range(m.range(at: 1), in: text) {
                    let c = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !c.isEmpty { detectedTitle = c }
                }
            }
            if iconRelPath == nil,
               let regex = try? NSRegularExpression(pattern: #"config\.window_icon\s*=\s*['"]([^'"]+)['"]"#),
               let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(m.range(at: 1), in: text) {
                iconRelPath = String(text[r])
            }
        }

        let finalTitle = (detectedTitle?.isEmpty == false) ? detectedTitle! : gameRoot.lastPathComponent
        var iconCandidates: [URL] = []
        if let rel = iconRelPath { iconCandidates.append(gameDir.appendingPathComponent(rel)) }
        iconCandidates.append(contentsOf: [
            gameDir.appendingPathComponent("gui/window_icon.png"),
            gameDir.appendingPathComponent("gui/icon.png"),
            gameRoot.appendingPathComponent("icon.png"),
            gameDir.appendingPathComponent("gui/main_menu.png")
        ])
        let resolvedIcon = iconCandidates.first { FileManager.default.fileExists(atPath: $0.path) }
        return (finalTitle, resolvedIcon)
    }
}
