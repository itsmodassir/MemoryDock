import SwiftUI

struct RemoteMacView: View {
    @ObservedObject var server: RemoteHostServer
    @ObservedObject var client: RemoteMacClient

    @State private var hostInput = ""
    @State private var portInput = ""
    @State private var pinInput = ""
    @State private var pcHostInput = ""
    @State private var pcUserInput = ""
    @State private var showAnyDeskSheet = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupBox("This PC (Allow Secure Remote Control — AES-256-GCM)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Toggle("Share This PC Securely", isOn: Binding(
                                get: { server.isSharing },
                                set: { server.toggleSharing($0) }
                            ))
                            Spacer()
                            Text("AES-256-GCM")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.green.opacity(0.15), in: Capsule())
                                .foregroundStyle(.green)
                            Text(server.statusText)
                                .font(.caption)
                                .foregroundStyle(server.isSharing ? .green : .secondary)
                        }

                        if server.isSharing {
                            HStack(spacing: 14) {
                                if let ip = RemoteHostServer.localIPAddress() {
                                    Text("LAN: **\(ip):\(server.port)**")
                                        .font(.caption)
                                        .textSelection(.enabled)
                                }
                                Text("Pairing PIN: **\(server.pairingPIN)**")
                                    .font(.caption)
                                    .textSelection(.enabled)
                                Spacer()
                                Button("Revoke & New PIN") {
                                    server.regeneratePIN()
                                }
                                if server.secureTunnelURL == nil {
                                    Button(server.isStartingTunnel ? "Starting Tunnel..." : "Start Internet Tunnel") {
                                        server.startSecureTunnel()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(server.isStartingTunnel)
                                } else {
                                    Button("Stop Tunnel", role: .destructive) {
                                        server.stopSecureTunnel()
                                    }
                                }
                            }

                            if let tunnelURL = server.secureTunnelURL {
                                Text("Secure Internet URL: **\(tunnelURL)**")
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                                    .textSelection(.enabled)
                            }
                            HStack(spacing: 10) {
                                Button("Copy Pairing Invite & Installer Link") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(server.pairingInviteText(), forType: .string)
                                    server.lastPeerActivity = "Copied pairing invite & download link"
                                }
                                .buttonStyle(.bordered)

                                Button("Export MemoryDock.app.zip") {
                                    server.exportInstallerZip()
                                }
                                .buttonStyle(.bordered)

                                if !RemoteHostServer.hasScreenRecordingPermission || !RemoteHostServer.hasAccessibilityPermission {
                                    Button("Grant Screen & Control Permissions") {
                                        RemoteHostServer.requestPermissions()
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(.orange)
                                }
                            }
                            if let activity = server.lastPeerActivity {
                                Text("Activity: \(activity)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("Connect to Another User's MemoryDock PC (Encrypted)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            TextField("PC IP or https://...trycloudflare.com", text: $hostInput)
                                .textFieldStyle(.roundedBorder)
                            TextField("Port (LAN)", text: $portInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 85)
                            TextField("6-digit PIN", text: $pinInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 110)

                            if client.isConnected {
                                Button("Disconnect", role: .destructive) {
                                    client.disconnect()
                                }
                            } else {
                                Button("Connect") {
                                    client.connect(host: hostInput, port: Int(portInput) ?? 0, pin: pinInput)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(hostInput.isEmpty || (!hostInput.hasPrefix("http") && Int(portInput) == nil) || pinInput.isEmpty)

                                Button("Screen Share") {
                                    if !hostInput.isEmpty && !pinInput.isEmpty {
                                        client.connect(host: hostInput, port: Int(portInput) ?? 0, pin: pinInput)
                                    }
                                    RemotePCLauncher.openScreenSharing(host: hostInput, username: pcUserInput)
                                }
                                .buttonStyle(.bordered)
                                .disabled(hostInput.trimmingCharacters(in: .whitespaces).isEmpty || hostInput.hasPrefix("http"))
                            }
                        }

                        HStack {
                            Button {
                                if client.isScanning {
                                    client.stopDiscovery()
                                } else {
                                    client.startDiscovery()
                                }
                            } label: {
                                Label(client.isScanning ? "Scanning Wi-Fi..." : "Scan Wi-Fi Macs", systemImage: "laptopcomputer.and.iphone")
                            }
                            if client.isScanning {
                                ProgressView().controlSize(.small)
                            }
                            Button("Paste Invite & Connect") {
                                if let clip = NSPasteboard.general.string(forType: .string),
                                   let parsed = RemoteMacClient.parsePairingInvite(clip) {
                                    hostInput = parsed.host
                                    portInput = parsed.port
                                    pinInput = parsed.pin
                                    client.connect(host: parsed.host, port: Int(parsed.port) ?? 0, pin: parsed.pin)
                                } else {
                                    client.errorMessage = "No valid MemoryDock invite found in clipboard."
                                }
                            }
                            .buttonStyle(.bordered)
                            Spacer()
                            if let err = client.errorMessage {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }

                        if !client.discoveredMacs.isEmpty {
                            Divider()
                            ForEach(client.discoveredMacs) { mac in
                                HStack {
                                    Image(systemName: "laptopcomputer")
                                        .foregroundStyle(.blue)
                                    Text(mac.name).fontWeight(.medium)
                                    Text("\(mac.host):\(mac.port)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Select") {
                                        hostInput = mac.host
                                        portInput = String(mac.port)
                                    }
                                }
                            }
                        }
                    }
                    .padding(6)
                }

                if let snap = client.remoteSnapshot {
                    GroupBox("Remote Mac: \(snap.hostName) (\(client.connectedEndpoint))") {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("RAM: \(formatBytes(snap.usedBytes)) / \(formatBytes(snap.totalBytes))")
                                    .font(.headline)
                                Spacer()
                                Button {
                                    showAnyDeskSheet = true
                                } label: {
                                    Label("Live Remote Control (AnyDesk Mode)", systemImage: "cursorarrow.click.2")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.purple)

                                if !client.currentHostOnly.hasPrefix("http") {
                                    Button {
                                        RemotePCLauncher.openScreenSharing(host: client.currentHostOnly, username: pcUserInput)
                                    } label: {
                                        Label("Apple VNC", systemImage: "rectangle.on.rectangle")
                                    }
                                    .buttonStyle(.bordered)
                                }
                                Button("Live Screen Preview") {
                                    Task { await client.fetchScreenPreview() }
                                }
                                Button("Lock Screen") {
                                    client.sendAction(path: "/lock-screen")
                                }
                                Button("Sleep Display") {
                                    client.sendAction(path: "/sleep-display")
                                }
                                Button {
                                    client.sendAction(path: "/low-ram")
                                } label: {
                                    Label("Free RAM Now (Remote)", systemImage: "bolt.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.green)
                            }

                            if let screenImg = client.remoteScreenImage {
                                Image(nsImage: screenImg)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxHeight: 280)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                            }

                            ProgressView(value: snap.totalBytes > 0 ? Double(snap.usedBytes) / Double(snap.totalBytes) : 0)
                                .tint(.blue)

                            Divider()

                            Text("Remote Running Apps (\(snap.apps.count))")
                                .font(.subheadline.bold())
                            ForEach(snap.apps.prefix(10)) { app in
                                HStack {
                                    Text(app.name)
                                    if app.isProtected {
                                        Image(systemName: "pin.fill")
                                            .font(.caption)
                                            .foregroundStyle(.blue)
                                    }
                                    Spacer()
                                    Text(formatBytes(app.rssBytes))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                    Button("Quit") {
                                        client.sendAction(path: "/quit-app", body: ["pid": app.pid, "force": false])
                                    }
                                    .disabled(app.isProtected)
                                }
                            }

                            if !snap.services.isEmpty {
                                Divider()
                                Text("Remote Databases & Background")
                                    .font(.subheadline.bold())
                                ForEach(snap.services) { svc in
                                    HStack {
                                        Circle()
                                            .fill(svc.isRunning ? Color.green : Color.gray.opacity(0.4))
                                            .frame(width: 8, height: 8)
                                        Text(svc.name)
                                        Spacer()
                                        Button(svc.isRunning ? "Turn Off" : "Turn On") {
                                            client.sendAction(path: "/toggle-service", body: ["id": svc.id])
                                        }
                                    }
                                }
                            }

                            if !snap.volumes.isEmpty {
                                Divider()
                                Text("Remote Drives")
                                    .font(.subheadline.bold())
                                ForEach(snap.volumes) { vol in
                                    HStack {
                                        Image(systemName: vol.isNetwork ? "wifi" : (vol.isExternal ? "externaldrive.fill" : "internaldrive.fill"))
                                        Text(vol.name)
                                        Spacer()
                                        Text("\(formatBytes(vol.availableBytes)) free")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if vol.isExternal {
                                            Button("Eject") {
                                                client.sendAction(path: "/eject-volume", body: ["mountPath": vol.mountPath])
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                GroupBox("Full Desktop / Terminal Control (Any Mac, Windows, or Linux PC)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            TextField("Target PC IP / Hostname", text: $pcHostInput)
                                .textFieldStyle(.roundedBorder)
                            TextField("Username (optional)", text: $pcUserInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 160)
                        }
                        HStack(spacing: 10) {
                            Button("Screen Sharing (VNC)") {
                                RemotePCLauncher.openScreenSharing(host: pcHostInput, username: pcUserInput)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(pcHostInput.trimmingCharacters(in: .whitespaces).isEmpty)

                            Button("Encrypted Screen (SSH + VNC)") {
                                RemotePCLauncher.openSSH(host: pcHostInput, username: pcUserInput, localForwardVNC: true)
                            }
                            .buttonStyle(.bordered)
                            .disabled(pcHostInput.trimmingCharacters(in: .whitespaces).isEmpty)

                            Button("SSH Terminal") {
                                RemotePCLauncher.openSSH(host: pcHostInput, username: pcUserInput, localForwardVNC: false)
                            }
                            .buttonStyle(.bordered)
                            .disabled(pcHostInput.trimmingCharacters(in: .whitespaces).isEmpty)

                            Button("Windows RDP") {
                                RemotePCLauncher.openRDP(host: pcHostInput)
                            }
                            .buttonStyle(.bordered)
                            .disabled(pcHostInput.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    .padding(6)
                }
            }
            .padding()
        }
        .sheet(isPresented: $showAnyDeskSheet) {
            RemoteDesktopControlSheet(client: client, hostName: client.remoteSnapshot?.hostName ?? "Remote Mac")
        }
    }
}

struct RemoteDesktopControlSheet: View {
    @ObservedObject var client: RemoteMacClient
    let hostName: String
    @Environment(\.dismiss) private var dismiss

    @State private var textInput = ""
    @State private var rightClickMode = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Live Remote Control — \(hostName)")
                        .font(.headline)
                    Text("AES-256-GCM Encrypted • Click or double-click anywhere on the screen to control")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Right-Click Mode", isOn: $rightClickMode)
                    .toggleStyle(.checkbox)
                Button(client.isStreamingScreen ? "Pause Stream" : "Resume Stream") {
                    if client.isStreamingScreen {
                        client.stopScreenStream()
                    } else {
                        client.startScreenStream()
                    }
                }
                Button("Close") {
                    client.stopScreenStream()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            GeometryReader { geo in
                ZStack {
                    Color.black
                    if let img = client.remoteScreenImage {
                        let imageSize = img.size
                        let frameSize = fittedSize(imageSize: imageSize, containerSize: geo.size)
                        Image(nsImage: img)
                            .resizable()
                            .frame(width: frameSize.width, height: frameSize.height)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { location in
                                let nx = Double(location.x / max(1, frameSize.width))
                                let ny = Double(location.y / max(1, frameSize.height))
                                client.sendInput(type: "doubleClick", payload: ["x": nx, "y": ny])
                            }
                            .onTapGesture(count: 1) { location in
                                let nx = Double(location.x / max(1, frameSize.width))
                                let ny = Double(location.y / max(1, frameSize.height))
                                client.sendInput(type: rightClickMode ? "rightClick" : "leftClick", payload: ["x": nx, "y": ny])
                            }
                    } else {
                        ProgressView("Connecting live screen stream...")
                            .foregroundStyle(.white)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 8) {
                TextField("Type text to send to remote Mac...", text: $textInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { sendTypedText() }
                Button("Send Text") { sendTypedText() }
                    .buttonStyle(.borderedProminent)
                    .disabled(textInput.isEmpty)

                Divider().frame(height: 20)

                Group {
                    Button("Return") { client.sendInput(type: "key", payload: ["key": "return"]) }
                    Button("Backspace") { client.sendInput(type: "key", payload: ["key": "backspace"]) }
                    Button("Tab") { client.sendInput(type: "key", payload: ["key": "tab"]) }
                    Button("Esc") { client.sendInput(type: "key", payload: ["key": "escape"]) }
                    Button("↑") { client.sendInput(type: "scroll", payload: ["deltaY": 120]) }
                    Button("↓") { client.sendInput(type: "scroll", payload: ["deltaY": -120]) }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding()
        .frame(minWidth: 920, minHeight: 620)
        .onAppear {
            client.startScreenStream()
        }
        .onDisappear {
            client.stopScreenStream()
        }
    }

    private func sendTypedText() {
        guard !textInput.isEmpty else { return }
        client.sendInput(type: "text", payload: ["text": textInput])
        textInput = ""
    }

    private func fittedSize(imageSize: NSSize, containerSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, containerSize.width > 0, containerSize.height > 0 else {
            return containerSize
        }
        let scale = min(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }
}
