import SwiftUI
import UIKit

struct StatusBannerView: View {
    let banner: StatusBanner
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
            Text(banner.text)
                .font(.subheadline)
                .foregroundStyle(banner.kind == .info ? .secondary : .primary)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
    }

    private var iconName: String {
        switch banner.kind {
        case .success: return "checkmark.circle.fill"
        case .info: return "wifi.slash"
        case .warning: return "exclamationmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch banner.kind {
        case .success: return .green
        case .info: return .secondary
        case .warning: return .orange
        case .failure: return .red
        }
    }
}

/// Unified cached image loader view supporting size buckets and optional thumbnail placeholder seeding.
struct CameraImageView<Content: View, Placeholder: View, Failure: View>: View {
    let url: URL?
    let placeholderURL: URL?
    let diskKey: String?
    let bucket: ImageSizeBucket
    @ViewBuilder let content: (UIImage) -> Content
    @ViewBuilder let placeholder: () -> Placeholder
    @ViewBuilder let failure: () -> Failure

    @State private var uiImage: UIImage?
    @State private var failed = false

    private struct LoadKey: Equatable {
        let url: URL?
        let bucket: ImageSizeBucket
    }

    init(
        url: URL?,
        placeholderURL: URL? = nil,
        diskKey: String? = nil,
        bucket: ImageSizeBucket,
        @ViewBuilder content: @escaping (UIImage) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.placeholderURL = placeholderURL
        self.diskKey = diskKey
        self.bucket = bucket
        self.content = content
        self.placeholder = placeholder
        self.failure = failure

        if let url, let hit = CameraImageLoader.shared.cachedImage(for: url, bucket: bucket) {
            _uiImage = State(initialValue: hit)
        } else if let placeholderURL,
                  let thumb = CameraImageLoader.shared.cachedImage(for: placeholderURL, bucket: .gridStandard)
                    ?? CameraImageLoader.shared.cachedImage(for: placeholderURL, bucket: .gridCompact) {
            _uiImage = State(initialValue: thumb)
        }
    }

    var body: some View {
        Group {
            if let uiImage {
                content(uiImage)
            } else if failed {
                failure()
            } else {
                placeholder()
            }
        }
        .task(id: LoadKey(url: url, bucket: bucket)) {
            guard let url else {
                uiImage = nil
                failed = true
                return
            }

            if let hit = CameraImageLoader.shared.cachedImage(for: url, bucket: bucket) {
                uiImage = hit
                failed = false
                return
            }

            // Clear stale image from a previous URL unless we have a matching placeholder.
            if let placeholderURL,
               let thumb = CameraImageLoader.shared.cachedImage(for: placeholderURL, bucket: .gridStandard)
                ?? CameraImageLoader.shared.cachedImage(for: placeholderURL, bucket: .gridCompact) {
                uiImage = thumb
            } else {
                uiImage = nil
            }
            failed = false

            let loaded = await CameraImageLoader.shared.image(for: url, bucket: bucket, diskKey: diskKey)
            guard !Task.isCancelled else { return }
            if let loaded {
                uiImage = loaded
                failed = false
            } else if uiImage == nil {
                failed = true
            }
        }
    }
}
