import SwiftUI
import UIKit

struct CameraGalleryView: View {
    @ObservedObject var vm: CameraSessionViewModel
    let info: CameraDeviceInfo
    let mode: TransferMode

    @Namespace private var photoNamespace
    @State private var isSelecting = false
    @State private var onlyNew = false
    @State private var columnCount = 3
    @State private var lightboxPhotoID: String?

    private var displayedSections: [PhotoSection] {
        vm.sections(onlyNew: onlyNew)
    }

    private var displayedPhotos: [CameraPhoto] {
        displayedSections.flatMap(\.photos)
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 2), count: columnCount)
    }

    var body: some View {
        Group {
            if vm.photos.isEmpty && !vm.isLoadingMore {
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
            } else if displayedPhotos.isEmpty && onlyNew {
                ContentUnavailableView {
                    Label("All Caught Up", systemImage: "checkmark.circle")
                } description: {
                    Text("Every photo on this camera is already in your library.")
                } actions: {
                    Button("Show All Photos") {
                        onlyNew = false
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                galleryScrollView
            }
        }
        .navigationTitle(info.friendlyName)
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
                .disabled(displayedPhotos.isEmpty)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            topBanners
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomToolbar
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { lightboxPhotoID != nil },
                set: { if !$0 { lightboxPhotoID = nil } }
            )
        ) {
            if let currentID = lightboxPhotoID, !displayedPhotos.isEmpty {
                PhotoLightboxView(
                    photos: displayedPhotos,
                    activePhotoID: Binding(
                        get: { lightboxPhotoID ?? currentID },
                        set: { lightboxPhotoID = $0 }
                    ),
                    vm: vm
                )
                .navigationTransition(.zoom(sourceID: lightboxPhotoID ?? currentID, in: photoNamespace))
            }
        }
    }

    @ViewBuilder
    private var topBanners: some View {
        VStack(spacing: 0) {
            if let progress = vm.transferProgress {
                transferBanner(progress)
            } else if let banner = vm.statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(banner)
                        .font(.subheadline)
                    Spacer()
                    Button {
                        withAnimation { vm.statusBanner = nil }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
            }

            if !vm.photos.isEmpty {
                HStack(spacing: 10) {
                    Picker("Filter", selection: $onlyNew) {
                        Text("All (\(vm.photos.count))").tag(false)
                        let newCount = vm.photos.filter { !vm.store.isImported($0) }.count
                        Text("New (\(newCount))").tag(true)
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

    private var galleryScrollView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(displayedSections) { section in
                    Section {
                        LazyVGrid(columns: gridColumns, spacing: 2) {
                            ForEach(section.photos) { photo in
                                photoTile(photo)
                            }
                        }
                        .padding(.bottom, 16)
                    } header: {
                        sectionHeader(section)
                    }
                }

                if vm.isLoadingMore {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading older photos…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
            }
        }
        .refreshable {
            await vm.refreshPhotos()
        }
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

    private func transferBanner(_ progress: TransferProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.currentFilename ?? "Saving…")
                    .font(.caption.monospaced().weight(.medium))
                Spacer()
                Text("\(progress.completed + progress.skipped + progress.failed) of \(progress.total)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Button("Cancel") {
                    vm.cancelTransfer()
                }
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

    private func photoTile(_ photo: CameraPhoto) -> some View {
        let isSelected = vm.selectedIDs.contains(photo.id)
        let isImported = vm.store.isImported(photo)

        return ZStack(alignment: .bottomTrailing) {
            CameraAsyncImage(
                url: photo.thumbnailURL,
                targetPixelSize: columnCount == 3 ? 360 : 260,
                contentMode: .fill
            )
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .aspectRatio(1, contentMode: .fit)
            .clipped()

            if isSelected {
                Color.black.opacity(0.22)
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
                } else if isSelecting {
                    Image(systemName: "circle")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.85))
                        .shadow(color: .black.opacity(0.45), radius: 2)
                }
            }
            .padding(6)
        }
        .matchedTransitionSource(id: photo.id, in: photoNamespace)
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                vm.toggleSelection(photo)
            } else {
                lightboxPhotoID = photo.id
            }
        }
        .contextMenu {
            Button {
                lightboxPhotoID = photo.id
            } label: {
                Label("Preview", systemImage: "eye")
            }
            Button {
                isSelecting = true
                vm.toggleSelection(photo)
            } label: {
                Label(isSelected ? "Deselect" : "Select", systemImage: "checkmark.circle")
            }
            Button {
                Task { await vm.downloadSingle(photo) }
            } label: {
                Label(isImported ? "Save Again" : "Save JPEG", systemImage: "square.and.arrow.down")
            }
        }
    }

    private var bottomToolbar: some View {
        HStack {
            if !vm.selectedIDs.isEmpty {
                Button("Deselect All") {
                    vm.clearSelection()
                }

                Spacer()

                Button {
                    Task {
                        await vm.downloadSelected()
                        if vm.selectedIDs.isEmpty {
                            isSelecting = false
                        }
                    }
                } label: {
                    Label("Save \(vm.selectedIDs.count)", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.transferProgress != nil)
            } else {
                Button("Select New") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    isSelecting = true
                    vm.selectAllUnimported()
                }
                .disabled(displayedPhotos.isEmpty)

                Spacer()

                Text("\(displayedPhotos.count) photos")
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
                .disabled(displayedPhotos.isEmpty || vm.transferProgress != nil)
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

// MARK: - Full-Screen Swipeable Lightbox with Native Zoom Transition

private struct PhotoLightboxView: View {
    let photos: [CameraPhoto]
    @Binding var activePhotoID: String
    @ObservedObject var vm: CameraSessionViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var chromeVisible = true

    private var currentIndex: Int {
        photos.firstIndex(where: { $0.id == activePhotoID }) ?? 0
    }

    private var currentPhoto: CameraPhoto {
        photos[currentIndex]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $activePhotoID) {
                ForEach(photos) { photo in
                    NativeZoomablePhotoView(photo: photo) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            chromeVisible.toggle()
                        }
                    }
                    .ignoresSafeArea()
                    .tag(photo.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if chromeVisible {
                VStack(spacing: 0) {
                    // Top bar
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                        }

                        Spacer()

                        VStack(spacing: 1) {
                            Text(currentPhoto.title)
                                .font(.subheadline.monospaced().weight(.semibold))
                                .foregroundStyle(.white)
                            Text("\(currentIndex + 1) of \(photos.count)")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.75))
                        }

                        Spacer()

                        let selected = vm.selectedIDs.contains(currentPhoto.id)
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            vm.toggleSelection(currentPhoto)
                        } label: {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selected ? .orange : .white)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                    .background(
                        LinearGradient(
                            colors: [.black.opacity(0.65), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .ignoresSafeArea(edges: .top)
                    )

                    Spacer()

                    // Bottom metadata + save bar
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                if let res = currentPhoto.resolutionLabel {
                                    Text(res)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                                if let bytes = currentPhoto.estimatedBytes {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.white.opacity(0.7))
                                }
                            }
                            if vm.store.isImported(currentPhoto) {
                                Label("Saved to Photos", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }

                        Spacer()

                        let isImported = vm.store.isImported(currentPhoto)
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            Task { await vm.downloadSingle(currentPhoto) }
                        } label: {
                            Label(
                                isImported ? "Save Again" : "Save JPEG",
                                systemImage: "square.and.arrow.down"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.transferProgress != nil)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.75)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .ignoresSafeArea(edges: .bottom)
                    )
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!chromeVisible)
    }
}

