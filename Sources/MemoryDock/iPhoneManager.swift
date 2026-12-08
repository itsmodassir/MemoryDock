import AppKit
import CoreImage.CIFilterBuiltins
import Foundation
import Network

struct DiscoverediPhone: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let model: String
    let osVersion: String
    let transport: String
    let state: String
}

@MainActor
final class iPhoneDiscoveryManager: ObservableObject {
    @Published var devices: [DiscoverediPhone] = []
    @Published var isScanning = false
    @Published var statusMessage: String?

    private var browsers: [NWBrowser] = []

    func scan() {
        stopScan()
        devices = []
        isScanning = true
        statusMessage = "Scanning Wi-Fi (Bonjour) & CoreDevice..."

        // 1. Bonjour browse for Apple mobile devices & Companion Link
        for type in ["_apple-mobdev2._tcp", "_companion-link._tcp"] {
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: params)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let found: [DiscoverediPhone] = results.compactMap { result in
                    if case let .service(name, svcType, _, _) = result.endpoint {
                        let label = svcType.contains("mobdev") ? "Wi-Fi (Apple Mobile)" : "Wi-Fi (Continuity)"
                        return DiscoverediPhone(
                            id: "bonjour-\(svcType)-\(name)",
                            name: name,
                            model: "Apple Device",
                            osVersion: "—",
                            transport: label,
                            state: "Discovered"
                        )
                    }
                    return nil
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for item in found where !self.devices.contains(where: { $0.id == item.id }) {
                        self.devices.append(item)
                    }
                }
            }
            browser.start(queue: DispatchQueue(label: "memorydock.iphone.\(type)"))
            browsers.append(browser)
        }

        // 2. Also query xcrun devicectl if Xcode/CoreDevice is installed
        Task {
            let coreDevices = await Self.queryCoreDevice()
            for dev in coreDevices {
                if !devices.contains(where: { $0.id == dev.id || $0.name == dev.name }) {
                    devices.insert(dev, at: 0)
                }
            }
            try? await Task.sleep(for: .seconds(4))
            stopScan()
            if devices.isEmpty {
                statusMessage = "No iPhones detected yet. Ensure your iPhone is unlocked on the same Wi-Fi (or connected via USB) and signed into the same Apple ID."
            } else {
                statusMessage = "Found \(devices.count) device(s) on your Wi-Fi / USB."
            }
        }
    }

    func stopScan() {
        for b in browsers { b.cancel() }
        browsers.removeAll()
        isScanning = false
    }

    private static func queryCoreDevice() async -> [DiscoverediPhone] {
        await Task.detached(priority: .userInitiated) {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("md_devicectl_\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["devicectl", "list", "devices", "--timeout", "5", "--json-output", tempURL.path]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            guard (try? process.run()) != nil else { return [] }
            process.waitUntilExit()

            guard let data = try? Data(contentsOf: tempURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = json["result"] as? [String: Any],
                  let list = result["devices"] as? [[String: Any]] else {
                return []
            }

            var parsed: [DiscoverediPhone] = []
            for item in list {
                let id = (item["identifier"] as? String) ?? UUID().uuidString
                let props = item["deviceProperties"] as? [String: Any]
                let hw = item["hardwareProperties"] as? [String: Any]
                let conn = item["connectionProperties"] as? [String: Any]

                let platform = (hw?["platform"] as? String) ?? ""
                if !platform.lowercased().contains("ios") { continue }

                let name = (props?["name"] as? String) ?? "iPhone"
                let model = (hw?["marketingName"] as? String) ?? (hw?["productType"] as? String) ?? "iPhone"
                let os = (props?["osVersionNumber"] as? String) ?? "iOS"
                let transport = (conn?["transportType"] as? String) ?? "Wi-Fi / USB"
                let state = (conn?["tunnelState"] as? String) ?? "Available"

                parsed.append(
                    DiscoverediPhone(
                        id: "coredevice-\(id)",
                        name: name,
                        model: model,
                        osVersion: os,
                        transport: transport,
                        state: state
                    )
                )
            }
            return parsed
        }.value
    }

    static func openiPhoneMirroring() {
        let appURL = URL(fileURLWithPath: "/System/Applications/iPhone Mirroring.app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    static func openFinder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))
    }

    static func openQuickTime() {
        let qtURL = URL(fileURLWithPath: "/System/Applications/QuickTime Player.app")
        NSWorkspace.shared.openApplication(at: qtURL, configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - iPhone Web Remote (Control Mac from iPhone Safari on Same Wi-Fi)

@MainActor
final class iPhoneWebRemoteServer: ObservableObject {
    @Published var isRunning = false
    @Published var port: UInt16 = 8787
    @Published var pin: String = String(format: "%06d", Int.random(in: 100000...999999))
    @Published var statusText = "Stopped"
    @Published var lastActionLog: String?

    private var listener: NWListener?
    weak var viewModel: AppViewModel?

    var remoteURLString: String? {
        guard let ip = RemoteHostServer.localIPAddress() else { return nil }
        return "http://\(ip):\(port)/?pin=\(pin)"
    }

    func toggle(_ enabled: Bool) {
        if enabled { start() } else { stop() }
    }

    func regeneratePIN() {
        pin = String(format: "%06d", Int.random(in: 100000...999999))
    }

    func start() {
        stop()
        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let newListener = try NWListener(using: .tcp, on: nwPort)
            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.statusText = "Listening on Wi-Fi port \(self.port)"
                    case .failed(let err):
                        self.isRunning = false
                        self.statusText = "Failed: \(err.localizedDescription)"
                    default:
                        break
                    }
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            newListener.start(queue: DispatchQueue(label: "memorydock.iphonewebremote"))
            listener = newListener
        } catch {
            statusText = "Error: \(error.localizedDescription)"
            isRunning = false
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        statusText = "Stopped"
    }

    private nonisolated func handleConnection(_ connection: NWConnection) {
        connection.start(queue: DispatchQueue(label: "memorydock.iphonewebremote.conn"))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let raw = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = raw.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ").map(String.init)
            let pathAndQuery = parts.count >= 2 ? parts[1] : "/"

            Task { @MainActor in
                let responseBody = await self.routeRequest(pathAndQuery: pathAndQuery)
                let http = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(responseBody)"
                connection.send(content: http.data(using: .utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }

    private func routeRequest(pathAndQuery: String) async -> String {
        let comps = URLComponents(string: "http://localhost\(pathAndQuery)")
        let providedPin = comps?.queryItems?.first(where: { $0.name == "pin" })?.value ?? ""
        guard providedPin == pin else {
            return """
            <!doctype html><html><meta name="viewport" content="width=device-width,initial-scale=1">
            <body style="font-family:-apple-system;padding:24px;background:#111;color:#fff">
            <h2>MemoryDock iPhone Remote</h2>
            <p>Invalid or missing PIN. Scan the QR code in MemoryDock on your Mac.</p>
            </body></html>
            """
        }

        let action = comps?.queryItems?.first(where: { $0.name == "action" })?.value
        if let action {
            switch action {
            case "refresh":
                viewModel?.refresh(includeBrowserTabs: false)
                lastActionLog = "iPhone triggered Refresh Stats"
            case "clean_cache":
                viewModel?.scanCaches()
                lastActionLog = "iPhone triggered Cache Scan"
            case "sleep":
                lastActionLog = "iPhone triggered Sleep Display"
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
                p.arguments = ["displaysleepnow"]
                try? p.run()
            default:
                break
            }
        }

        let mem = viewModel?.snapshot
        let usedStr = mem.map { formatBytes($0.usedBytes) } ?? "—"
        let totalStr = mem.map { formatBytes($0.totalBytes) } ?? "—"
        let pressure = mem?.pressureLabel ?? "Unknown"

        return """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>MemoryDock Remote</title>
        <style>
        body{font-family:-apple-system,sans-serif;margin:0;padding:20px;background:#0f1115;color:#f5f5f7}
        .card{background:#1c1f26;border-radius:14px;padding:16px;margin-bottom:14px}
        .btn{display:block;width:100%;padding:14px;margin-top:10px;border:0;border-radius:10px;background:#0a84ff;color:#fff;font-size:16px;font-weight:600}
        .btn.warn{background:#ff9f0a}
        </style></head><body>
        <h2>MemoryDock iPhone Remote</h2>
        <div class="card">
          <div><strong>Memory:</strong> \(usedStr) / \(totalStr)</div>
          <div><strong>Pressure:</strong> \(pressure)</div>
        </div>
        <div class="card">
          <form method="get"><input type="hidden" name="pin" value="\(pin)">
            <button class="btn" name="action" value="refresh">Refresh Mac Stats</button>
            <button class="btn" name="action" value="clean_cache">Scan Mac Caches</button>
            <button class="btn warn" name="action" value="sleep">Sleep Mac Display</button>
          </form>
        </div>
        </body></html>
        """
    }

    static func generateQRCode(from string: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgimg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgimg, size: NSSize(width: 160, height: 160))
    }
}
