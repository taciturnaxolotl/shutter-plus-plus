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
                    homeView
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
                QRScannerSheet(
                    onScan: { payload in
                        vm.connectFromQR(payload)
                    },
                    onManualEntry: {
                        showManualAdd = true
                    }
                )
            }
            .sheet(isPresented: $showManualAdd) {
                ManualConnectSheet { camera in
                    store.upsertCamera(camera)
                    vm.connect(to: camera)
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsSheet(store: store)
            }
            .task {
                await vm.autoDetectIfIdle()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { await vm.handleSceneActive() }
                }
            }
        }
    }

    @ViewBuilder
    private var homeView: some View {
        if store.savedCameras.isEmpty && !vm.state.isBusy && vm.statusBanner == nil && !isErrorState {
            firstRunView
        } else {
            camerasListView
        }
    }

    private var isErrorState: Bool {
        if case .error = vm.state { return true }
        return false
    }

    private var firstRunView: some View {
        ContentUnavailableView {
            Label("Add a Camera", systemImage: "camera.viewfinder")
        } description: {
            Text("Open Send to Smartphone on your Sony camera and scan the QR code.")
        } actions: {
            Button {
                showScanner = true
            } label: {
                Label("Scan QR Code", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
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

                                if vm.connectingCameraID == camera.id && vm.state.isBusy {
                                    ProgressView()
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .disabled(vm.state.isBusy)
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            store.removeCamera(store.savedCameras[index])
                        }
                    }
                } header: {
                    Text("Cameras")
                } footer: {
                    Text("Open Send to Smartphone on your camera, then tap to connect.")
                }
            }

            Section {
                Button {
                    showScanner = true
                } label: {
                    Label("Add Camera via QR", systemImage: "qrcode.viewfinder")
                }
                .disabled(vm.state.isBusy)
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await vm.autoDetectIfIdle()
        }
        .navigationTitle("shutter++")
        .navigationBarTitleDisplayMode(.large)
    }

    @ViewBuilder
    private var statusSection: some View {
        switch vm.state {
        case .idle:
            if let banner = vm.statusBanner {
                Section {
                    HStack {
                        let isDisconnect = banner.localizedCaseInsensitiveContains("disconnect")
                        Label(banner, systemImage: isDisconnect ? "wifi.slash" : "checkmark.circle.fill")
                            .foregroundStyle(isDisconnect ? Color.secondary : Color.green)
                        Spacer()
                        Button {
                            withAnimation { vm.statusBanner = nil }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        case .joiningWiFi(let name):
            connectingSection("Connecting to \(name)…")
        case .probing:
            connectingSection("Finding camera…")
        case .loadingPhotos:
            connectingSection("Loading photos…")
        case .error(let message):
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .padding(.top, 2)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        withAnimation { vm.state = .idle }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 2)
            }
        case .connected:
            EmptyView()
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
