import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import Network

enum RemoteCrypto {
    static func deriveKey(pin: String) -> SymmetricKey {
        let digest = SHA256.hash(data: Data("MemoryDock-Secure-E2EE-\(pin)".utf8))
        return SymmetricKey(data: digest)
    }

    static func encrypt(_ data: Data, pin: String) -> Data? {
        let key = deriveKey(pin: pin)
        guard let sealed = try? AES.GCM.seal(data, using: key),
              let combined = sealed.combined else { return nil }
        return Data(combined.base64EncodedString().utf8)
    }

    static func decrypt(_ base64Data: Data, pin: String) -> Data? {
        guard let str = String(data: base64Data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let raw = Data(base64Encoded: str),
              let box = try? AES.GCM.SealedBox(combined: raw) else { return nil }
        let key = deriveKey(pin: pin)
        return try? AES.GCM.open(box, using: key)
    }
}

struct RemoteAppDTO: Codable, Identifiable, Sendable {
    let pid: Int32
    let name: String
    let rssBytes: UInt64
    let isProtected: Bool
    var id: Int32 { pid }
}

struct RemoteServiceDTO: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    let category: String
    let rssBytes: UInt64
    let isRunning: Bool
}

struct RemoteVolumeDTO: Codable, Identifiable, Sendable {
    let mountPath: String
    let name: String
    let totalBytes: UInt64
    let availableBytes: UInt64
    let isExternal: Bool
    let isNetwork: Bool
    var id: String { mountPath }
}

struct RemoteMacSnapshot: Codable, Sendable {
    let hostName: String
    let totalBytes: UInt64
    let usedBytes: UInt64
    let compressedBytes: UInt64
    let freeBytes: UInt64
    let apps: [RemoteAppDTO]
    let services: [RemoteServiceDTO]
    let volumes: [RemoteVolumeDTO]
}

struct DiscoveredRemoteMac: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let host: String
    let port: Int
}

@MainActor
final class RemoteHostServer: ObservableObject {
    @Published var isSharing = false
    @Published var port: UInt16 = 0
    @Published var pairingPIN: String = RemoteHostServer.generatePIN()
    @Published var statusText: String = "Off"
    @Published var secureTunnelURL: String?
    @Published var isStartingTunnel = false
    @Published var lastPeerActivity: String?

    private var listener: NWListener?
    private var tunnelProcess: Process?
    private weak var viewModel: AppViewModel?

    init(viewModel: AppViewModel? = nil) {
        self.viewModel = viewModel
    }

