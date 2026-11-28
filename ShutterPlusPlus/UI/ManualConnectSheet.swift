import SwiftUI

struct ManualConnectSheet: View {
    let onConnect: (SavedCamera) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = "ILCE-6600"
    @State private var ssid = "DIRECT-"
    @State private var password = ""
    @State private var host = "192.168.122.1"
    @State private var port = "64321"

    var body: some View {
        NavigationStack {
            Form {
                Section("Camera Wi-Fi") {
                    TextField("Name (e.g. a6600)", text: $name)
                    TextField("SSID (DIRECT-...)", text: $ssid)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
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
                        let camera = SavedCamera(
                            name: name.isEmpty ? ssid : name,
                            ssid: ssid.trimmingCharacters(in: .whitespaces),
                            password: password.trimmingCharacters(in: .whitespaces),
                            host: host.isEmpty ? "192.168.122.1" : host,
                            port: Int(port) ?? 64321
                        )
                        onConnect(camera)
                        dismiss()
                    }
                    .disabled(ssid.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
                }
            }
        }
    }
}