// MARK: - Native UIScrollView Zoomable Image (Photos.app feel)

private struct NativeZoomablePhotoView: View {
    let photo: CameraPhoto
    let onSingleTap: () -> Void

    @State private var uiImage: UIImage?
    @State private var failed = false

    init(photo: CameraPhoto, onSingleTap: @escaping () -> Void) {
        self.photo = photo
        self.onSingleTap = onSingleTap
        // Seed immediately with cached preview or cached thumbnail so the zoom-open animation has zero flash.
        if let previewURL = photo.previewURL, let cached = CameraImageLoader.shared.cachedImage(for: previewURL) {
            _uiImage = State(initialValue: cached)
        } else if let thumbURL = photo.thumbnailURL, let cached = CameraImageLoader.shared.cachedImage(for: thumbURL) {
            _uiImage = State(initialValue: cached)
        }
    }

    var body: some View {
        ZStack {
            if let uiImage {
                ZoomableScrollView(image: uiImage, onSingleTap: onSingleTap)
            } else if failed {
                ContentUnavailableView("Preview Unavailable", systemImage: "exclamationmark.triangle")
                    .preferredColorScheme(.dark)
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .task(id: photo.id) {
            guard let url = photo.previewURL else {
                if uiImage == nil { failed = true }
                return
            }
            if let loaded = await CameraImageLoader.shared.image(for: url, targetPixelSize: 1800) {
                if !Task.isCancelled {
                    uiImage = loaded
                }
            } else if uiImage == nil && !Task.isCancelled {
                failed = true
            }
        }
    }
}

private struct ZoomableScrollView: UIViewRepresentable {
    let image: UIImage
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSingleTap: onSingleTap)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor)
        ])

        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
        }
        context.coordinator.onSingleTap = onSingleTap
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var onSingleTap: () -> Void
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?

        init(onSingleTap: @escaping () -> Void) {
            self.onSingleTap = onSingleTap
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func handleSingleTap() {
            onSingleTap()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView, let imageView else { return }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let zoomScale: CGFloat = 2.75
                let width = scrollView.bounds.width / zoomScale
                let height = scrollView.bounds.height / zoomScale
                let rect = CGRect(
                    x: point.x - width / 2,
                    y: point.y - height / 2,
                    width: width,
                    height: height
                )
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}
