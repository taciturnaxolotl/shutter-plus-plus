import Foundation
import NetworkExtension

enum WiFiJoinError: LocalizedError {
    case userDenied
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .userDenied:
            return "Wi-Fi join was cancelled."
        case .failed(let message):
            return "Could not join camera Wi-Fi: \(message)"
        }
    }
}

/// Owns `NEHotspotConfigurationManager` joins so cancelled attempts never leave stale configs behind
/// or remove a newer attempt's configuration for the same SSID.
actor WiFiManager {
    private var ownerBySSID: [String: UUID] = [:]

    func join(ssid: String, password: String, attemptID: UUID) async throws {
        ownerBySSID[ssid] = attemptID

        let config: NEHotspotConfiguration
        if password.isEmpty {
            config = NEHotspotConfiguration(ssid: ssid)
        } else {
            config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        }
        config.joinOnce = false

        let applyResult: Result<Void, Error> = await withCheckedContinuation { continuation in
            NEHotspotConfigurationManager.shared.apply(config) { error in
                if let nsError = error as NSError? {
                    let code = NEHotspotConfigurationError(rawValue: nsError.code)
                    switch code {
                    case .alreadyAssociated:
                        continuation.resume(returning: .success(()))
                    case .userDenied:
                        continuation.resume(returning: .failure(WiFiJoinError.userDenied))
                    default:
                        continuation.resume(returning: .failure(WiFiJoinError.failed(nsError.localizedDescription)))
                    }
                } else {
                    continuation.resume(returning: .success(()))
                }
            }
        }

        // If this attempt was cancelled or superseded while iOS showed the prompt,
        // clean up the newly applied config unless a newer attempt now owns the same SSID.
        if Task.isCancelled || ownerBySSID[ssid] != attemptID {
            if case .success = applyResult, ownerBySSID[ssid] == nil {
                NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            }
            throw CancellationError()
        }

        try applyResult.get()
    }

    func leave(ssid: String, attemptID: UUID? = nil) {
        if let attemptID, let current = ownerBySSID[ssid], current != attemptID {
            return
        }
        ownerBySSID.removeValue(forKey: ssid)
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }
}
