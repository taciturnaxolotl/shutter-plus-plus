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

final class WiFiManager {
    /// Joins the camera's WPA2 access point via `NEHotspotConfigurationManager`.
    /// Uses `joinOnce = false` to avoid iOS 15+ premature disconnects, then removes the config on disconnect.
    func join(ssid: String, password: String) async throws {
        let config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        config.joinOnce = false

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NEHotspotConfigurationManager.shared.apply(config) { error in
                if let nsError = error as NSError? {
                    let code = NEHotspotConfigurationError(rawValue: nsError.code)
                    switch code {
                    case .alreadyAssociated:
                        continuation.resume()
                    case .userDenied:
                        continuation.resume(throwing: WiFiJoinError.userDenied)
                    default:
                        continuation.resume(throwing: WiFiJoinError.failed(nsError.localizedDescription))
                    }
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func leave(ssid: String) {
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }

    func currentSSID() async -> String? {
        await withCheckedContinuation { continuation in
            NEHotspotNetwork.fetchCurrent { network in
                continuation.resume(returning: network?.ssid)
            }
        }
    }
}
