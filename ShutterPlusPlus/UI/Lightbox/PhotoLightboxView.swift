import SwiftUI

struct LightboxSession: Identifiable, Equatable {
    let id = UUID()
    let photos: [CameraPhoto]
    var activePhotoID: String
}

struct PhotoLightboxView: View {
    let photos: [CameraPhoto]
    @Binding var activePhotoID: String
    @ObservedObject var vm: CameraSessionViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var chromeVisible = true

    private var currentIndex: Int {
        photos.firstIndex(where: { $0.id == activePhotoID }) ?? 0
    }

    var body: some View {
        let index = currentIndex
        let photo = photos[index]

        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $activePhotoID) {
                ForEach(photos) { item in
                    CameraImageView(
                        url: item.previewURL,
                        placeholderURL: item.thumbnailURL,
                        bucket: .preview
                    ) { uiImage in
                        ZoomableScrollView(image: uiImage) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                chromeVisible.toggle()
                            }
                        }
                    } placeholder: {
                        ProgressView().tint(.white)
                    } failure: {
                        ContentUnavailableView("Preview Unavailable", systemImage: "exclamationmark.triangle")
                            .preferredColorScheme(.dark)
                    }
                    .ignoresSafeArea()
                    .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if chromeVisible {
                VStack(spacing: 0) {
                    LightboxTopBar(
                        title: photo.title,
                        positionText: "\(index + 1) of \(photos.count)",
                        isSelected: vm.selectedIDs.contains(photo.id),
                        onClose: { dismiss() },
                        onToggleSelect: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            vm.toggleSelection(photo)
                        }
                    )

                    Spacer()

                    LightboxBottomBar(
                        photo: photo,
                        isImported: vm.isImported(photo),
                        isBusy: vm.isTransferring,
                        onSave: {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            vm.downloadSingle(photo, forceOverwrite: true)
                        }
                    )
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!chromeVisible)
    }
}

private struct LightboxTopBar: View {
    let title: String
    let positionText: String
    let isSelected: Bool
    let onClose: () -> Void
    let onToggleSelect: () -> Void

    var body: some View {
        HStack {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }

            Spacer()

            VStack(spacing: 1) {
                Text(title)
                    .font(.subheadline.monospaced().weight(.semibold))
                    .foregroundStyle(.white)
                Text(positionText)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
            }

            Spacer()

            Button(action: onToggleSelect) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? .orange : .white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(
            LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }
}

private struct LightboxBottomBar: View {
    let photo: CameraPhoto
    let isImported: Bool
    let isBusy: Bool
    let onSave: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let res = photo.resolutionLabel {
                        Text(res)
                            .font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    if let bytes = photo.estimatedBytes {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                            .font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                if isImported {
                    Label("Saved to Photos", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            Spacer()

            Button(action: onSave) {
                Label(isImported ? "Save Again" : "Save JPEG", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }
}
