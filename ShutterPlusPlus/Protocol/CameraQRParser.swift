import Foundation

struct ParsedCameraQR: Equatable {
    let ssid: String
    let password: String
    let modelHint: String?
    let hostHint: String?
}

enum CameraQRParser {
    /// Parses Sony camera QR payloads as well as standard Wi-Fi QR payloads:
    /// - Compact Sony form: `W01:S:pOE1;P:pass1234;C:ILCE-6600;M:AABBCCDDEEFF;`
    ///   -> SSID `DIRECT-pOE1:ILCE-6600`
    /// - Full SSID Sony form: `W01:S:DIRECT-ab12:ILCE-6600;P:pass1234;C:ILCE-6600;M:...;`
    ///   -> SSID `DIRECT-ab12:ILCE-6600`
    /// - Standard Wi-Fi QR: `WIFI:T:WPA;S:DIRECT-ab12:ILCE-6600;P:pass1234;;`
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

        // Reconstruct the full Wi-Fi Direct SSID for compact Sony W01 QR codes:
        // W01:S:pOE1;P:...;C:ILCE-6600; -> DIRECT-pOE1:ILCE-6600
        let ssid: String
        if isSonyW01, !rawS.hasPrefix("DIRECT-"), let model = modelFromC {
            ssid = "DIRECT-\(rawS):\(model)"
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

        return ParsedCameraQR(
            ssid: ssid,
            password: password,
            modelHint: modelHint,
            hostHint: hostHint
        )
    }

    private static func isIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".")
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
            let value = String(token[token.index(after: colon)...])
            result[key] = value
        }
        return result
    }
}
