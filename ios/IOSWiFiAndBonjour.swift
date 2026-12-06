import Foundation
import UIKit
import Darwin

struct DiscoveredLANHost: Identifiable, Hashable {
    let id: String
    let name: String
    let urlString: String
}

final class BonjourHostBrowser: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published var discoveredHosts: [DiscoveredLANHost] = []

    private let browser = NetServiceBrowser()
    private var resolvingServices: [NetService] = []

    static let directSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 6.0
        cfg.timeoutIntervalForResource = 15.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    override init() {
        super.init()
        browser.delegate = self
    }

    func startBrowsing() {
        discoveredHosts.removeAll()
        resolvingServices.removeAll()
        browser.stop()
        browser.searchForServices(ofType: "_filebox._tcp.", inDomain: "local.")
    }

    func stopBrowsing() {
        browser.stop()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        service.delegate = self
        resolvingServices.append(service)
        service.resolve(withTimeout: 5.0)
    }

    private static func localActiveSubnets() -> [String] {
        var prefixes: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("ap") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                                   &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: hostname)
                        let parts = ip.split(separator: ".")
                        if parts.count == 4 && !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                            prefixes.append("\(parts[0]).\(parts[1]).\(parts[2]).")
                        }
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return prefixes
    }

    private static func scoreCandidateIP(_ ip: String, localSubnets: [String]) -> Int {
        if ip.hasPrefix("127.") || ip.hasPrefix("0.") || ip.hasPrefix("169.254.") || ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") {
            return -1
        }
        if localSubnets.contains(where: { ip.hasPrefix($0) }) {
            return 100
        }
        if ip.hasPrefix("172.20.10.") {
            // iPhone / iPad Personal Hotspot subnet
            return 95
        }
        if ip.hasPrefix("192.168.") {
            return 90
        }
        let parts = ip.split(separator: ".")
        if parts.count == 4, parts[0] == "172", let second = Int(parts[1]), (16...31).contains(second) {
            return 85
        }
        if ip.hasPrefix("10.") {
            return 80
        }
        return 20
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender.port > 0 else { return }
        let port = sender.port
        let hostName = sender.name
        let localSubnets = Self.localActiveSubnets()

        var candidates: [String] = []
        if let txtData = sender.txtRecordData() {
            let dict = NetService.dictionary(fromTXTRecord: txtData)
            if let ipBytes = dict["lan_ip"], let txtIP = String(data: ipBytes, encoding: .utf8), !txtIP.isEmpty {
                candidates.append(txtIP)
            }
        }
        if let addresses = sender.addresses {
            for addrData in addresses {
                let ipStr: String? = addrData.withUnsafeBytes { rawPtr in
                    guard let sa = rawPtr.bindMemory(to: sockaddr.self).baseAddress else { return nil }
                    if sa.pointee.sa_family == sa_family_t(AF_INET) {
                        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                            return String(cString: hostname)
                        }
                    }
                    return nil
                }
                if let ip = ipStr, !candidates.contains(ip) {
                    candidates.append(ip)
                }
            }
        }

        let ranked = candidates
            .map { ($0, Self.scoreCandidateIP($0, localSubnets: localSubnets)) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }

        guard let topIP = ranked.first else { return }

        if ranked.count == 1 {
            let url = "http://\(topIP):\(port)"
            publishHost(DiscoveredLANHost(id: hostName, name: hostName, urlString: url))
            return
        }

        // Immediately publish highest-ranked LAN/Hotspot IP, then verify reachability across candidates in parallel!
        let initialURL = "http://\(topIP):\(port)"
        publishHost(DiscoveredLANHost(id: hostName, name: hostName, urlString: initialURL))

        for ip in ranked {
            let testURLStr = "http://\(ip):\(port)"
            guard let probeURL = URL(string: "\(testURLStr)/api/list") else { continue }
            var req = URLRequest(url: probeURL)
            req.timeoutInterval = 1.8
            Self.directSession.dataTask(with: req) { [weak self] _, resp, err in
                if err == nil, let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    self?.publishHost(DiscoveredLANHost(id: hostName, name: hostName, urlString: testURLStr))
                }
            }.resume()
        }
    }

    private func publishHost(_ host: DiscoveredLANHost) {
        DispatchQueue.main.async {
            if let idx = self.discoveredHosts.firstIndex(where: { $0.id == host.id || $0.name == host.name }) {
                self.discoveredHosts[idx] = host
            } else {
                self.discoveredHosts.append(host)
            }
        }
    }
}

