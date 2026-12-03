import SwiftUI

struct CameraGalleryView: View {
    @ObservedObject var vm: CameraSessionViewModel
    let session: ConnectedSession

    @Namespace private var photoNamespace
    @State private var isSelecting = false
    @State private var columnCount = 3
    @State private var lightbox: LightboxSession?

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 2), count: columnCount)
    }

    private var tileBucket: ImageSizeBucket {
        columnCount == 3 ? .gridStandard : .gridCompact
    }

    var body: some View {
        Group {
            if vm.photos.isEmpty && !session.isListing {
                ContentUnavailableView {
                    Label("No Photos", systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text("Select photos on your camera, or switch to Select on Smartphone.")
                } actions: {
                    Button("Refresh") {
                        vm.refreshPhotos()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if vm.displayedPhotos.isEmpty && vm.onlyNew && !session.isListing {
                ContentUnavailableView {
                    Label("All Caught Up", systemImage: "checkmark.circle")
                } description: {
                    Text("Every photo on this camera is already in your library.")
                } actions: {
                    Button("Show All Photos") {
                        vm.onlyNew = false
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                galleryGrid
            }
        }
        .navigationTitle(session.info.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(isSelecting ? "Done" : "Select") {
                    withAnimation(.snappy(duration: 0.2)) {
                        isSelecting.toggle()
                        if !isSelecting {
                            vm.clearSelection()
                        }
                    }
                }
                .fontWeight(isSelecting ? .semibold : .regular)
                .disabled(vm.displayedPhotos.isEmpty)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            topBanners
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomToolbar
        }
        .fullScreenCover(item: $lightbox) { item in
            PhotoLightboxView(
                photos: item.photos,
                activePhotoID: Binding(
                    get: { lightbox?.activePhotoID ?? item.activePhotoID },
                    set: { lightbox?.activePhotoID = $0 }
                ),
                vm: vm
            )
            .navigationTransition(.zoom(sourceID: lightbox?.activePhotoID ?? item.activePhotoID, in: photoNamespace))
        }
    }

    @ViewBuilder
    private var topBanners: some View {
        VStack(spacing: 0) {
            if let progress = vm.transferProgress {
                TransferProgressBanner(progress: progress) {
                    vm.cancelTransfer()
                }
            } else if let banner = vm.banner {
                StatusBannerView(banner: banner) {
                    withAnimation { vm.banner = nil }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
            }

            if !vm.photos.isEmpty {
                HStack(spacing: 10) {
                    Picker("Filter", selection: $vm.onlyNew) {
                        Text("All (\(vm.photos.count))").tag(false)
                        Text("New (\(vm.newPhotoCount))").tag(true)
                    }
                    .pickerStyle(.segmented)

                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            columnCount = columnCount == 3 ? 4 : 3
                        }
                    } label: {
                        Image(systemName: columnCount == 3 ? "square.grid.4x3.fill" : "square.grid.3x3.fill")
                            .font(.subheadline)
                            .frame(width: 32, height: 30)
                    }
                    .buttonStyle(.bordered)
                    .tint(.secondary)
                    .accessibilityLabel("Toggle grid size")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
            }
        }
    }

    private var galleryGrid: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 2, pinnedViews: [.sectionHeaders]) {
                ForEach(vm.displayedSections) { section in
                    Section {
                        ForEach(section.photos) { photo in
                            PhotoTile(
                                photo: photo,
                                isSelected: vm.selectedIDs.contains(photo.id),
                                isImported: vm.isImported(photo),
                                isSelecting: isSelecting,
                                bucket: tileBucket,
                                namespace: photoNamespace,
                                onTap: {
                                    if isSelecting {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        vm.toggleSelection(photo)
                                    } else {
                                        openLightbox(at: photo)
                                    }
                                },
                                onPreview: {
                                    openLightbox(at: photo)
                                },
                                onToggleSelect: {
                                    isSelecting = true
                                    vm.toggleSelection(photo)
                                },
                                onSaveSingle: {
                                    vm.downloadSingle(photo, forceOverwrite: true)
                                }
                            )
                            .equatable()
                        }
                    } header: {
                        sectionHeader(section)
                    }
                }
            }

            if session.isListing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(vm.photos.isEmpty ? "Loading photos…" : "Loading older photos…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }
        }
        .refreshable {
            vm.refreshPhotos()
        }
    }

    private func openLightbox(at photo: CameraPhoto) {
        let snapshot = vm.displayedPhotos
        guard !snapshot.isEmpty else { return }
        lightbox = LightboxSession(photos: snapshot, activePhotoID: photo.id)
    }

    private func sectionHeader(_ section: PhotoSection) -> some View {
        HStack {
            Text(section.title)
                .font(.subheadline.weight(.semibold))
            Text("\(section.photos.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if isSelecting {
                let allSelected = vm.isSectionFullySelected(section)
                Button(allSelected ? "Deselect" : "Select All") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    vm.toggleSectionSelection(section)
                }
                .font(.caption.weight(.semibold))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var bottomToolbar: some View {
        HStack {
            if !vm.selectedIDs.isEmpty {
                Button("Deselect All") {
                    vm.clearSelection()
                }

                Spacer()

                Button {
                    vm.downloadSelected()
                } label: {
                    Label("Save \(vm.selectedIDs.count)", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.isTransferring)
            } else {
                Button("Select New") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    isSelecting = true
                    vm.selectAllUnimported()
                }
                .disabled(vm.newPhotoCount == 0)

                Spacer()

                Text("\(vm.displayedPhotos.count) photos")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    vm.downloadVisible()
                } label: {
                    Label("Save All", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.displayedPhotos.isEmpty || vm.isTransferring)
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

private struct TransferProgressBanner: View {
    let progress: TransferProgress
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.currentFilename ?? "Saving…")
                    .font(.caption.monospaced().weight(.medium))
                Spacer()
                if let rate = progress.bytesPerSecond {
                    Text("\(rate / 1_000_000, specifier: "%.1f") MB/s")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                Text("\(progress.finishedCount) of \(progress.total)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Button("Cancel", action: onCancel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                    .padding(.leading, 6)
            }
            ProgressView(value: progress.overallFraction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
    }
}