    func attach(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    func regeneratePIN() {
        pairingPIN = Self.generatePIN()
    }

    func toggleSharing(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        stop()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params)
            let hostName = Host.current().localizedName ?? "Mac"
            listener.service = NWListener.Service(name: hostName, type: "_memorydock._tcp")

            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.port = listener.port?.rawValue ?? 0
                        self.isSharing = true
                        self.statusText = "Listening on port \(self.port)"
                    case .failed(let err):
                        self.isSharing = false
                        self.statusText = "Failed: \(err.localizedDescription)"
                    case .cancelled:
                        self.isSharing = false
                        self.statusText = "Off"
                    default:
                        break
                    }
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                Task { @MainActor [weak self] in
                    self?.handleConnection(conn)
                }
            }

            listener.start(queue: .global(qos: .userInitiated))
            self.listener = listener
        } catch {
            isSharing = false
            statusText = "Error: \(error.localizedDescription)"
        }
    }

    func stop() {
        stopSecureTunnel()
        listener?.cancel()
        listener = nil
        isSharing = false
        port = 0
        statusText = "Off"
    }

    func startSecureTunnel() {
        guard isSharing, port > 0 else { return }
        stopSecureTunnel()
        let candidates = ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"]
        guard let binPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            lastPeerActivity = "cloudflared not installed. Run: brew install cloudflared"
            return
        }

        isStartingTunnel = true
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binPath)
        process.arguments = ["tunnel", "--url", "http://127.0.0.1:\(port)", "--no-autoupdate"]

        let errPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errPipe

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            if let range = text.range(of: #"https://[a-zA-Z0-9-]+\.trycloudflare\.com"#, options: .regularExpression) {
                let url = String(text[range])
                Task { @MainActor [weak self] in
                    self?.secureTunnelURL = url
                    self?.isStartingTunnel = false
                    self?.lastPeerActivity = "Secure HTTPS Tunnel active"
                }
            }
        }

        do {
            try process.run()
            tunnelProcess = process
        } catch {
            isStartingTunnel = false
            lastPeerActivity = "Tunnel failed: \(error.localizedDescription)"
        }
    }

    func stopSecureTunnel() {
        tunnelProcess?.terminate()
        tunnelProcess = nil
        secureTunnelURL = nil
        isStartingTunnel = false
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let data, let raw = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    conn.cancel()
                    return
                }
                if raw.hasPrefix("GET / ") || raw.hasPrefix("GET /index") {
                    let html = """
                    <!doctype html><html><meta name="viewport" content="width=device-width,initial-scale=1">
                    <body style="font-family:-apple-system;padding:24px;background:#111;color:#fff">
                    <h2>MemoryDock Remote Host</h2>
                    <p>This Mac is sharing MemoryDock securely on your network.</p>
                    <p><a href="/download-app" style="display:inline-block;padding:12px 18px;background:#0a84ff;color:#fff;text-decoration:none;border-radius:8px;font-weight:600">Download MemoryDock.app.zip</a></p>
                    </body></html>
                    """
                    let data = Data(html.utf8)
                    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
                    var payload = Data(header.utf8)
                    payload.append(data)
                    conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                if raw.hasPrefix("GET /download-app") {
                    self.lastPeerActivity = "Peer downloaded MemoryDock.app.zip"
                    if let zipData = await Self.buildAppZipData() {
                        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Disposition: attachment; filename=\"MemoryDock.app.zip\"\r\nContent-Length: \(zipData.count)\r\nConnection: close\r\n\r\n"
                        var payload = Data(header.utf8)
                        payload.append(zipData)
                        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                }
                let response = self.processHTTPRequest(raw)
                conn.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
    }

    nonisolated static func buildAppZipData() async -> Data? {
        await Task.detached(priority: .userInitiated) {
            let bundleURL = Bundle.main.bundleURL
            guard bundleURL.pathExtension == "app" else { return nil }
            let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("MemoryDock.app.zip")
            try? FileManager.default.removeItem(at: zipURL)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", bundleURL.path, zipURL.path]
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { return nil }
            p.waitUntilExit()
            return try? Data(contentsOf: zipURL)
        }.value
    }

    func exportInstallerZip() {
        Task {
            guard let zipData = await Self.buildAppZipData() else {
                lastPeerActivity = "Could not package MemoryDock.app.zip"
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "MemoryDock.app.zip"
            if panel.runModal() == .OK, let dest = panel.url {
                try? zipData.write(to: dest)
                lastPeerActivity = "Exported installer to \(dest.lastPathComponent)"
            }
        }
    }

    func pairingInviteText() -> String {
        let base: String
        let hostVal: String
        let portVal: String
        if let tunnel = secureTunnelURL {
            base = tunnel
            hostVal = tunnel
            portVal = ""
        } else {
            let ip = Self.localIPAddress() ?? "127.0.0.1"
            base = "http://\(ip):\(port)"
            hostVal = ip
            portVal = "\(port)"
        }
        let encodedHost = hostVal.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? hostVal
        let inviteURI = "memorydock://connect?host=\(encodedHost)&port=\(portVal)&pin=\(pairingPIN)"
        return """
        MemoryDock Secure Remote Invite
        1. Download & open MemoryDock: \(base)/download-app
        2. Click "Paste Invite & Connect" (or enter manually):
        \(inviteURI)
        Host: \(hostVal)\(portVal.isEmpty ? "" : " | Port: \(portVal)") | PIN: \(pairingPIN)
        """
    }

    private func processHTTPRequest(_ raw: String) -> String {
        let parts = raw.components(separatedBy: "\r\n\r\n")
        let headerLines = (parts.first ?? "").components(separatedBy: "\r\n")
        var body = parts.count > 1 ? parts[1] : ""
        guard let requestLine = headerLines.first else {
            return httpResponse(status: "400 Bad Request", json: "{\"error\":\"Bad request\"}")
        }
        let reqTokens = requestLine.split(separator: " ")
        guard reqTokens.count >= 2 else {
            return httpResponse(status: "400 Bad Request", json: "{\"error\":\"Bad request\"}")
        }
        let method = String(reqTokens[0])
        let path = String(reqTokens[1])

        // Verify Pairing PIN
        let pinHeader = headerLines.first { $0.lowercased().hasPrefix("x-memorydock-pin:") }?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let wantsEncrypted = headerLines.first { $0.lowercased().hasPrefix("x-memorydock-encrypted:") }?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "1"

        guard pinHeader == pairingPIN else {
            lastPeerActivity = "Blocked unauthorized connection attempt"
            return httpResponse(status: "401 Unauthorized", json: "{\"error\":\"Invalid PIN\"}")
        }

        if wantsEncrypted && method == "POST" && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let encData = body.data(using: .utf8),
                  let decData = RemoteCrypto.decrypt(encData, pin: pairingPIN),
                  let decStr = String(data: decData, encoding: .utf8) else {
                lastPeerActivity = "Blocked invalid encrypted payload"
                return httpResponse(status: "401 Unauthorized", json: "{\"error\":\"Decryption failed\"}")
            }
            body = decStr
        }

        guard let vm = viewModel else {
            return httpResponse(status: "503 Service Unavailable", json: "{\"error\":\"Unavailable\"}")
        }

        func replyOK(_ jsonStr: String) -> String {
            if wantsEncrypted,
               let plain = jsonStr.data(using: .utf8),
               let enc = RemoteCrypto.encrypt(plain, pin: pairingPIN),
               let encStr = String(data: enc, encoding: .utf8) {
                return httpResponse(status: "200 OK", json: encStr, encrypted: true)
            }
            return httpResponse(status: "200 OK", json: jsonStr)
        }

        if method == "GET" && path == "/screen" {
            lastPeerActivity = "Remote peer streaming screen"
            if let frame = Self.captureScreenJPEG(maxWidth: 1280, quality: 0.45) {
                let b64 = frame.jpegData.base64EncodedString()
                return replyOK("{\"imageBase64\":\"\(b64)\",\"width\":\(Int(frame.width)),\"height\":\(Int(frame.height))}")
            }
            return httpResponse(status: "500 Internal Server Error", json: "{\"error\":\"Screen capture failed (enable Screen Recording in Privacy & Security)\"}")
        }

        if method == "POST" && path == "/input" {
            if let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let type = obj["type"] as? String {
                Self.handleRemoteInput(type: type, payload: obj)
                return replyOK("{\"ok\":true}")
            }
            return httpResponse(status: "400 Bad Request", json: "{\"error\":\"Invalid input payload\"}")
        }

        if method == "GET" && path == "/status" {
            let snap = RemoteMacSnapshot(
                hostName: Host.current().localizedName ?? "Mac",
                totalBytes: vm.snapshot.totalBytes,
                usedBytes: vm.snapshot.usedBytes,
                compressedBytes: vm.snapshot.compressedBytes,
                freeBytes: vm.snapshot.freeBytes + vm.snapshot.inactiveBytes,
                apps: vm.apps.map {
                    RemoteAppDTO(pid: $0.pid, name: $0.name, rssBytes: $0.rssBytes, isProtected: $0.isProtected)
                },
                services: vm.services.map {
                    RemoteServiceDTO(id: $0.id, name: $0.name, category: $0.category, rssBytes: $0.rssBytes, isRunning: $0.isRunning)
                },
                volumes: vm.volumes.map {
                    RemoteVolumeDTO(mountPath: $0.mountPath, name: $0.name, totalBytes: $0.totalBytes, availableBytes: $0.availableBytes, isExternal: $0.isExternal, isNetwork: $0.isNetwork)
                }
            )
            if let jsonData = try? JSONEncoder().encode(snap),
               let jsonStr = String(data: jsonData, encoding: .utf8) {
                return replyOK(jsonStr)
            }
        } else if method == "POST" && path == "/low-ram" {
            lastPeerActivity = "Remote peer ran Free RAM"
            vm.runLowRamMode()
            return replyOK("{\"ok\":true}")
        } else if method == "POST" && path == "/lock-screen" {
            lastPeerActivity = "Remote peer locked screen"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession")
            p.arguments = ["-suspend"]
            try? p.run()
            return replyOK("{\"ok\":true}")
        } else if method == "POST" && path == "/sleep-display" {
            lastPeerActivity = "Remote peer slept display"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["displaysleepnow"]
            try? p.run()
            return replyOK("{\"ok\":true}")
        } else if method == "POST" && path == "/quit-app" {
            if let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let pid = obj["pid"] as? Int32 {
                let force = (obj["force"] as? Bool) ?? false
                if let app = vm.apps.first(where: { $0.pid == pid }) {
                    lastPeerActivity = "Remote peer quit \(app.name)"
                    vm.quitApp(app, force: force)
                    return replyOK("{\"ok\":true}")
                }
            }
        } else if method == "POST" && path == "/toggle-service" {
            if let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let id = obj["id"] as? String,
               let svc = vm.services.first(where: { $0.id == id }) {
                lastPeerActivity = "Remote peer toggled \(svc.name)"
                vm.toggleService(svc)
                return replyOK("{\"ok\":true}")
            }
        } else if method == "POST" && path == "/eject-volume" {
            if let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let mountPath = obj["mountPath"] as? String,
               let vol = vm.volumes.first(where: { $0.mountPath == mountPath }) {
                lastPeerActivity = "Remote peer ejected \(vol.name)"
                vm.ejectVolume(vol)
                return replyOK("{\"ok\":true}")
            }
        }

        return httpResponse(status: "404 Not Found", json: "{\"error\":\"Not found\"}")
    }

    private func httpResponse(status: String, json: String, encrypted: Bool = false) -> String {
        let encHeader = encrypted ? "X-MemoryDock-Encrypted: 1\r\n" : ""
        return "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\n\(encHeader)Content-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
    }

    private static func generatePIN() -> String {
        String(format: "%06d", Int.random(in: 100000...999999))
    }

    static var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static func requestPermissions() {
        CGRequestScreenCaptureAccess()
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let opts = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    private static func captureScreenJPEG(maxWidth: CGFloat, quality: CGFloat) -> (jpegData: Data, width: CGFloat, height: CGFloat)? {
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("md_screen_\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-t", "jpg", "-C", tmpURL.path]
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try? p.run()
        p.waitUntilExit()

        guard let rawData = try? Data(contentsOf: tmpURL),
              let image = NSImage(data: rawData),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        let origW = CGFloat(cgImage.width)
        let origH = CGFloat(cgImage.height)
        let scale = origW > maxWidth ? (maxWidth / origW) : 1.0
        let targetW = max(1, Int(origW * scale))
        let targetH = max(1, Int(origH * scale))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (rawData, origW, origH)
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let scaledCG = ctx.makeImage() else {
            return (rawData, origW, origH)
        }
        let rep = NSBitmapImageRep(cgImage: scaledCG)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else {
            return (rawData, origW, origH)
        }
        return (jpeg, CGFloat(targetW), CGFloat(targetH))
    }

    private static func handleRemoteInput(type: String, payload: [String: Any]) {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let xNorm = (payload["x"] as? Double) ?? 0.5
        let yNorm = (payload["y"] as? Double) ?? 0.5
        let pt = CGPoint(
            x: bounds.origin.x + CGFloat(max(0, min(1, xNorm))) * bounds.width,
            y: bounds.origin.y + CGFloat(max(0, min(1, yNorm))) * bounds.height
        )

        switch type {
        case "move":
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        case "leftClick":
            let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)
            let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        case "doubleClick":
            for clickState in [1, 2] {
                let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)
                let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)
                down?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                up?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                down?.post(tap: .cghidEventTap)
                up?.post(tap: .cghidEventTap)
            }
        case "rightClick":
            let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right)
            let up = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right)
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        case "scroll":
            let dy = Int32((payload["deltaY"] as? Double) ?? 0)
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        case "text":
            if let text = payload["text"] as? String {
                for scalar in text.unicodeScalars {
                    var utf16 = Array(String(scalar).utf16)
                    let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
                    let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
                    down?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                    up?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                    down?.post(tap: .cghidEventTap)
                    up?.post(tap: .cghidEventTap)
                }
            }
        case "key":
            if let keyName = payload["key"] as? String {
                let keyCodeMap: [String: CGKeyCode] = [
                    "return": 36,
                    "tab": 48,
                    "space": 49,
                    "backspace": 51,
                    "escape": 53,
                    "left": 123,
                    "right": 124,
                    "down": 125,
                    "up": 126
                ]
                if let code = keyCodeMap[keyName] {
                    let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
                    let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
                    down?.post(tap: .cghidEventTap)
                    up?.post(tap: .cghidEventTap)
                }
            }
        default:
            break
        }
    }

    nonisolated static func localIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr {
            for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
                let interface = ptr.pointee
                let addrFamily = interface.ifa_addr.pointee.sa_family
                if addrFamily == UInt8(AF_INET) {
                    let name = String(cString: interface.ifa_name)
                    if name == "en0" || name == "en1" {
                        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                                    &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                        let bytes = hostname.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                        address = String(decoding: bytes, as: UTF8.self)
                        break
                    }
                }
            }
            freeifaddrs(ifaddr)
        }
        return address
    }
}

