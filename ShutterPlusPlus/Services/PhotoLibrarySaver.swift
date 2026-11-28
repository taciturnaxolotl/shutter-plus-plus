import Foundation
import Photos

enum PhotoSaveError: LocalizedError {
    case permissionDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Photo Library access is denied. Enable it in Settings to save photos."
        case .saveFailed(let msg):
            return "Could not save photo: \(msg)"
        }
    }
}

final class PhotoLibrarySaver {
    private let albumName = "shutter++"

    func requestAccess() async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch status {
        case .authorized, .limited:
            return
        case .notDetermined:
            let next = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard next == .authorized || next == .limited else {
                throw PhotoSaveError.permissionDenied
            }
        default:
            throw PhotoSaveError.permissionDenied
        }
    }

    /// Saves raw JPEG bytes directly to Photos so EXIF metadata (camera, lens, shutter, ISO, date) is preserved verbatim.
    func saveJPEG(_ data: Data, filename: String) async throws {
        try await requestAccess()

        let options = PHAssetResourceCreationOptions()
        options.originalFilename = filename.hasSuffix(".JPG") || filename.hasSuffix(".jpg")
            ? filename
            : "\(filename).JPG"

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: options)
            }
        } catch {
            throw PhotoSaveError.saveFailed(error.localizedDescription)
        }
    }
}
