import SwiftUI

struct CameraGalleryView: View {
    @ObservedObject var vm: CameraSessionViewModel
    let info: CameraDeviceInfo
    let mode: TransferMode

    @State private var inspectedPhoto: CameraPhoto?

    private let columns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    var body: some View {
        Group {
            if vm.photos.isEmpty {
                ContentUnavailableView {
                    Label("No Photos", systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text("Select photos on your camera, or switch to Select on Smartphone.")
                } actions: {
                    Button("Refresh") {
                        Task { await vm.refreshPhotos() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ScrollView {
                    if let progress = vm.transferProgress {
                        transferBanner(progress)
                    } else if let banner = vm.statusBanner {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(banner)
                                .font(.subheadline)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.secondary.opacity(0.12))
                    }

                    LazyVGrid(columns: columns, spacing: 2) {
                        ForEach(vm.photos) { photo in
                            photoTile(photo)
                        }
                    }
                }
            }
        }
        .navigationTitle(info.friendlyName)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            bottomToolbar
        }
        .sheet(item: $inspectedPhoto) { photo in
            PhotoDetailSheet(
                photo: photo,
                isImported: vm.store.isImported(photo),
                onSave: {
                    Task { await vm.downloadSingle(photo) }
                }
            )
        }
    }

    private func transferBanner(_ progress: TransferProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.currentFilename ?? "Saving…")
                    .font(.caption.monospaced().weight(.medium))
                Spacer()
                Text("\(progress.completed + progress.skipped + progress.failed) of \(progress.total)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: progress.overallFraction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    private func photoTile(_ photo: CameraPhoto) -> some View {
        let isSelected = vm.selectedIDs.contains(photo.id)
        let isImported = vm.store.isImported(photo)

        return ZStack(alignment: .bottomTrailing) {
            GeometryReader { geo in
                AsyncImage(url: photo.thumbnailURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.width)
                            .clipped()
                    case .failure:
                        Color(.secondarySystemBackground)
                            .overlay(
                                Image(systemName: "photo")
                                    .foregroundStyle(.tertiary)
                            )
                    default:
                        Color(.secondarySystemBackground)
                    }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .contentShape(Rectangle())
            .onTapGesture {
                vm.toggleSelection(photo)
            }
            .contextMenu {
                Button {
                    inspectedPhoto = photo
                } label: {
                    Label("Preview", systemImage: "eye")
                }
                Button {
                    Task { await vm.downloadSingle(photo) }
                } label: {
                    Label("Save JPEG", systemImage: "square.and.arrow.down")
                }
            }

            if isSelected {
                Color.black.opacity(0.18)
                    .allowsHitTesting(false)
            }

            HStack(spacing: 4) {
                if isImported {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green)
                }
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .orange)
                }
            }
            .padding(6)
        }
    }

    private var bottomToolbar: some View {
        HStack {
            if vm.selectedIDs.isEmpty {
                Button("Select New") {
                    vm.selectAllUnimported()
                }
                .disabled(vm.photos.isEmpty)

                Spacer()

                Text("\(vm.photos.count) photos")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    Task { await vm.downloadAll() }
                } label: {
                    Label("Save All", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.photos.isEmpty || vm.transferProgress != nil)
            } else {
                Button("Deselect") {
                    vm.clearSelection()
                }

                Spacer()

                Button {
                    Task { await vm.downloadSelected() }
                } label: {
                    Label("Save \(vm.selectedIDs.count)", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.transferProgress != nil)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }
}

struct PhotoDetailSheet: View {
    let photo: CameraPhoto
    let isImported: Bool
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                AsyncImage(url: photo.previewURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                    case .failure:
                        ContentUnavailableView("Preview Unavailable", systemImage: "exclamationmark.triangle")
                    default:
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(photo.title)
                            .font(.subheadline.monospaced().weight(.medium))
                        if let bytes = photo.estimatedBytes {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        onSave()
                        dismiss()
                    } label: {
                        Label(isImported ? "Save Again" : "Save JPEG", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
            }
            .navigationTitle(photo.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