@MainActor
final class RemoteMacClient: ObservableObject {
    @Published var discoveredMacs: [DiscoveredRemoteMac] = []
    @Published var isScanning = false
    @Published var isConnected = false
    @Published var connectedEndpoint: String = ""
    @Published var remoteSnapshot: RemoteMacSnapshot?
    @Published var remoteScreenImage: NSImage?
    @Published var isStreamingScreen = false
    @Published var errorMessage: String?

    private var browser: NWBrowser?
    private var activeHost: String = ""
    private var activePort: Int = 0
    private var activePIN: String = ""
    private var pollTimer: Timer?
    private var streamTask: Task<Void, Never>?

    func startDiscovery() {
        stopDiscovery()
        discoveredMacs = []
        isScanning = true

        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_memorydock._tcp", domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                for result in results {
                    if case let .service(name, type, domain, _) = result.endpoint {
                        self.resolveEndpoint(name: name, type: type, domain: domain)
                    }
                }
            }
        }
        browser.start(queue: .global(qos: .userInitiated))
        self.browser = browser

        Task {
            try? await Task.sleep(for: .seconds(6))
            stopDiscovery()
        }
    }

    func stopDiscovery() {
        browser?.cancel()
        browser = nil
        isScanning = false
    }

    private func resolveEndpoint(name: String, type: String, domain: String) {
        let conn = NWConnection(to: .service(name: name, type: type, domain: domain, interface: nil), using: .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state,
               let inner = conn.currentPath?.remoteEndpoint,
               case let .hostPort(host, port) = inner {
                let hostStr = "\(host)".components(separatedBy: "%").first ?? "\(host)"
                let portInt = Int(port.rawValue)
                conn.cancel()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let item = DiscoveredRemoteMac(id: "\(name)-\(hostStr)-\(portInt)", name: name, host: hostStr, port: portInt)
                    if !self.discoveredMacs.contains(where: { $0.id == item.id }) {
                        self.discoveredMacs.append(item)
                    }
                }
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: .global(qos: .userInitiated))
    }

    private func baseURLString() -> String? {
        let trimmed = activeHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        }
        guard activePort > 0 else { return nil }
        return "http://\(trimmed):\(activePort)"
    }

    static func parsePairingInvite(_ text: String) -> (host: String, port: String, pin: String)? {
        if let range = text.range(of: #"memorydock://connect\?[^\s]+"#, options: .regularExpression),
           let comps = URLComponents(string: String(text[range])),
           let items = comps.queryItems {
            let host = items.first(where: { $0.name == "host" })?.value ?? ""
            let port = items.first(where: { $0.name == "port" })?.value ?? ""
            let pin = items.first(where: { $0.name == "pin" })?.value ?? ""
            if !host.isEmpty && !pin.isEmpty {
                return (host, port, pin)
            }
        }
        return nil
    }

    func connect(host: String, port: Int, pin: String) {
        activeHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        activePort = port
        activePIN = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        errorMessage = nil

        Task {
            await fetchStatus()
            if remoteSnapshot != nil {
                isConnected = true
                connectedEndpoint = activeHost.hasPrefix("http") ? activeHost : "\(activeHost):\(activePort)"
                startPolling()
            }
        }
    }

    var currentHostOnly: String {
        activeHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func disconnect() {
        stopScreenStream()
        pollTimer?.invalidate()
        pollTimer = nil
        isConnected = false
        remoteSnapshot = nil
        remoteScreenImage = nil
        connectedEndpoint = ""
    }

    func startScreenStream() {
        stopScreenStream()
        isStreamingScreen = true
        streamTask = Task {
            while !Task.isCancelled && isConnected {
                await fetchScreenPreview()
                try? await Task.sleep(for: .milliseconds(220))
            }
            isStreamingScreen = false
        }
    }

    func stopScreenStream() {
        streamTask?.cancel()
        streamTask = nil
        isStreamingScreen = false
    }

    func sendInput(type: String, payload: [String: Any] = [:]) {
        guard let base = baseURLString(),
              let url = URL(string: "\(base)/input") else { return }
        var body = payload
        body["type"] = type

        var req = URLRequest(url: url, timeoutInterval: 4)
        req.httpMethod = "POST"
        req.setValue(activePIN, forHTTPHeaderField: "X-MemoryDock-PIN")
        req.setValue("1", forHTTPHeaderField: "X-MemoryDock-Encrypted")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let jsonData = try? JSONSerialization.data(withJSONObject: body),
           let encrypted = RemoteCrypto.encrypt(jsonData, pin: activePIN) {
            req.httpBody = encrypted
        }
        Task {
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    func fetchScreenPreview() async {
        guard let base = baseURLString(),
              let url = URL(string: "\(base)/screen") else { return }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue(activePIN, forHTTPHeaderField: "X-MemoryDock-PIN")
        req.setValue("1", forHTTPHeaderField: "X-MemoryDock-Encrypted")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let payloadData: Data
            if let http = resp as? HTTPURLResponse,
               http.value(forHTTPHeaderField: "X-MemoryDock-Encrypted") == "1",
               let decrypted = RemoteCrypto.decrypt(data, pin: activePIN) {
                payloadData = decrypted
            } else {
                payloadData = data
            }
            if let obj = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
               let b64 = obj["imageBase64"] as? String,
               let imgData = Data(base64Encoded: b64),
               let img = NSImage(data: imgData) {
                remoteScreenImage = img
            }
        } catch {
            errorMessage = "Screen preview failed: \(error.localizedDescription)"
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.fetchStatus()
            }
        }
    }

    func fetchStatus() async {
        guard let base = baseURLString(),
              let url = URL(string: "\(base)/status") else {
            errorMessage = "Invalid host, URL, or port."
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue(activePIN, forHTTPHeaderField: "X-MemoryDock-PIN")
        req.setValue("1", forHTTPHeaderField: "X-MemoryDock-Encrypted")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
                errorMessage = "Invalid Pairing PIN."
                disconnect()
                return
            }
            let payloadData: Data
            if let http = resp as? HTTPURLResponse,
               http.value(forHTTPHeaderField: "X-MemoryDock-Encrypted") == "1" {
                guard let decrypted = RemoteCrypto.decrypt(data, pin: activePIN) else {
                    errorMessage = "Failed to decrypt remote response."
                    return
                }
                payloadData = decrypted
            } else {
                payloadData = data
            }
            let decoded = try JSONDecoder().decode(RemoteMacSnapshot.self, from: payloadData)
            remoteSnapshot = decoded
            errorMessage = nil
        } catch {
            errorMessage = "Connection failed: \(error.localizedDescription)"
            isConnected = false
        }
    }

    func sendAction(path: String, body: [String: Any] = [:]) {
        guard let base = baseURLString(),
              let url = URL(string: "\(base)\(path)") else { return }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue(activePIN, forHTTPHeaderField: "X-MemoryDock-PIN")
        req.setValue("1", forHTTPHeaderField: "X-MemoryDock-Encrypted")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let jsonData = try? JSONSerialization.data(withJSONObject: body),
           let encrypted = RemoteCrypto.encrypt(jsonData, pin: activePIN) {
            req.httpBody = encrypted
        }

        Task {
            _ = try? await URLSession.shared.data(for: req)
            try? await Task.sleep(for: .milliseconds(600))
            await fetchStatus()
        }
    }
}

enum RemotePCLauncher {
    static func openScreenSharing(host: String, username: String) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlStr = cleanUser.isEmpty ? "vnc://\(cleanHost)" : "vnc://\(cleanUser)@\(cleanHost)"
        if let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        }
    }

    static func openSSH(host: String, username: String, localForwardVNC: Bool = false) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = cleanUser.isEmpty ? cleanHost : "\(cleanUser)@\(cleanHost)"
        let cmd = localForwardVNC
            ? "ssh -L 5900:localhost:5900 \(target)"
            : "ssh \(target)"
        let script = """
        tell application "Terminal"
            activate
            do script "\(cmd)"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var err: NSDictionary?
            appleScript.executeAndReturnError(&err)
        }
        if localForwardVNC {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                if let url = URL(string: "vnc://localhost:5900") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    static func openRDP(host: String) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        if let url = URL(string: "rdp://full%20address=s:\(cleanHost)") {
            NSWorkspace.shared.open(url)
        }
    }
}