final class WiFiTransferServer: NSObject, ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var serverURLString = ""
    @Published private(set) var activeUploadStatus: String?

    private var listenFD: Int32 = -1
    private var acceptQueue: DispatchQueue?
    private var netService: NetService?

    var onUploadCompleted: (() -> Void)?
    var onRemoteSnapshotUpdated: (() -> Void)?
    var gamesProvider: (() -> [GameEntry])?

    func start(preferredPort: UInt16 = 8680) {
        guard !isRunning else { return }

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var boundPort: UInt16 = 0
        for candidate in [preferredPort, 8681, 8688, 0] {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidate.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY.bigEndian

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindRes == 0 {
                var actualAddr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &actualAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        getsockname(fd, saPtr, &len)
                    }
                }
                boundPort = UInt16(bigEndian: actualAddr.sin_port)
                break
            }
        }

        guard boundPort > 0, listen(fd, 32) == 0 else {
            close(fd)
            return
        }

        self.listenFD = fd
        let ip = Self.localLANIPAddress() ?? "127.0.0.1"
        let deviceName = UIDevice.current.name

        DispatchQueue.main.async {
            self.isRunning = true
            self.serverURLString = "http://\(ip):\(boundPort)"
            UIApplication.shared.isIdleTimerDisabled = true
            let ns = NetService(domain: "local.", type: "_filebox._tcp.", name: deviceName, port: Int32(boundPort))
            if ip != "127.0.0.1" {
                let txt = NetService.data(fromTXTRecord: ["lan_ip": Data(ip.utf8)])
                ns.setTXTRecord(txt)
            }
            ns.publish()
            self.netService = ns
        }

        let q = DispatchQueue(label: "local.filebox.ios.wifiserver", qos: .userInitiated, attributes: .concurrent)
        self.acceptQueue = q
        q.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
    }

    func stop() {
        guard isRunning else { return }
        netService?.stop()
        netService = nil
        if listenFD >= 0 {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            listenFD = -1
        }
        DispatchQueue.main.async {
            self.isRunning = false
            self.serverURLString = ""
            self.activeUploadStatus = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func acceptLoop(fd: Int32) {
        while listenFD == fd {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    accept(fd, saPtr, &len)
                }
            }
            if clientFD < 0 { break }
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            acceptQueue?.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        var headerData = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let delimiter = Data([13, 10, 13, 10])
        var headerEndRange: Range<Data.Index>?

        while headerData.count < 65536 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { return }
            headerData.append(buf, count: n)
            if let r = headerData.range(of: delimiter) {
                headerEndRange = r
                break
            }
        }

        guard let endRange = headerEndRange,
              let headerStr = String(data: headerData.subdata(in: 0..<endRange.lowerBound), encoding: .utf8) else {
            return
        }

        let bodyRemainder = headerData.subdata(in: endRange.upperBound..<headerData.count)
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let reqParts = requestLine.split(separator: " ")
        guard reqParts.count >= 2 else { return }

        let method = String(reqParts[0]).uppercased()
        let rawTarget = String(reqParts[1])

        var contentLength: Int64 = 0
        var rangeHeader: String? = nil
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                contentLength = Int64(val) ?? 0
            } else if lower.hasPrefix("range:") {
                rangeHeader = line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
            }
        }

        guard let urlComp = URLComponents(string: "http://localhost\(rawTarget)") else { return }
        let path = urlComp.path

        if method == "GET" && (path == "/" || path == "/index.html") {
            sendResponse(fd: fd, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(buildWebPageHTML().utf8))
        } else if method == "GET" && path == "/api/list" {
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json; charset=utf-8", body: Data(buildStatusJSON().utf8))
        } else if method == "PUT" && path == "/api/upload" {
            let rawName = urlComp.queryItems?.first(where: { $0.name == "name" })?.value ?? "upload.bin"
            let cleanName = (rawName as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_")
            handleStreamingUpload(fd: fd, fileName: cleanName, contentLength: contentLength, initialChunk: bodyRemainder)
        } else if method == "GET" && path == "/api/save-zip" {
            if let saveID = urlComp.queryItems?.first(where: { $0.name == "id" })?.value {
                handleSaveZipDownload(fd: fd, saveID: saveID)
            } else {
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "text/plain", body: Data("Missing id".utf8))
            }
        } else if method == "GET" && path == "/api/remote/games" {
            handleRemoteGamesList(fd: fd)
        } else if method == "GET" && path == "/api/remote/icon" {
            let gid = urlComp.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            handleRemoteGameIcon(fd: fd, gameID: gid)
        } else if method == "GET" && path == "/api/remote/manifest" {
            let gid = urlComp.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            handleRemoteManifest(fd: fd, gameID: gid)
        } else if method == "GET" && path == "/api/remote/file" {
            let gid = urlComp.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            let relPath = urlComp.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
            handleRemoteAssetStream(fd: fd, gameID: gid, relPath: relPath, rangeHeader: rangeHeader)
        } else if method == "GET" && path == "/api/remote/saves-list" {
            let gid = urlComp.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            handleRemoteSavesList(fd: fd, gameID: gid)
        } else if method == "GET" && path == "/api/remote/save-file" {
            let gid = urlComp.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            let name = urlComp.queryItems?.first(where: { $0.name == "name" })?.value ?? ""
            handleRemoteSaveGet(fd: fd, gameID: gid, fileName: name)
        } else if method == "PUT" && path == "/api/remote/save-file" {
            let gid = urlComp.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            let name = urlComp.queryItems?.first(where: { $0.name == "name" })?.value ?? ""
            handleRemoteSavePut(fd: fd, gameID: gid, fileName: name, contentLength: contentLength, initialChunk: bodyRemainder)
        } else {
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8))
        }
    }

    private func lookupPlayableGame(_ id: String) -> GameEntry? {
        let list = gamesProvider?() ?? []
        return list.first(where: { $0.id == id && $0.sourceExists })
    }

    private func handleRemoteGamesList(fd: Int32) {
        let list = (gamesProvider?() ?? []).filter { $0.sourceExists }
        let items: [RemoteGameItem] = list.map { g in
            RemoteGameItem(
                id: g.id,
                title: g.displayTitle,
                engineRaw: g.effectiveEngine.rawValue,
                gameBytes: g.gameBytes,
                hasSnapshot: g.hasSnapshot,
                hasIcon: g.iconURL != nil
            )
        }
        let body = (try? JSONEncoder().encode(items)) ?? Data("[]".utf8)
        sendResponse(fd: fd, status: "200 OK", contentType: "application/json; charset=utf-8", body: body)
    }

    private func handleRemoteGameIcon(fd: Int32, gameID: String) {
        guard let g = lookupPlayableGame(gameID),
              let iconURL = g.iconURL,
              let data = try? Data(contentsOf: iconURL) else {
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data())
            return
        }
        sendResponse(fd: fd, status: "200 OK", contentType: "image/png", body: data)
    }

    private func handleRemoteManifest(fd: Int32, gameID: String) {
        guard let g = lookupPlayableGame(gameID) else {
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Not found".utf8))
            return
        }
        let fm = FileManager.default
        let baseStd = g.gameDirURL.standardizedFileURL.path
        var files: [[String: Any]] = []

        if let enumerator = fm.enumerator(at: g.gameDirURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
            for case let fURL as URL in enumerator {
                guard let vals = try? fURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      vals.isRegularFile == true else { continue }
                let fullStd = fURL.standardizedFileURL.path
                guard fullStd.hasPrefix(baseStd + "/") else { continue }
                let rel = String(fullStd.dropFirst(baseStd.count + 1))
                files.append(["path": rel, "size": vals.fileSize ?? 0])
            }
        }
        let sdkFontsURL = g.rootURL.appendingPathComponent("sdk-fonts", isDirectory: true)
        let sdkFontsStd = sdkFontsURL.standardizedFileURL.path
        if let fEnum = fm.enumerator(at: sdkFontsURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
            for case let fURL as URL in fEnum {
                guard let vals = try? fURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      vals.isRegularFile == true else { continue }
                let fullStd = fURL.standardizedFileURL.path
                guard fullStd.hasPrefix(sdkFontsStd + "/") else { continue }
                let rel = "@sdk-fonts/" + String(fullStd.dropFirst(sdkFontsStd.count + 1))
                files.append(["path": rel, "size": vals.fileSize ?? 0])
            }
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["files": files])) ?? Data("{\"files\":[]}".utf8)
        sendResponse(fd: fd, status: "200 OK", contentType: "application/json; charset=utf-8", body: data)
    }

    private func handleRemoteAssetStream(fd: Int32, gameID: String, relPath: String, rangeHeader: String?) {
        guard let g = lookupPlayableGame(gameID), !relPath.contains("..") else {
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Forbidden".utf8))
            return
        }
        let targetURL: URL
        let allowedBaseStd: String
        if relPath.hasPrefix("@sdk-fonts/") {
            let sub = String(relPath.dropFirst("@sdk-fonts/".count))
            let sdkDir = g.rootURL.appendingPathComponent("sdk-fonts", isDirectory: true)
            allowedBaseStd = sdkDir.standardizedFileURL.path
            targetURL = sdkDir.appendingPathComponent(sub).standardizedFileURL
        } else {
            allowedBaseStd = g.gameDirURL.standardizedFileURL.path
            targetURL = g.gameDirURL.appendingPathComponent(relPath).standardizedFileURL
        }
        guard targetURL.path.hasPrefix(allowedBaseStd + "/"),
              let fileSizeInt = (try? targetURL.resourceValues(forKeys: [.fileSizeKey]).fileSize),
              let fh = try? FileHandle(forReadingFrom: targetURL) else {
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("File not found".utf8))
            return
        }
        defer { try? fh.close() }

        let totalSize = Int64(fileSizeInt)
        var startByte: Int64 = 0
        var endByte: Int64 = max(0, totalSize - 1)
        var isPartial = false

        if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes=") {
            let spec = rh.dropFirst(6)
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 {
                if let s = Int64(parts[0]) { startByte = s }
                if !parts[1].isEmpty, let e = Int64(parts[1]) { endByte = min(e, totalSize - 1) }
                if startByte <= endByte && startByte < totalSize { isPartial = true }
            }
        }

        let sendLen = (totalSize == 0) ? 0 : (endByte - startByte + 1)
        let header = isPartial
            ? "HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Range: bytes \(startByte)-\(endByte)/\(totalSize)\r\nContent-Length: \(sendLen)\r\nConnection: close\r\n\r\n"
            : "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: \(sendLen)\r\nConnection: close\r\n\r\n"
        sendAll(fd: fd, data: Data(header.utf8))

        if sendLen > 0 {
            try? fh.seek(toOffset: UInt64(startByte))
            var remaining = sendLen
            while remaining > 0 {
                let toRead = Int(min(remaining, 262144))
                guard let chunk = try? fh.read(upToCount: toRead), !chunk.isEmpty else { break }
                sendAll(fd: fd, data: chunk)
                remaining -= Int64(chunk.count)
            }
        }
    }

    private func handleRemoteSavesList(fd: Int32, gameID: String) {
        let safeID = (gameID as NSString).lastPathComponent
        let saveDir = AppPaths.savesDir.appendingPathComponent(safeID, isDirectory: true)
        var list: [[String: Any]] = []
        if let items = try? FileManager.default.contentsOfDirectory(at: saveDir, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) {
            for u in items {
                guard (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let fn = u.lastPathComponent
                if fn.hasSuffix(".save") || fn == "persistent" {
                    let mtime = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
                    list.append(["name": fn, "mtime": mtime])
                }
            }
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["files": list])) ?? Data("{\"files\":[]}".utf8)
        sendResponse(fd: fd, status: "200 OK", contentType: "application/json; charset=utf-8", body: body)
    }

    private func handleRemoteSaveGet(fd: Int32, gameID: String, fileName: String) {
        let safeID = (gameID as NSString).lastPathComponent
        let safeFn = (fileName as NSString).lastPathComponent
        let fp = AppPaths.savesDir.appendingPathComponent(safeID, isDirectory: true).appendingPathComponent(safeFn)
        guard let data = try? Data(contentsOf: fp) else {
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data())
            return
        }
        sendResponse(fd: fd, status: "200 OK", contentType: "application/octet-stream", body: data)
    }

    private func handleRemoteSavePut(fd: Int32, gameID: String, fileName: String, contentLength: Int64, initialChunk: Data) {
        let safeID = (gameID as NSString).lastPathComponent
        let safeFn = (fileName as NSString).lastPathComponent
        guard !safeID.isEmpty && !safeFn.isEmpty else {
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "text/plain", body: Data())
            return
        }
        let saveDir = AppPaths.savesDir.appendingPathComponent(safeID, isDirectory: true)
        try? FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        let tmp = saveDir.appendingPathComponent(".sync_\(UUID().uuidString)_\(safeFn)")
        let dst = saveDir.appendingPathComponent(safeFn)
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: tmp) else {
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "text/plain", body: Data())
            return
        }
        var received: Int64 = 0
        if !initialChunk.isEmpty {
            try? fh.write(contentsOf: initialChunk)
            received += Int64(initialChunk.count)
        }
        var buf = [UInt8](repeating: 0, count: 131072)
        while received < contentLength {
            let n = recv(fd, &buf, min(Int(contentLength - received), buf.count), 0)
            if n <= 0 { break }
            try? fh.write(contentsOf: Data(bytes: buf, count: n))
            received += Int64(n)
        }
        try? fh.close()
        if received >= contentLength {
            if safeFn.hasPrefix(AppPaths.snapshotSlotPrefix) && safeFn.hasSuffix(".save") {
                for old in AppPaths.snapshotFileURLs(in: saveDir) { try? FileManager.default.removeItem(at: old) }
            }
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.moveItem(at: tmp, to: dst)
            DispatchQueue.main.async { self.onRemoteSnapshotUpdated?() }
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8))
        } else {
            try? FileManager.default.removeItem(at: tmp)
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "text/plain", body: Data())
        }
    }

    private func handleStreamingUpload(fd: Int32, fileName: String, contentLength: Int64, initialChunk: Data) {
        AppPaths.ensureDirectories()
        let tempURL = AppPaths.importsDir.appendingPathComponent(".uploading_\(UUID().uuidString)_\(fileName)")
        let finalURL = AppPaths.importsDir.appendingPathComponent(fileName)

        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: tempURL) else {
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "text/plain", body: Data("Write error".utf8))
            return
        }

        var received: Int64 = 0
        if !initialChunk.isEmpty {
            try? fh.write(contentsOf: initialChunk)
            received += Int64(initialChunk.count)
        }

        var chunkBuf = [UInt8](repeating: 0, count: 262144)
        while received < contentLength {
            let toRead = min(Int(contentLength - received), chunkBuf.count)
            let n = recv(fd, &chunkBuf, toRead, 0)
            if n <= 0 { break }
            try? fh.write(contentsOf: Data(bytes: chunkBuf, count: n))
            received += Int64(n)
            if contentLength > 0 {
                let pct = Int((Double(received) / Double(contentLength)) * 100.0)
                DispatchQueue.main.async {
                    self.activeUploadStatus = "正在接收 \(fileName) (\(pct)%)"
                }
            }
        }
        try? fh.close()
        DispatchQueue.main.async { self.activeUploadStatus = nil }

        guard received == contentLength else {
            try? FileManager.default.removeItem(at: tempURL)
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "text/plain", body: Data("Incomplete".utf8))
            return
        }

        try? FileManager.default.removeItem(at: finalURL)
        try? FileManager.default.moveItem(at: tempURL, to: finalURL)
        DispatchQueue.main.async { self.onUploadCompleted?() }
        sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8))
    }

    private func handleSaveZipDownload(fd: Int32, saveID: String) {
        let safeID = (saveID as NSString).lastPathComponent
        let targetSaveDir = AppPaths.savesDir.appendingPathComponent(safeID, isDirectory: true)
        guard FileManager.default.fileExists(atPath: targetSaveDir.path) else {
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Not found".utf8))
            return
        }

        let tmpZip = AppPaths.runDir.appendingPathComponent("save_\(safeID)_\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: tmpZip) }

        _ = FBRun7zzInProcess(["a", "-tzip", "-y", tmpZip.path, targetSaveDir.path], nil)
        guard let zipData = try? Data(contentsOf: tmpZip) else {
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "text/plain", body: Data("Zip failed".utf8))
            return
        }

        let encodedName = "\(safeID)_saves.zip".addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "saves.zip"
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Disposition: attachment; filename*=UTF-8''\(encodedName)\r\nContent-Length: \(zipData.count)\r\nConnection: close\r\n\r\n"
        sendAll(fd: fd, data: Data(header.utf8))
        sendAll(fd: fd, data: zipData)
    }

    private func buildStatusJSON() -> String {
        let fm = FileManager.default
        let imports = (try? fm.contentsOfDirectory(at: AppPaths.importsDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        let importDicts: [[String: Any]] = imports.map { u in
            let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return ["name": u.lastPathComponent, "size": ByteCountFormatter.string(fromByteCount: Int64(sz), countStyle: .file)]
        }

        let saves = (try? fm.contentsOfDirectory(at: AppPaths.savesDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        let saveDicts: [[String: Any]] = saves.compactMap { u in
            guard (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let sz = AppPaths.directorySize(at: u)
            guard sz > 0 else { return nil }
            return ["id": u.lastPathComponent, "size": ByteCountFormatter.string(fromByteCount: sz, countStyle: .file)]
        }

        if let data = try? JSONSerialization.data(withJSONObject: ["imports": importDicts, "saves": saveDicts]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{\"imports\":[],\"saves\":[]}"
    }

    private func sendResponse(fd: Int32, status: String, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        sendAll(fd: fd, data: Data(header.utf8))
        sendAll(fd: fd, data: body)
    }

    private func sendAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    static func localLANIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("bridge") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                                &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("169.254.") && ip != "127.0.0.1" {
                        address = ip
                        if name == "en0" { break }
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return address
    }

    private func buildWebPageHTML() -> String {
        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>FileBox iOS 无线直传</title>
        <style>
          body { font-family: -apple-system, sans-serif; background: #111318; color: #e8eaed; max-width: 720px; margin: 28px auto; padding: 0 16px; }
          .drop { border: 2px dashed #3c4043; border-radius: 14px; padding: 36px 20px; text-align: center; background: #1a1d24; cursor: pointer; }
          .btn { display: inline-block; background: #4c8bf5; color: #fff; padding: 8px 16px; border-radius: 8px; text-decoration: none; font-size: 13px; margin-top: 10px; }
          .card { background: #1a1d24; border-radius: 12px; padding: 16px; margin-top: 18px; }
          .row { display: flex; justify-content: space-between; align-items: center; padding: 8px 0; border-bottom: 1px solid #282c34; font-size: 14px; }
          progress { width: 100%; height: 10px; margin-top: 8px; }
        </style>
        </head>
        <body>
          <h2>FileBox (iPhone / iPad) 局域网直传</h2>
          <div class="drop" onclick="document.getElementById('fileInput').click()">
            <div>拖拽 .7z / .rar / .zip 或多个分卷包到此处上传至设备</div>
            <span class="btn">选择文件</span>
            <input type="file" id="fileInput" multiple style="display:none" onchange="uploadFiles(this.files)">
          </div>
          <div class="card" id="progCard" style="display:none">
            <div id="progText">准备上传…</div>
            <progress id="progBar" value="0" max="100"></progress>
          </div>
          <div class="card"><h3 style="margin-top:0;font-size:15px">待解压文件 (Imports)</h3><div id="importsList">…</div></div>
          <div class="card"><h3 style="margin-top:0;font-size:15px">存档备份下载 (Saves)</h3><div id="savesList">…</div></div>
        <script>
          document.body.ondragover = e => e.preventDefault();
          document.body.ondrop = e => { e.preventDefault(); uploadFiles(e.dataTransfer.files); };
          async function refreshLists() {
            const res = await fetch('/api/list'); const data = await res.json();
            document.getElementById('importsList').innerHTML = data.imports.length ? data.imports.map(i => `<div class="row"><span>${i.name}</span><span>${i.size}</span></div>`).join('') : '暂无';
            document.getElementById('savesList').innerHTML = data.saves.length ? data.saves.map(s => `<div class="row"><span>${s.id} (${s.size})</span><a class="btn" style="margin:0;padding:4px 10px" href="/api/save-zip?id=${encodeURIComponent(s.id)}">下载 .zip</a></div>`).join('') : '暂无';
          }
          async function uploadFiles(files) {
            if (!files.length) return;
            document.getElementById('progCard').style.display = 'block';
            for (let i = 0; i < files.length; i++) {
              const f = files[i];
              await new Promise((res, rej) => {
                const xhr = new XMLHttpRequest();
                xhr.open('PUT', '/api/upload?name=' + encodeURIComponent(f.name));
                xhr.upload.onprogress = e => { if (e.lengthComputable) { const p = Math.round(e.loaded/e.total*100); document.getElementById('progBar').value = p; document.getElementById('progText').textContent = `[${i+1}/${files.length}] ${f.name} (${p}%)`; } };
                xhr.onload = res; xhr.onerror = rej; xhr.send(f);
              });
            }
            document.getElementById('progText').textContent = '上传完成！';
            refreshLists();
          }
          refreshLists();
        </script>
        </body>
        </html>
        """
    }
}
