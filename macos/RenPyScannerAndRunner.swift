import Foundation
import Compression
import AppKit

enum RenPyScanner {

    static func findGameRoots(inside rootDir: URL) -> [URL] {
        let fm = FileManager.default
        if isValidGameRoot(rootDir) {
            return [rootDir]
        }

        var results: [URL] = []
        guard let children = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }

        for child in children {
            guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let name = child.lastPathComponent.lowercased()
            if name == "renpy" || name == "lib" || name.hasPrefix(".input_links") { continue }
            if isValidGameRoot(child) {
                results.append(child)
            } else {
                // Recurse up to 3 levels deep for nested folders
                results.append(contentsOf: findGameRootsDepth(inside: child, depth: 1, maxDepth: 3))
            }
        }
        return results
    }

    private static func findGameRootsDepth(inside dir: URL, depth: Int, maxDepth: Int) -> [URL] {
        guard depth <= maxDepth else { return [] }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var found: [URL] = []
        for child in children {
            guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let name = child.lastPathComponent.lowercased()
            if name == "renpy" || name == "lib" || name == "game" { continue }
            if isValidGameRoot(child) {
                found.append(child)
            } else {
                found.append(contentsOf: findGameRootsDepth(inside: child, depth: depth + 1, maxDepth: maxDepth))
            }
        }
        return found
    }

    static func isValidGameRoot(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let gameDir = dir.appendingPathComponent("game", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: gameDir.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        guard let enumerator = fm.enumerator(at: gameDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return false
        }
        var count = 0
        for case let fileURL as URL in enumerator {
            count += 1
            let ext = fileURL.pathExtension.lowercased()
            if ["rpy", "rpyc", "rpa", "rpym", "rpymc"].contains(ext) {
                return true
            }
            if count > 400 { break }
        }
        return false
    }

    // MARK: - 3-Tier Engine Version Detection (+ Persisted Hint Before Shell Stripping)

    static func detectEngine(for gameRoot: URL) -> (EngineVersion, String) {
        let fm = FileManager.default
        let hintURL = gameRoot.appendingPathComponent(AppPaths.engineHintFilename)
        if let hData = try? Data(contentsOf: hintURL),
           let hint = try? JSONDecoder().decode(PersistedEngineHint.self, from: hData) {
            return (hint.engine, hint.reason)
        }

        let gameDir = gameRoot.appendingPathComponent("game", isDirectory: true)

        // Tier 1A: renpy/vc_version.py
        let vcFile = gameRoot.appendingPathComponent("renpy/vc_version.py")
        if let content = try? String(contentsOf: vcFile, encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #"version\s*=\s*['"]([0-9]+)\.([0-9]+)"#),
           let m = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
           let majorRange = Range(m.range(at: 1), in: content),
           let minorRange = Range(m.range(at: 2), in: content),
           let major = Int(content[majorRange]) {
            let verStr = "\(major).\(content[minorRange])"
            return major <= 7 ? (.renpy7, "随包引擎 vc_version (\(verStr))") : (.renpy8, "随包引擎 vc_version (\(verStr))")
        }

        // Tier 1B: lib/ folder structure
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

        // Tier 2: game/script_version.txt
        let svFile = gameDir.appendingPathComponent("script_version.txt")
        if let svContent = try? String(contentsOf: svFile, encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #"\(\s*([0-9]+)\s*,\s*([0-9]+)"#),
           let m = regex.firstMatch(in: svContent, range: NSRange(svContent.startIndex..., in: svContent)),
           let majorRange = Range(m.range(at: 1), in: svContent),
           let minorRange = Range(m.range(at: 2), in: svContent),
           let major = Int(svContent[majorRange]) {
            let verStr = "\(major).\(svContent[minorRange])"
            return major <= 7 ? (.renpy7, "script_version (\(verStr))") : (.renpy8, "script_version (\(verStr))")
        }

        // Tier 3A: Inspect .rpyc binary slot pickle protocol
        if let enumerator = fm.enumerator(at: gameDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                if fileURL.pathExtension.lowercased() == "rpyc" {
                    if let detected = inspectRpycVersion(at: fileURL) {
                        return detected
                    }
                    break
                }
            }
        }

        // Tier 3B: Inspect .rpy source syntax for Python 2 print statements
        if let enumerator = fm.enumerator(at: gameDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            var checked = 0
            for case let fileURL as URL in enumerator {
                if fileURL.pathExtension.lowercased() == "rpy" {
                    checked += 1
                    if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                        if text.contains("xrange(") || text.contains(".iteritems()") {
                            return (.renpy7, "源码语法特征 (Python 2)")
                        }
                    }
                    if checked >= 8 { break }
                }
            }
        }

        return (.renpy8, "默认标准引擎 (Ren'Py 8)")
    }

    /// Persists the detected Ren'Py engine version into `.filebox_engine.json` and strips redundant Windows/Linux/SDK shell files.
    /// Returns total bytes freed.
    static func persistEngineHintAndStripShell(in gameRoot: URL) -> Int64 {
        let fm = FileManager.default
        let (ver, reason) = detectEngine(for: gameRoot)
        let hint = PersistedEngineHint(engine: ver, reason: reason)
        if let hData = try? JSONEncoder().encode(hint) {
            try? hData.write(to: gameRoot.appendingPathComponent(AppPaths.engineHintFilename), options: .atomic)
        }

        var freed: Int64 = 0
        let removableDirs = ["lib", "renpy", "recovery-metadata"]
        for dName in removableDirs {
            let dirURL = gameRoot.appendingPathComponent(dName, isDirectory: true)
            if fm.fileExists(atPath: dirURL.path) {
                let sz = AppPaths.directorySize(at: dirURL)
                if (try? fm.removeItem(at: dirURL)) != nil {
                    freed += sz
                }
            }
        }

        if let topFiles = try? fm.contentsOfDirectory(at: gameRoot, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
            for fileURL in topFiles {
                guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let ext = fileURL.pathExtension.lowercased()
                if ["exe", "dll", "bat", "sh", "so", "pyd"].contains(ext) {
                    let sz = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    if (try? fm.removeItem(at: fileURL)) != nil {
                        freed += sz
                    }
                }
            }
        }
        return freed
    }

    private static func inspectRpycVersion(at url: URL) -> (EngineVersion, String)? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 34 else { return nil }
        let magic = String(data: data.prefix(10), encoding: .ascii)
        guard magic == "RENPY RPC2" else {
            // Legacy RPC1 format from Ren'Py 6.x
            return (.renpy7, "旧版字节码格式 (RPC1)")
        }
        let bytes = [UInt8](data.prefix(64))
        // Slot table starts at offset 10: uint32 big-endian (slot, start, length)
        let start = Int((UInt32(bytes[14]) << 24) | (UInt32(bytes[15]) << 16) | (UInt32(bytes[16]) << 8) | UInt32(bytes[17]))
        let length = Int((UInt32(bytes[18]) << 24) | (UInt32(bytes[19]) << 16) | (UInt32(bytes[20]) << 8) | UInt32(bytes[21]))
        guard start > 0, length > 4, start + min(length, 4096) <= data.count else { return nil }

        // Skip 2-byte zlib header (0x78 0x9C / 0xDA / 0x01) for raw deflate
        let slice = data.subdata(in: (start + 2)..<min(start + length, start + 4096))
        var dst = [UInt8](repeating: 0, count: 512)
        let decodedCount = slice.withUnsafeBytes { srcPtr -> Int in
            guard let base = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(&dst, 512, base, slice.count, nil, COMPRESSION_ZLIB)
        }
        guard decodedCount >= 2, dst[0] == 0x80 else { return nil }
        let proto = dst[1]
        if proto <= 2 {
            return (.renpy7, "字节码协议特征 (Pickle v\(proto) / Py2)")
        } else {
            return (.renpy8, "字节码协议特征 (Pickle v\(proto) / Py3)")
        }
    }

    // MARK: - Title & Icon Extraction

    static func parseTitleAndIcon(for gameRoot: URL) -> (String, URL?) {
        let gameDir = gameRoot.appendingPathComponent("game", isDirectory: true)
        var detectedTitle: String?
        var iconRelPath: String?

        // 1. Check recovery-report.json if present
        let reportURL = gameRoot.appendingPathComponent("recovery-report.json")
        if let data = try? Data(contentsOf: reportURL, options: .mappedIfSafe),
           let headChunk = String(data: data.prefix(2048), encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #""title"\s*:\s*"([^"]+)""#),
           let m = regex.firstMatch(in: headChunk, range: NSRange(headChunk.startIndex..., in: headChunk)),
           let r = Range(m.range(at: 1), in: headChunk) {
            detectedTitle = String(headChunk[r])
        }

        // 2. Check Chinese translation options.rpy first, then base options.rpy
        let optionCandidates = [
            gameDir.appendingPathComponent("tl/chinese/options.rpy"),
            gameDir.appendingPathComponent("tl/schinese/options.rpy"),
            gameDir.appendingPathComponent("options.rpy")
        ]

        for optFile in optionCandidates {
            guard let text = try? String(contentsOf: optFile, encoding: .utf8) else { continue }
            if detectedTitle == nil {
                // Match: new "..." after old "..." or define config.name = _("...")
                if optFile.path.contains("/tl/"),
                   let regex = try? NSRegularExpression(pattern: #"new\s+"([^"]+)""#),
                   let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let r = Range(m.range(at: 1), in: text) {
                    let candidate = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty { detectedTitle = candidate }
                }
                if detectedTitle == nil,
                   let regex = try? NSRegularExpression(pattern: #"config\.name\s*=\s*(?:_\(\s*)?['"]([^'"]+)['"]"#),
                   let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let r = Range(m.range(at: 1), in: text) {
                    let candidate = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty { detectedTitle = candidate }
                }
            }
            if iconRelPath == nil,
               let regex = try? NSRegularExpression(pattern: #"config\.window_icon\s*=\s*['"]([^'"]+)['"]"#),
               let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(m.range(at: 1), in: text) {
                iconRelPath = String(text[r])
            }
        }

        let fallbackTitle = gameRoot.lastPathComponent
        let finalTitle = (detectedTitle?.isEmpty == false) ? detectedTitle! : fallbackTitle

        // Resolve icon image URL
        var iconCandidates: [URL] = []
        if let rel = iconRelPath {
            iconCandidates.append(gameDir.appendingPathComponent(rel))
        }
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

// MARK: - Game Process & Control Bridge

final class ActiveGameSession: ObservableObject {
    let gameID: String
    @Published var gameTitle: String
    @Published var engineVersion: EngineVersion
    @Published var isMuted: Bool
    let process: Process
    let ctrlFileURL: URL
    let ctrlToken: String

    init(gameID: String, gameTitle: String, engineVersion: EngineVersion, isMuted: Bool, process: Process, ctrlFileURL: URL, ctrlToken: String) {
        self.gameID = gameID
        self.gameTitle = gameTitle
        self.engineVersion = engineVersion
        self.isMuted = isMuted
        self.process = process
        self.ctrlFileURL = ctrlFileURL
        self.ctrlToken = ctrlToken
    }

    func sendCommand(_ cmd: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            guard let portStr = try? String(contentsOf: self.ctrlFileURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                  let port = UInt16(portStr) else {
                if cmd == "QUIT" || cmd == "SNAPSHOT_QUIT" {
                    self.process.terminate()
                }
                return
            }

            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            defer { close(fd) }

            var tv = timeval(tv_sec: 0, tv_usec: 300_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let payload = "\(self.ctrlToken):\(cmd)"
            payload.withCString { cstr in
                withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        _ = sendto(fd, cstr, strlen(cstr), 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            var buf = [UInt8](repeating: 0, count: 128)
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0, let reply = String(bytes: buf.prefix(n), encoding: .utf8) {
                if reply.hasPrefix("MUTED:") {
                    let mutedState = reply.contains("1")
                    DispatchQueue.main.async {
                        self.isMuted = mutedState
                    }
                }
            }
        }
    }
}
