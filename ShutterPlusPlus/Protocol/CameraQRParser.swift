import Foundation

struct ParsedCameraQR: Equatable {
    let ssid: String
    let password: String
    let modelHint: String?
    let hostHint: String?
    let vendor: CameraVendor
}

enum CameraQRParser {
    /// Parses Sony W01 QR payloads and standard `WIFI:` QR payloads:
    /// - Compact Sony: `W01:S:pOE1;P:pass;C:ILCE-6600;M:AABBCCDDEEFF;` -> `DIRECT-pOE1:ILCE-6600`
    /// - Full SSID Sony: `W01:S:DIRECT-ab12:ILCE-6600;P:pass;C:ILCE-6600;M:...;`
    /// - Standard Wi-Fi: `WIFI:T:WPA;S:DIRECT-ab12:ILCE-6600;P:pass;;`
    static func parse(_ raw: String) -> ParsedCameraQR? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let body: String
        let isSonyW01: Bool
        if trimmed.hasPrefix("W01:") {
            body = String(trimmed.dropFirst(4))
            isSonyW01 = true
        } else if trimmed.uppercased().hasPrefix("WIFI:") {
            body = String(trimmed.dropFirst(5))
            isSonyW01 = false
        } else {
            return nil
        }

        let fields = parseFields(body)
        guard let rawS = fields["S"], !rawS.isEmpty else { return nil }
        guard let password = fields["P"], !password.isEmpty else { return nil }

        let rawC = fields["C"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostHint: String?
        let modelFromC: String?

        if let rawC, isIPv4(rawC) {
            hostHint = rawC
            modelFromC = nil
        } else {
            hostHint = nil
            modelFromC = (rawC?.isEmpty == false) ? rawC : nil
        }

        let ssid: String
        if isSonyW01, !rawS.hasPrefix("DIRECT-") {
            if let model = modelFromC {
                ssid = "DIRECT-\(rawS):\(model)"
            } else {
                ssid = "DIRECT-\(rawS)"
            }
        } else {
            ssid = rawS
        }

        let modelHint: String?
        if let modelFromC {
            modelHint = modelFromC
        } else if let colonIdx = ssid.firstIndex(of: ":") {
            let suffix = String(ssid[ssid.index(after: colonIdx)...])
            modelHint = suffix.isEmpty ? nil : suffix
        } else if isSonyW01 {
            modelHint = "Sony Camera"
        } else {
            modelHint = nil
        }

        let vendor: CameraVendor
        if isSonyW01 || ssid.hasPrefix("DIRECT-") {
            vendor = .sony
        } else if ssid.uppercased().hasPrefix("LUMIX")
                    || ssid.uppercased().hasPrefix("DC-")
                    || ssid.uppercased().hasPrefix("DMC-") {
            vendor = .lumix
        } else {
            vendor = .sony
        }

        return ParsedCameraQR(
            ssid: ssid,
            password: password,
            modelHint: modelHint,
            hostHint: hostHint,
            vendor: vendor
        )
    }

    private static func isIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let n = Int(part) else { return false }
            return (0...255).contains(n)
        }
    }

    private static func parseFields(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        var current = ""
        var escaped = false
        var tokens: [String] = []

        for ch in body {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == ";" {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }

        for token in tokens {
            guard let colon = token.firstIndex(of: ":") else { continue }
            let key = String(token[..<colon]).uppercased()
            guard !key.isEmpty, result[key] == nil else { continue }
            result[key] = String(token[token.index(after: colon)...])
        }
        return result
    }
}
