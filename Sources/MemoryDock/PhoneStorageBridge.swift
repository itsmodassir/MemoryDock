import AppKit
import Foundation
import Network

@MainActor
final class PhoneStorageBridge: ObservableObject {
    @Published var isRunning = false
    @Published var port: UInt16 = 8788
    @Published var pin: String = String(format: "%06d", Int.random(in: 100000...999999))
    @Published var sharedFolderPath: String = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
    @Published var statusText = "Stopped"
    @Published var cloudTunnelURL: String?
    @Published var isStartingTunnel = false
    @Published var lastTransferLog: String?

    private var listener: NWListener?
    private var tunnelProcess: Process?

    var localURLString: String? {
        guard let ip = RemoteHostServer.localIPAddress() else { return nil }
        return "http://\(ip):\(port)/?pin=\(pin)"
    }

    var activeShareURLString: String? {
        if let cloud = cloudTunnelURL {
            return "\(cloud)/?pin=\(pin)"
        }
        return localURLString
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Shared Folder"
        if panel.runModal() == .OK, let url = panel.url {
            sharedFolderPath = url.path
        }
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
                        self.statusText = "Active on port \(self.port)"
                    case .failed(let err):
                        self.isRunning = false
                        self.statusText = "Failed: \(err.localizedDescription)"
                    default:
                        break
                    }
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            newListener.start(queue: DispatchQueue(label: "memorydock.phonestorage"))
            listener = newListener
        } catch {
            statusText = "Error: \(error.localizedDescription)"
            isRunning = false
        }
    }

    func stop() {
        stopCloudTunnel()
        listener?.cancel()
        listener = nil
        isRunning = false
        statusText = "Stopped"
    }

    func startCloudTunnel() {
        guard isRunning else { return }
        stopCloudTunnel()
        let candidates = ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"]
        guard let binPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            lastTransferLog = "cloudflared not found. Install via: brew install cloudflared"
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
                    self?.cloudTunnelURL = url
                    self?.isStartingTunnel = false
                    self?.lastTransferLog = "Cloud Tunnel active: \(url)"
                }
            }
        }

        do {
            try process.run()
            tunnelProcess = process
        } catch {
            isStartingTunnel = false
            lastTransferLog = "Failed to start cloudflared: \(error.localizedDescription)"
        }
    }

    func stopCloudTunnel() {
        tunnelProcess?.terminate()
        tunnelProcess = nil
        cloudTunnelURL = nil
        isStartingTunnel = false
    }

    // MARK: - HTTP Handling

    private nonisolated func handleConnection(_ connection: NWConnection) {
        connection.start(queue: DispatchQueue(label: "memorydock.phonestorage.conn"))
        receiveHTTPRequest(connection: connection, buffer: Data(), expectedLength: nil, headerEndOffset: nil)
    }

    private nonisolated func receiveHTTPRequest(
        connection: NWConnection,
        buffer: Data,
        expectedLength: Int?,
        headerEndOffset: Int?
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, _ in
            guard let self else {
                connection.cancel()
                return
            }
            var nextBuffer = buffer
            if let chunk { nextBuffer.append(chunk) }

            var resolvedHeaderEnd = headerEndOffset
            var resolvedContentLength = expectedLength

            if resolvedHeaderEnd == nil, let sep = nextBuffer.range(of: Data("\r\n\r\n".utf8)) {
                resolvedHeaderEnd = sep.upperBound
                let headerStr = String(data: nextBuffer[..<sep.lowerBound], encoding: .utf8) ?? ""
                for line in headerStr.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        let val = line.split(separator: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
                        resolvedContentLength = Int(val)
                    }
                }
            }

            if let hEnd = resolvedHeaderEnd {
                let targetTotal = hEnd + (resolvedContentLength ?? 0)
                if nextBuffer.count >= targetTotal || isComplete {
                    Task { @MainActor in
                        await self.processHTTPData(nextBuffer, headerEnd: hEnd, connection: connection)
                    }
                    return
                }
            } else if isComplete {
                connection.cancel()
                return
            }

            self.receiveHTTPRequest(
                connection: connection,
                buffer: nextBuffer,
                expectedLength: resolvedContentLength,
                headerEndOffset: resolvedHeaderEnd
            )
        }
    }

    private func processHTTPData(_ data: Data, headerEnd: Int, connection: NWConnection) async {
        let headerStr = String(data: data[..<headerEnd], encoding: .utf8) ?? ""
        let lines = headerStr.components(separatedBy: "\r\n")
        let requestLine = lines.first ?? ""
        let parts = requestLine.split(separator: " ").map(String.init)
        let method = parts.first ?? "GET"
        let pathAndQuery = parts.count >= 2 ? parts[1] : "/"

        let comps = URLComponents(string: "http://localhost\(pathAndQuery)")
        let providedPin = comps?.queryItems?.first(where: { $0.name == "pin" })?.value ?? ""

        guard providedPin == pin else {
            sendHTML(
                connection: connection,
                html: "<!doctype html><html><meta name='viewport' content='width=device-width,initial-scale=1'><body style='font-family:-apple-system;padding:24px;background:#111;color:#fff'><h2>Phone Storage Bridge</h2><p>Invalid or missing PIN.</p></body></html>"
            )
            return
        }

        if method == "POST", comps?.path == "/upload" {
            let contentType = lines.first(where: { $0.lowercased().hasPrefix("content-type:") }) ?? ""
            if let boundaryRange = contentType.range(of: "boundary=") {
                let boundary = String(contentType[boundaryRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let body = data[headerEnd...]
                let savedNames = saveMultipartFiles(body: Data(body), boundary: boundary)
                if !savedNames.isEmpty {
                    lastTransferLog = "Uploaded from phone: \(savedNames.joined(separator: ", "))"
                }
            }
            let redirect = "HTTP/1.1 303 See Other\r\nLocation: /?pin=\(pin)\r\nConnection: close\r\n\r\n"
            connection.send(content: redirect.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        if comps?.path == "/download",
           let fileName = comps?.queryItems?.first(where: { $0.name == "file" })?.value {
            let safeName = URL(fileURLWithPath: fileName).lastPathComponent
            let fileURL = URL(fileURLWithPath: sharedFolderPath).appendingPathComponent(safeName)
            if let fileData = try? Data(contentsOf: fileURL) {
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"\(safeName)\"\r\nContent-Length: \(fileData.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(fileData)
                connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
                lastTransferLog = "Downloaded to phone: \(safeName)"
                return
            }
        }

        sendHTML(connection: connection, html: renderBrowserHTML())
    }

    private func saveMultipartFiles(body: Data, boundary: String) -> [String] {
        let delimiter = Data("--\(boundary)".utf8)
        var saved: [String] = []
        var searchStart = body.startIndex

        while let range = body.range(of: delimiter, in: searchStart..<body.endIndex) {
            let partStart = range.upperBound
            guard let nextRange = body.range(of: delimiter, in: partStart..<body.endIndex) else { break }
            let partData = body[partStart..<nextRange.lowerBound]
            searchStart = nextRange.lowerBound

            if let headerSep = partData.range(of: Data("\r\n\r\n".utf8)) {
                let partHeaders = String(data: partData[..<headerSep.lowerBound], encoding: .utf8) ?? ""
                if let fnRange = partHeaders.range(of: #"filename="([^"]+)""#, options: .regularExpression) {
                    let match = String(partHeaders[fnRange])
                    let rawName = match.replacingOccurrences(of: "filename=\"", with: "").dropLast()
                    let safeName = URL(fileURLWithPath: String(rawName)).lastPathComponent
                    guard !safeName.isEmpty else { continue }

                    var fileBytes = Data(partData[headerSep.upperBound...])
                    if fileBytes.suffix(2) == Data("\r\n".utf8) {
                        fileBytes.removeLast(2)
                    }
                    let destURL = URL(fileURLWithPath: sharedFolderPath).appendingPathComponent(safeName)
                    if (try? fileBytes.write(to: destURL)) != nil {
                        saved.append(safeName)
                    }
                }
            }
        }
        return saved
    }

    private func sendHTML(connection: NWConnection, html: String) {
        let data = Data(html.utf8)
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(data)
        connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func renderBrowserHTML() -> String {
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: sharedFolderPath)
        let files = (try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? []

        var rows = ""
        for url in files.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if vals?.isDirectory == true { continue }
            let name = url.lastPathComponent
            let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
            let sizeStr = formatBytes(UInt64(vals?.fileSize ?? 0))
            rows += "<div class='row'><span>\(name) <small>(\(sizeStr))</small></span><a class='dl' href='/download?pin=\(pin)&file=\(encoded)'>Download</a></div>"
        }
        if rows.isEmpty {
            rows = "<p style='color:#999'>No files in this folder yet. Upload from your Android or iPhone below.</p>"
        }

        return """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>MemoryDock Phone Storage Bridge</title>
        <style>
        body{font-family:-apple-system,sans-serif;margin:0;padding:18px;background:#0f1115;color:#f5f5f7}
        .card{background:#1c1f26;border-radius:14px;padding:16px;margin-bottom:14px}
        .row{display:flex;justify-content:space-between;align-items:center;padding:8px 0;border-bottom:1px solid #2c303a}
        .dl{color:#0a84ff;text-decoration:none;font-weight:600}
        .btn{display:block;width:100%;padding:12px;margin-top:10px;border:0;border-radius:10px;background:#0a84ff;color:#fff;font-size:15px;font-weight:600}
        </style></head><body>
        <h2>MemoryDock Phone Storage</h2>
        <div class="card">
          <div><strong>Upload from Android / iPhone</strong></div>
          <form action="/upload?pin=\(pin)" method="post" enctype="multipart/form-data">
            <input type="file" name="files" multiple style="margin-top:10px;color:#fff"><br>
            <button class="btn" type="submit">Upload to Mac / Cloud Folder</button>
          </form>
        </div>
        <div class="card">
          <div><strong>Shared Folder Files</strong></div>
          \(rows)
        </div>
        </body></html>
        """
    }
}
