import SwiftUI

struct ContentView: View {
    @ObservedObject var store: CameraStore
    @StateObject private var vm: CameraSessionViewModel
    @Environment(\.scenePhase) private var scenePhase

    private enum ActiveSheet: Identifiable {
        case scanner
        case manual
        case settings

        var id: Int { hashValue }
    }

    @State private var activeSheet: ActiveSheet?

    init(store: CameraStore) {
        self.store = store
        _vm = StateObject(wrappedValue: CameraSessionViewModel(store: store))
    }

    var body: some View {
        NavigationStack {
            Group {
                if let session = vm.activeSession {
                    CameraGalleryView(vm: vm, session: session)
                } else {
                    homeView
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if let session = vm.activeSession {
                        Menu {
                            Button {
                                vm.refreshPhotos()
                            } label: {
                                Label("Refresh", systemImage: "arrow.clockwise")
                            }
                            .disabled(vm.isTransferring || session.isListing)

                            Button {
                                activeSheet = .settings
                            } label: {
                                Label("Settings", systemImage: "gear")
                            }

                            Divider()

                            Button(role: .destructive) {
                                vm.disconnect()
                            } label: {
                                Label("Disconnect", systemImage: "wifi.slash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    } else {
                        Button {
                            activeSheet = .settings
                        } label: {
                            Image(systemName: "gearshape")
                        }
                    }
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .scanner:
                    QRScannerSheet(
                        onScan: { parsed in
                            vm.connect(parsedQR: parsed)
                        },
                        onManualEntry: {
                            activeSheet = .manual
                        }
                    )
                case .manual:
                    ManualConnectSheet { camera in
                        vm.addAndConnect(camera)
                    }
                case .settings:
                    SettingsSheet(store: store)
                }
            }
            .task {
                vm.autoDetectIfIdle()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { await vm.handleSceneActive() }
                }
            }
            .onChange(of: keepScreenAwake, initial: true) { _, awake in
                UIApplication.shared.isIdleTimerDisabled = awake
            }
        }
    }

    // Auto-lock drops the camera Wi-Fi link, so stay awake while it's in use.
    private var keepScreenAwake: Bool {
        vm.activeSession != nil || vm.isBusyConnecting
    }

    @ViewBuilder
    private var homeView: some View {
        if store.savedCameras.isEmpty && !vm.isBusyConnecting && vm.banner == nil {
            firstRunView
        } else {
            camerasListView
        }
    }

    private var firstRunView: some View {
        ContentUnavailableView {
            Label("Add a Camera", systemImage: "camera.viewfinder")
        } description: {
            Text("Open Send to Smartphone on your camera and scan the QR code.")
        } actions: {
            Button {
                activeSheet = .scanner
            } label: {
                Label("Scan QR Code", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Button("Add Camera Manually") {
                activeSheet = .manual
            }
            .buttonStyle(.bordered)
        }
        .navigationTitle("shutter++")
        .navigationBarTitleDisplayMode(.large)
    }

    private var camerasListView: some View {
        List {
            statusSection

            if !store.savedCameras.isEmpty {
                Section {
                    ForEach(store.savedCameras) { camera in
                        Button {
                            vm.connect(to: camera)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "camera.fill")
                                    .foregroundStyle(.orange)
                                    .frame(width: 24)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(camera.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if let last = camera.lastConnected {
                                        Text("Connected \(last.formatted(.relative(presentation: .named)))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer()

                                if vm.connectingCameraID == camera.id && vm.isBusyConnecting {
                                    ProgressView()
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .disabled(vm.isBusyConnecting)
                    }
                    .onDelete { offsets in
                        store.removeCameras(at: offsets)
                    }
                } header: {
                    Text("Cameras")
                } footer: {
                    Text("Turn on Wi-Fi transfer on your camera, then tap to connect.")
                }
            }

            Section {
                Button {
                    activeSheet = .scanner
                } label: {
                    Label("Add Camera via QR", systemImage: "qrcode.viewfinder")
                }
                .disabled(vm.isBusyConnecting)

                Button {
                    activeSheet = .manual
                } label: {
                    Label("Add Camera by Wi-Fi Name", systemImage: "wifi")
                }
                .disabled(vm.isBusyConnecting)
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            vm.autoDetectIfIdle()
        }
        .navigationTitle("shutter++")
        .navigationBarTitleDisplayMode(.large)
    }

    @ViewBuilder
    private var statusSection: some View {
        switch vm.phase {
        case .idle:
            if let banner = vm.banner {
                Section {
                    StatusBannerView(banner: banner) {
                        withAnimation { vm.banner = nil }
                    }
                }
            }
        case .joiningWiFi(_, let name):
            connectingSection("Connecting to \(name)…")
        case .probing:
            connectingSection("Finding camera…")
        case .loadingInitial:
            connectingSection("Loading photos…")
        }
    }

    private func connectingSection(_ label: String) -> some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                Text(label)
                    .font(.subheadline)
                Spacer()
                Button("Cancel") {
                    vm.cancelConnect()
                }
                .font(.subheadline)
            }
        }
    }
}
