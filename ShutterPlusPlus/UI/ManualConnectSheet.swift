import SwiftUI

struct ManualConnectSheet: View {
    let onConnect: (SavedCamera) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var vendor: CameraVendor = .sony
    @State private var name = ""
    @State private var ssid = ""
    @State private var password = ""
    @State private var host = CameraVendor.sony.defaultHost
    @State private var port = "\(CameraVendor.sony.defaultPort)"

    private var parsedPort: Int? {
        guard let p = Int(port.trimmingCharacters(in: .whitespaces)), (1...65535).contains(p) else {
            return nil
        }
        return p
    }

    private var canConnect: Bool {
        !ssid.trimmingCharacters(in: .whitespaces).isEmpty
            && !host.trimmingCharacters(in: .whitespaces).isEmpty
            && parsedPort != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Camera") {
                    Picker("Brand", selection: $vendor) {
                        ForEach(CameraVendor.allCases, id: \.self) { v in
                            Text(v.displayName).tag(v)
                        }
                    }
                    .onChange(of: vendor) { _, newVendor in
                        host = newVendor.defaultHost
                        port = "\(newVendor.defaultPort)"
                    }

                    TextField("Name (optional)", text: $name)
                }

                Section {
                    TextField(vendor == .sony ? "SSID (e.g. DIRECT-…)" : "SSID (e.g. G7-…)", text: $ssid)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password (optional)", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Camera Wi-Fi")
                } footer: {
                    Text("Leave password blank for open camera networks (like Lumix G7).")
                }

                Section("Endpoint") {
                    TextField("Host IP", text: $host)
                        .keyboardType(.decimalPad)
                    TextField("Port", text: $port)
                        .keyboardType(.numberPad)
                }
            }
            .navigationTitle("Add Camera")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        guard let validPort = parsedPort else { return }
                        let cleanSSID = ssid.trimmingCharacters(in: .whitespaces)
                        let cleanName = name.trimmingCharacters(in: .whitespaces)
                        let camera = SavedCamera(
                            name: cleanName.isEmpty ? cleanSSID : cleanName,
                            ssid: cleanSSID,
                            password: password,
                            vendor: vendor,
                            host: host.trimmingCharacters(in: .whitespaces),
                            port: validPort
                        )
                        onConnect(camera)
                        dismiss()
                    }
                    .disabled(!canConnect)
                }
            }
        }
    }
}
