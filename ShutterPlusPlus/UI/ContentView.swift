import SwiftUI

struct ContentView: View {
    @ObservedObject var store: CameraStore
    @StateObject private var vm: CameraSessionViewModel
    @Environment(\.scenePhase) private var scenePhase

    @State private var showScanner = false
    @State private var showManualAdd = false
    @State private var showSettings = false

    init(store: CameraStore) {
        self.store = store
        _vm = StateObject(wrappedValue: CameraSessionViewModel(store: store))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch vm.state {
                case .connected(let info, let mode):
                    CameraGalleryView(vm: vm, info: info, mode: mode)
                default:
                    connectHomeList
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if case .connected = vm.state {
                        Menu {
                            Button {
                                Task { await vm.refreshPhotos() }
                            } label: {
                                Label("Refresh", systemImage: "arrow.clockwise")
                            }
                            Button {
                                showSettings = true
                            } label: {
                                Label("Settings", systemImage: "gear")
                            }
                            Divider()
                            Button(role: .destructive) {
                                Task { await vm.disconnect() }
                            } label: {
                                Label("Disconnect", systemImage: "wifi.slash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    } else {
                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                    }
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { payload in
                    Task { await vm.connectFromQR(payload) }
                }
            }
            .sheet(isPresented: $showManualAdd) {
                ManualConnectSheet { camera in
                    store.upsertCamera(camera)
                    Task { await vm.connect(to: camera) }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsSheet(store: store)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { await vm.verifyConnectionOnForeground() }
                }
            }
        }
    }

    private var connectHomeList: some View {
        List {
            statusSection

            Section {
                Button {
                    showScanner = true
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Scan Camera QR")
                                .font(.body.weight(.semibold))
                            Text("Join Wi-Fi automatically and save camera")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "qrcode.viewfinder")
                            .foregroundStyle(.orange)
                    }
                }

                Button {
                    Task { await vm.connectDirectly() }
                } label: {
                    Label("Already on Camera Wi-Fi", systemImage: "wifi")
                }

                Button {
                    showManualAdd = true
                } label: {
                    Label("Enter Wi-Fi Manually", systemImage: "keyboard")
                }
            } header: {
                Text("Connect")
            }

            if !store.savedCameras.isEmpty {
                Section {
                    ForEach(store.savedCameras) { camera in
                        Button {
                            Task { await vm.connect(to: camera) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "camera.fill")
                                    .foregroundStyle(.orange)
                                    .frame(width: 24)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(camera.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(camera.ssid)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            store.removeCamera(store.savedCameras[index])
                        }
                    }
                } header: {
                    Text("Saved Cameras")
                }
            }

            Section {
                Label("Open Network → Send to Smartphone on your camera.", systemImage: "1.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Label("Choose Select on This Device to auto-pull, or Select on Smartphone to browse.", systemImage: "2.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Label("Scan the QR code once — reconnect in one tap next time.", systemImage: "3.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } header: {
                Text("How to Transfer")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("shutter++")
        .navigationBarTitleDisplayMode(.large)
    }

    @ViewBuilder
    private var statusSection: some View {
        switch vm.state {
        case .idle:
            if let banner = vm.statusBanner {
                Section {
                    let isDisconnect = banner.localizedCaseInsensitiveContains("disconnect")
                        || banner.localizedCaseInsensitiveContains("lost")
                    Label(banner, systemImage: isDisconnect ? "wifi.slash" : "checkmark.circle.fill")
                        .foregroundStyle(isDisconnect ? Color.secondary : Color.green)
                }
            }
        case .joiningWiFi(let ssid):
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Joining Wi-Fi…")
                            .font(.subheadline.weight(.medium))
                        Text(ssid)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case .probing:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Connecting to camera…")
                            .font(.subheadline.weight(.medium))
                        Text("192.168.122.1:64321")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case .loadingPhotos:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Loading photos…")
                        .font(.subheadline.weight(.medium))
                }
            }
        case .error(let message):
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Connection Failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        case .connected:
            EmptyView()
        }
    }
}
