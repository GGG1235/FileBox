import Foundation
import CoreFoundation
import IOKit.pwr_mgt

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
        "pdf", "txt", "doc", "docx", "dat", "bin", "bak", " delete", "del"
    ]

    // MARK: - Magic Bytes Sniffing

    func sniffMagicKind(at url: URL) -> ArchiveKind? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 32768), data.count >= 4 else { return nil }
        let bytes = [UInt8](data)

        // Check at offset 0 first, then scan first 32KB for SFX header
        let checkOffsets = [0] + stride(from: 512, to: min(bytes.count - 8, 32768), by: 512)
        for off in checkOffsets {
            guard off + 8 <= bytes.count else { break }
            // 7z: 37 7A BC AF 27 1C
            if bytes[off] == 0x37 && bytes[off+1] == 0x7A && bytes[off+2] == 0xBC &&
               bytes[off+3] == 0xAF && bytes[off+4] == 0x27 && bytes[off+5] == 0x1C {
                return .sevenZip
            }
            // RAR4 / RAR5: 52 61 72 21 1A 07
            if bytes[off] == 0x52 && bytes[off+1] == 0x61 && bytes[off+2] == 0x72 &&
               bytes[off+3] == 0x21 && bytes[off+4] == 0x1A && bytes[off+5] == 0x07 {
                return .rar
            }
            // ZIP: 50 4B 03 04 or 50 4B 05 06 or 50 4B 07 08
            if off == 0 && bytes[0] == 0x50 && bytes[1] == 0x4B &&
               (bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07) {
                return .zip
            }
        }
        // GZip / BZip2 / XZ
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
        let volumeIndex: Int? // 1-based
        let padWidth: Int
        let patternStyle: PatternStyle
        let strippedDisguise: Bool
    }

    private enum PatternStyle {
        case single
        case numericSplit(innerExt: String) // e.g. .7z.001 or .zip.001 or .001
        case partRar                        // e.g. .part1.rar / .part01.rar
        case oldRar                         // e.g. .rar + .r00, .r01
        case splitZip                       // e.g. .zip + .z01, .z02
    }

    func scanArchiveGroups(in urls: [URL], isExternal: Bool) -> [ArchiveGroup] {
        let fm = FileManager.default
        var candidateFiles: [URL] = []

        for u in urls {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    // Check if directory itself is already a Ren'Py game; if not, scan top-level files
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

        // Deduplicate by standardized file path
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

            // If single file with unknown extension and no magic match, skip non-archives
            if sorted.count == 1 && first.kindHint == nil && magic == nil {
                continue
            }

            let totalBytes = sorted.reduce(Int64(0)) { acc, item in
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

        // Strip trailing disguise extension if underneath looks like archive/split OR if magic matches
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

        // 1) .part01.rar / .part1.rar
        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.part0*([0-9]+)\.rar$"#, options: .caseInsensitive),
           let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let baseRange = Range(m.range(at: 1), in: name),
           let numRange = Range(m.range(at: 2), in: name) {
            let base = String(name[baseRange])
            let fullNumRange = Range(m.range(at: 0), in: name)!
            let partSegment = String(name[fullNumRange])
            let digitsCount = partSegment.components(separatedBy: ".part").last?.replacingOccurrences(of: ".rar", with: "", options: .caseInsensitive).count ?? 1
            let idx = Int(name[numRange]) ?? 1
            return ParsedVolume(
                url: url,
                groupKey: "\(dirPath)/\(base.lowercased())::partrar",
                baseTitle: base,
                kindHint: .rar,
                volumeIndex: idx,
                padWidth: digitsCount,
                patternStyle: .partRar,
                strippedDisguise: strippedDisguise
            )
        }

        // 2) .7z.001 / .zip.001 / .rar.001 / .tar.001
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
            return ParsedVolume(
                url: url,
                groupKey: "\(dirPath)/\(base.lowercased()).\(innerExt)::numsplit",
                baseTitle: base,
                kindHint: kind,
                volumeIndex: idx,
                padWidth: numStr.count,
                patternStyle: .numericSplit(innerExt: innerExt),
                strippedDisguise: strippedDisguise
            )
        }

        // 3) Old RAR split: .r00, .r01 ... paired with .rar
        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.r([0-9]{2,3})$"#, options: .caseInsensitive),
           let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let baseRange = Range(m.range(at: 1), in: name),
           let numRange = Range(m.range(at: 2), in: name) {
            let base = String(name[baseRange])
            let numStr = String(name[numRange])
            let idx = (Int(numStr) ?? 0) + 2 // .rar is vol 1, .r00 is vol 2
            return ParsedVolume(
                url: url,
                groupKey: "\(dirPath)/\(base.lowercased())::oldrar",
                baseTitle: base,
                kindHint: .rar,
                volumeIndex: idx,
                padWidth: numStr.count,
                patternStyle: .oldRar,
                strippedDisguise: strippedDisguise
            )
        }

        // 4) Split ZIP: .z01, .z02 ... paired with .zip (Note: in split zip, .z01 is vol 1, ..., .zip is last vol!)
        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.z([0-9]{2,3})$"#, options: .caseInsensitive),
           let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let baseRange = Range(m.range(at: 1), in: name),
           let numRange = Range(m.range(at: 2), in: name) {
            let base = String(name[baseRange])
            let numStr = String(name[numRange])
            let idx = Int(numStr) ?? 1
            return ParsedVolume(
                url: url,
                groupKey: "\(dirPath)/\(base.lowercased())::splitzip",
                baseTitle: base,
                kindHint: .zip,
                volumeIndex: idx,
                padWidth: numStr.count,
                patternStyle: .splitZip,
                strippedDisguise: strippedDisguise
            )
        }

        // 5) Standard single (or master volume of .r00 / .z01)
        if lower.hasSuffix(".rar") {
            let base = String(name.dropLast(4))
            // Check if sibling .r00 exists
            let r00 = url.deletingLastPathComponent().appendingPathComponent("\(base).r00")
            let r00Upper = url.deletingLastPathComponent().appendingPathComponent("\(base).R00")
            if FileManager.default.fileExists(atPath: r00.path) || FileManager.default.fileExists(atPath: r00Upper.path) {
                return ParsedVolume(
                    url: url,
                    groupKey: "\(dirPath)/\(base.lowercased())::oldrar",
                    baseTitle: base,
                    kindHint: .rar,
                    volumeIndex: 1,
                    padWidth: 2,
                    patternStyle: .oldRar,
                    strippedDisguise: strippedDisguise
                )
            }
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(lower)", baseTitle: base, kindHint: .rar, volumeIndex: 1, padWidth: 1, patternStyle: .single, strippedDisguise: strippedDisguise)
        }

        if lower.hasSuffix(".zip") {
            let base = String(name.dropLast(4))
            let z01 = url.deletingLastPathComponent().appendingPathComponent("\(base).z01")
            let z01Upper = url.deletingLastPathComponent().appendingPathComponent("\(base).Z01")
            if FileManager.default.fileExists(atPath: z01.path) || FileManager.default.fileExists(atPath: z01Upper.path) {
                // Count how many .zXX exist so .zip gets the final index
                var zCount = 1
                while FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(String(format: "%@.z%02d", base, zCount)).path) {
                    zCount += 1
                }
                return ParsedVolume(
                    url: url,
                    groupKey: "\(dirPath)/\(base.lowercased())::splitzip",
                    baseTitle: base,
                    kindHint: .zip,
                    volumeIndex: zCount,
                    padWidth: 2,
                    patternStyle: .splitZip,
                    strippedDisguise: strippedDisguise
                )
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

        // Disguised file check via magic bytes
        if let magic = sniffMagicKind(at: url) {
            let base = (name as NSString).deletingPathExtension
            return ParsedVolume(url: url, groupKey: "\(dirPath)/\(lower)", baseTitle: base.isEmpty ? name : base, kindHint: magic, volumeIndex: 1, padWidth: 1, patternStyle: .single, strippedDisguise: true)
        }

        return nil
    }

    private func expectedVolumeName(sample: ParsedVolume, index: Int) -> String {
        switch sample.patternStyle {
        case .partRar:
            return String(format: "%@.part%0*d.rar", sample.baseTitle, sample.padWidth, index)
        case .numericSplit(let innerExt):
            return String(format: "%@.%@.%0*d", sample.baseTitle, innerExt, sample.padWidth, index)
        case .oldRar:
            if index == 1 { return "\(sample.baseTitle).rar" }
            return String(format: "%@.r%0*d", sample.baseTitle, sample.padWidth, index - 2)
        case .splitZip:
            return String(format: "%@.z%0*d", sample.baseTitle, sample.padWidth, index)
        case .single:
            return sample.url.lastPathComponent
        }
    }

    // MARK: - ZIP Filename Encoding Detection (GB18030 / Shift-JIS / Big5)

    func detectZipCodePage(at url: URL) -> Int? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize), fileSize > 22 else { return nil }

        let tailSize = min(fileSize, 65557)
        try? fh.seek(toOffset: UInt64(fileSize - tailSize))
        guard let tailData = try? fh.readToEnd() else { return nil }
        let tail = [UInt8](tailData)

        // Locate End of Central Directory (0x06054b50)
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
                let hasHighBit = rawName.contains { $0 >= 0x80 }
                if hasHighBit && String(data: rawName, encoding: .utf8) == nil {
                    nonUtf8Samples.append(rawName)
                }
            }
            pos += 46 + nameLen + extraLen + commentLen
        }

        guard !nonUtf8Samples.isEmpty else { return nil }

        let candidates: [(codePage: Int, cfEnc: CFStringEncodings)] = [
            (936, .GB_18030_2000),
            (932, .shiftJIS),
            (950, .big5)
        ]

        var bestCP = 936
        var bestScore = -1

        for (cp, cfEnc) in candidates {
            let nsEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEnc.rawValue))
            let encoding = String.Encoding(rawValue: nsEnc)
            var score = 0
            for sample in nonUtf8Samples {
                if let decoded = String(data: sample, encoding: encoding) {
                    score += 10
                    for scalar in decoded.unicodeScalars {
                        let v = scalar.value
                        if (0x4E00...0x9FFF).contains(v) { score += 3 } // Common Hanzi/Kanji
                        else if (0x3040...0x30FF).contains(v) && cp == 932 { score += 5 } // Hiragana/Katakana
                        else if v == 0xFFFD || v < 0x20 { score -= 8 }
                    }
                } else {
                    score -= 20
                }
            }
            if score > bestScore {
                bestScore = score
                bestCP = cp
            }
        }
        return bestCP
    }

    // MARK: - Normalized Symlink Workspace for Disguised Split Volumes

    private func prepareInputURL(for group: ArchiveGroup, tempRoot: URL) throws -> URL {
        // For Split ZIP (.z01 + .zip), 7zz expects the .z01 or .zip path depending on format; for .zip + .z01, 7zz opens .zip or .z01
        if !group.isDisguised {
            if group.kind == .zip {
                if let zipMaster = group.volumeURLs.first(where: { $0.pathExtension.lowercased() == "zip" }) {
                    return zipMaster
                }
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
                let desiredExt: String = {
                    switch group.kind {
                    case .sevenZip: return "7z"
                    case .rar: return "rar"
                    case .zip: return "zip"
                    case .generic: return curExt.isEmpty ? "tar" : curExt
                    }
                }()
                if curExt != desiredExt {
                    cleanName += ".\(desiredExt)"
                }
            }
            let linkURL = linksDir.appendingPathComponent(cleanName)
            try? FileManager.default.removeItem(at: linkURL)
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: volURL)
            if volURL == group.primaryURL {
                mappedPrimary = linkURL
            }
        }
        return mappedPrimary ?? group.primaryURL
    }

    // MARK: - Probe & Silent Password Auto-Trial

    func probeArchive(group: ArchiveGroup, savedPasswords: [String]) -> ArchiveProbeResult {
        if !group.missingVolumeNames.isEmpty {
            return .missingVolumes(group.missingVolumeNames)
        }

        let probeTmp = AppPaths.runDir.appendingPathComponent("probe_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: probeTmp) }

        guard let targetURL = try? prepareInputURL(for: group, tempRoot: probeTmp) else {
            return .failed("无法准备压缩包读取路径")
        }

        // First probe without password
        let noPassCheck = testPassword(kind: group.kind, archiveURL: targetURL, password: nil)
        switch noPassCheck {
        case .ok(let totalSize):
            return .ready(uncompressedBytes: totalSize)
        case .wrongPassword:
            // Try saved passwords silently!
            for pw in savedPasswords where !pw.isEmpty {
                if case .ok(let sz) = testPassword(kind: group.kind, archiveURL: targetURL, password: pw) {
                    return .unlockedWithSavedPassword(password: pw, uncompressedBytes: sz)
                }
            }
            return .requiresPassword
        case .error(let msg):
            return .failed(msg)
        }
    }

    private enum PasswordCheckStatus {
        case ok(Int64)
        case wrongPassword
        case error(String)
    }

    private func testPassword(kind: ArchiveKind, archiveURL: URL, password: String?) -> PasswordCheckStatus {
        let pwArg = password.map { "-p\($0)" } ?? "-p-"

        if kind == .rar {
            let (code, out) = runQuickProcess(
                executable: AppPaths.unrarBin,
                args: ["lt", "-y", pwArg, archiveURL.path]
            )
            let lower = out.lowercased()
            if code != 0 {
                if lower.contains("password") || lower.contains("encrypted") || code == 11 || code == 3 {
                    return .wrongPassword
                }
                return .error("RAR 校验失败 (code \(code))")
            }
            // Check if entries have encrypted data flag '*'
            var totalBytes: Int64 = 0
            var hasEncryptedData = false
            var smallestEntry: String?
            var smallestSize: Int64 = Int64.max
            var currentName: String?

            for line in out.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("Name: ") {
                    currentName = String(trimmed.dropFirst(6))
                } else if trimmed.hasPrefix("Size: "), let sz = Int64(trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)) {
                    totalBytes += sz
                    if sz > 0 && sz < smallestSize, let cn = currentName {
                        smallestSize = sz
                        smallestEntry = cn
                    }
                } else if trimmed.hasPrefix("Flags: ") && trimmed.contains("encrypted") {
                    hasEncryptedData = true
                }
            }

            if hasEncryptedData {
                if password == nil { return .wrongPassword }
                var tArgs = ["t", "-y", pwArg, archiveURL.path]
                if let se = smallestEntry { tArgs.append(se) }
                let (tCode, _) = runQuickProcess(executable: AppPaths.unrarBin, args: tArgs)
                return tCode == 0 ? .ok(totalBytes) : .wrongPassword
            }
            return .ok(totalBytes)
        } else {
            // 7zz handles 7z, zip, split .001, tar, etc.
            let (code, out) = runQuickProcess(
                executable: AppPaths.sevenZipBin,
                args: ["l", "-slt", "-y", pwArg, archiveURL.path]
            )
            let lower = out.lowercased()
            if code != 0 {
                if lower.contains("wrong password") || lower.contains("can not open encrypted archive") || lower.contains("encrypted") {
                    return .wrongPassword
                }
                return .error("压缩包读取失败 (code \(code))")
            }

            var totalBytes: Int64 = 0
            var hasEncryptedEntry = false
            var smallestPath: String?
            var smallestSize: Int64 = Int64.max

            var curPath: String?
            var curIsFolder = false

            for line in out.components(separatedBy: .newlines) {
                if line.hasPrefix("Path = ") {
                    curPath = String(line.dropFirst(7))
                    curIsFolder = false
                } else if line.hasPrefix("Folder = +") {
                    curIsFolder = true
                } else if line.hasPrefix("Size = "), let sz = Int64(line.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
                    if !curIsFolder {
                        totalBytes += sz
                        if sz > 0 && sz < smallestSize, let cp = curPath {
                            smallestSize = sz
                            smallestPath = cp
                        }
                    }
                } else if line.hasPrefix("Encrypted = +") {
                    hasEncryptedEntry = true
                }
            }

            if hasEncryptedEntry {
                if password == nil { return .wrongPassword }
                var tArgs = ["t", "-y", pwArg, archiveURL.path]
                if let sp = smallestPath { tArgs.append(sp) }
                let (tCode, tOut) = runQuickProcess(executable: AppPaths.sevenZipBin, args: tArgs)
                if tCode != 0 || tOut.lowercased().contains("wrong password") {
                    return .wrongPassword
                }
            }
            return .ok(totalBytes)
        }
    }

    // MARK: - Full Streaming Extraction + Space Check + Sleep Guard + Nested Relay

    final class CancellationToken {
        var isCancelled = false
        weak var activeProcess: Process?

        func cancel() {
            isCancelled = true
            activeProcess?.terminate()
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
        try? FileManager.default.createDirectory(at: targetLibraryDir, withIntermediateDirectories: true)

        // 1. Disk free space pre-check on target library volume
        if uncompressedEstimate > 0,
           let vals = try? targetLibraryDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let freeBytes = vals.volumeAvailableCapacityForImportantUsage {
            let required = Int64(Double(uncompressedEstimate) * 1.05)
            if freeBytes < required {
                let needStr = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
                let freeStr = ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)
                throw NSError(domain: "FileBox", code: 101, userInfo: [
                    NSLocalizedDescriptionKey: "目标游戏库磁盘剩余空间不足：解压约需 \(needStr)，当前可用 \(freeStr)。"
                ])
            }
        }

        // 2. Prevent idle display/system sleep during heavy extraction
        var assertionID: IOPMAssertionID = 0
        let reason = "FileBox Archive Extraction" as CFString
        let sleepCreated = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &assertionID
        )
        defer {
            if sleepCreated == kIOReturnSuccess {
                IOPMAssertionRelease(assertionID)
            }
        }

        let stagingDir = targetLibraryDir.appendingPathComponent(".extract_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        var keepStagingForNestedPrompt = false
        defer {
            if !keepStagingForNestedPrompt {
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }

        try runSingleLayerExtraction(
            group: group,
            password: password,
            destination: stagingDir,
            token: token,
            onProgress: onProgress
        )

        // Remove temporary symlink helper folder before scanning extracted content
        try? FileManager.default.removeItem(at: stagingDir.appendingPathComponent(".input_links"))

        // 3. Check for Ren'Py games OR nested ("套娃") archives up to 3 layers
        var currentDir = stagingDir
        var candidatePasswords = [String]()
        if let pw = password, !pw.isEmpty { candidatePasswords.append(pw) }
        for sp in savedPasswords where !candidatePasswords.contains(sp) {
            candidatePasswords.append(sp)
        }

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

            // Look for nested archives inside currentDir
            let innerItems = collectAllFiles(inside: currentDir)
            let innerGroups = scanArchiveGroups(in: innerItems, isExternal: false)
            guard let firstInner = innerGroups.first else {
                break
            }

            onProgress(0.02, "检测到第 \(layer + 1) 层嵌套压缩包：\(firstInner.baseTitle)，正在接力解压…")
            let innerProbe = probeArchive(group: firstInner, savedPasswords: candidatePasswords)

            let nextLayerDir = stagingDir.appendingPathComponent("_layer_\(layer)", isDirectory: true)
            try FileManager.default.createDirectory(at: nextLayerDir, withIntermediateDirectories: true)

            switch innerProbe {
            case .ready:
                try runSingleLayerExtraction(group: firstInner, password: nil, destination: nextLayerDir, token: token, onProgress: onProgress)
                for v in firstInner.volumeURLs { try? FileManager.default.removeItem(at: v) }
                currentDir = nextLayerDir
            case .unlockedWithSavedPassword(let matchedPW, _):
                try runSingleLayerExtraction(group: firstInner, password: matchedPW, destination: nextLayerDir, token: token, onProgress: onProgress)
                for v in firstInner.volumeURLs { try? FileManager.default.removeItem(at: v) }
                currentDir = nextLayerDir
            case .requiresPassword:
                keepStagingForNestedPrompt = true
                return .nestedNeedsPassword(nestedGroup: firstInner, stagingDir: stagingDir)
            case .missingVolumes(let missing):
                throw NSError(domain: "FileBox", code: 104, userInfo: [
                    NSLocalizedDescriptionKey: "内层分卷压缩包缺少分卷：\(missing.joined(separator: ", "))"
                ])
            case .failed(let msg):
                throw NSError(domain: "FileBox", code: 105, userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }

        throw NSError(domain: "FileBox", code: 106, userInfo: [
            NSLocalizedDescriptionKey: "解压完成，但未在包内找到标准 Ren'Py 游戏目录（含 game/ 文件夹）。"
        ])
    }

    private func runSingleLayerExtraction(
        group: ArchiveGroup,
        password: String?,
        destination: URL,
        token: CancellationToken,
        onProgress: @escaping (Double, String) -> Void
    ) throws {
        let inputURL = try prepareInputURL(for: group, tempRoot: destination)
        let pwArg = password.map { "-p\($0)" } ?? "-p-"

        let proc = Process()
        token.activeProcess = proc

        if group.kind == .rar {
            proc.executableURL = AppPaths.unrarBin
            proc.arguments = ["x", "-y", "-o+", pwArg, inputURL.path, destination.path + "/"]
        } else {
            proc.executableURL = AppPaths.sevenZipBin
            var args = ["x", "-y", "-bsp1", pwArg, "-o\(destination.path)"]
            if group.kind == .zip, let cp = detectZipCodePage(at: inputURL) {
                args.append("-mcp=\(cp)")
            }
            args.append(inputURL.path)
            proc.arguments = args
        }

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        var collectedTail = ""
        let lock = NSLock()

        pipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            lock.lock()
            collectedTail = String((collectedTail + chunk).suffix(4000))
            lock.unlock()

            // Parse percentage like " 45%"
            if let regex = try? NSRegularExpression(pattern: #"([0-9]{1,3})%"#),
               let matches = regex.matches(in: chunk, range: NSRange(chunk.startIndex..., in: chunk)).last,
               let r = Range(matches.range(at: 1), in: chunk),
               let pct = Double(chunk[r]) {
                let normalized = min(max(pct / 100.0, 0.0), 0.99)
                onProgress(normalized, "正在解压 \(group.baseTitle)… \(Int(pct))%")
            }
        }

        try proc.run()
        proc.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil

        if token.isCancelled {
            throw NSError(domain: "FileBox", code: -999, userInfo: [NSLocalizedDescriptionKey: "已取消解压，临时文件已自动清理。"])
        }

        if proc.terminationStatus != 0 {
            lock.lock()
            let errText = collectedTail.lowercased()
            lock.unlock()
            if errText.contains("wrong password") || errText.contains("password") || proc.terminationStatus == 11 {
                throw NSError(domain: "FileBox", code: 401, userInfo: [NSLocalizedDescriptionKey: "解压密码不正确，请重新核对密码。"])
            }
            throw NSError(domain: "FileBox", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "解压过程中出错（退出码 \(proc.terminationStatus)）。"
            ])
        }
        onProgress(1.0, "解压校验完成")
    }

    private func finalizeExtractedDirectory(
        extractedLayerDir: URL,
        fallbackTitle: String,
        sourceArchiveName: String,
        targetLibraryDir: URL,
        stripRedundantShell: Bool
    ) throws -> InstalledArchiveBundle {
        let fm = FileManager.default
        let topItems = (try? fm.contentsOfDirectory(
            at: extractedLayerDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        // If the archive unpacked into a single top-level folder, move that whole folder;
        // otherwise move the entire layer directory as `<fallbackTitle>` so nothing from the archive is lost.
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
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var files: [URL] = []
        for case let u as URL in enumerator {
            if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                files.append(u)
            }
        }
        return files
    }

    private func runQuickProcess(executable: URL, args: [String]) -> (Int32, String) {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let str = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            return (proc.terminationStatus, str)
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
