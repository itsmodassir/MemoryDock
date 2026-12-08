import SwiftUI

struct iPhoneControlView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var discovery: iPhoneDiscoveryManager
    @ObservedObject var webRemote: iPhoneWebRemoteServer

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupBox("Discover & Control iPhone (Same Wi-Fi / USB)") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Button {
                                if discovery.isScanning {
                                    discovery.stopScan()
                                } else {
                                    discovery.scan()
                                }
                            } label: {
                                Label(
                                    discovery.isScanning ? "Scanning Wi-Fi..." : "Scan iPhones on Wi-Fi",
                                    systemImage: "iphone.radiowaves.left.and.right"
                                )
                            }
                            .buttonStyle(.borderedProminent)

                            if discovery.isScanning {
                                ProgressView().controlSize(.small)
                            }

                            Spacer()

                            Button {
                                iPhoneDiscoveryManager.openiPhoneMirroring()
                            } label: {
                                Label("iPhone Mirroring", systemImage: "iphone.and.arrow.forward")
                            }
                            .buttonStyle(.bordered)

                            Button("Finder Sync") {
                                iPhoneDiscoveryManager.openFinder()
                            }
                            .buttonStyle(.bordered)

                            Button("QuickTime") {
                                iPhoneDiscoveryManager.openQuickTime()
                            }
                            .buttonStyle(.bordered)
                        }

                        if let msg = discovery.statusMessage {
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if !discovery.devices.isEmpty {
                            Divider()
                            ForEach(discovery.devices) { device in
                                HStack(spacing: 12) {
                                    Image(systemName: "iphone")
                                        .font(.title3)
                                        .foregroundStyle(.blue)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.name)
                                            .fontWeight(.semibold)
                                        Text("\(device.model) • \(device.osVersion) • \(device.transport)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(device.state)
                                        .font(.caption2)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(.green.opacity(0.15), in: Capsule())
                                        .foregroundStyle(.green)
                                    Button("Mirror & Control") {
                                        iPhoneDiscoveryManager.openiPhoneMirroring()
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("iPhone Web Remote (Control This Mac from iPhone Safari on Same Wi-Fi)") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Toggle("Enable iPhone Web Remote", isOn: Binding(
                                get: { webRemote.isRunning },
                                set: {
                                    webRemote.viewModel = vm
                                    webRemote.toggle($0)
                                }
                            ))
                            Spacer()
                            Text(webRemote.statusText)
                                .font(.caption)
                                .foregroundStyle(webRemote.isRunning ? .green : .secondary)
                        }

                        if webRemote.isRunning, let urlStr = webRemote.remoteURLString {
                            HStack(alignment: .top, spacing: 18) {
                                if let qr = iPhoneWebRemoteServer.generateQRCode(from: urlStr) {
                                    Image(nsImage: qr)
                                        .interpolation(.none)
                                        .resizable()
                                        .frame(width: 140, height: 140)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }

                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Scan this QR code with your iPhone Camera (on the same Wi-Fi):")
                                        .font(.callout.bold())
                                    Text(urlStr)
                                        .font(.caption)
                                        .monospaced()
                                        .textSelection(.enabled)
                                    HStack {
                                        Text("PIN: **\(webRemote.pin)**")
                                            .font(.caption)
                                        Button("New PIN") {
                                            webRemote.regeneratePIN()
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                    if let log = webRemote.lastActionLog {
                                        Text("Last iPhone action: \(log)")
                                            .font(.caption)
                                            .foregroundStyle(.blue)
                                    }
                                }
                            }
                        }
                    }
                    .padding(6)
                }
            }
            .padding()
        }
        .onAppear {
            webRemote.viewModel = vm
            if discovery.devices.isEmpty && !discovery.isScanning {
                discovery.scan()
            }
        }
    }
}
