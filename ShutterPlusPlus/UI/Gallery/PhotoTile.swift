import SwiftUI

struct PhotoTile: View, Equatable {
    let photo: CameraPhoto
    let isSelected: Bool
    let isImported: Bool
    let isSelecting: Bool
    let bucket: ImageSizeBucket
    let namespace: Namespace.ID
    let onTap: () -> Void
    let onPreview: () -> Void
    let onToggleSelect: () -> Void
    let onSaveSingle: () -> Void

    static func == (lhs: PhotoTile, rhs: PhotoTile) -> Bool {
        lhs.photo.id == rhs.photo.id
            && lhs.isSelected == rhs.isSelected
            && lhs.isImported == rhs.isImported
            && lhs.isSelecting == rhs.isSelecting
            && lhs.bucket == rhs.bucket
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            CameraImageView(url: photo.thumbnailURL, diskKey: photo.itemDedupeKey, bucket: bucket) { uiImage in
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } placeholder: {
                Color(.secondarySystemBackground)
            } failure: {
                Color(.secondarySystemBackground)
                    .overlay(
                        Image(systemName: "photo")
                            .foregroundStyle(.tertiary)
                    )
            }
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
        .matchedTransitionSource(id: photo.id, in: namespace)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .contextMenu {
            Button(action: onPreview) {
                Label("Preview", systemImage: "eye")
            }
            Button(action: onToggleSelect) {
                Label(isSelected ? "Deselect" : "Select", systemImage: "checkmark.circle")
            }
            Button(action: onSaveSingle) {
                Label(isImported ? "Save Again" : "Save JPEG", systemImage: "square.and.arrow.down")
            }
        }
    }
}
