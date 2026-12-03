import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var store: CameraStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClearHistory = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("JPEG Size", selection: $store.preferredQuality) {
                        ForEach(DownloadQuality.allCases) { quality in
                            Text(quality.rawValue).tag(quality)
                        }
                    }
                    Toggle("Auto-save camera-selected photos", isOn: $store.autoSavePushMode)
                    Toggle("Skip already imported photos", isOn: $store.skipAlreadySaved)
                } header: {
                    Text("Transfer")
                } footer: {
                    Text("Camera Wi-Fi is slow. 2M / Large files are much smaller than originals and transfer far faster.")
                }

                Section("History") {
                    LabeledContent("Tracked imports", value: "\(store.importedKeys.count)")
                    Button("Clear Import History", role: .destructive) {
                        confirmClearHistory = true
                    }
                    .disabled(store.importedKeys.isEmpty)
                }

                Section("About") {
                    LabeledContent("Supported", value: "Sony Alpha, Lumix")
                    LabeledContent("Format", value: "JPEG over Wi-Fi")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Clear Import History?",
                isPresented: $confirmClearHistory,
                titleVisibility: .visible
            ) {
                Button("Clear History", role: .destructive) {
                    store.clearImportHistory()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Previously saved photos will appear as New again. Photos already in your library won't be deleted.")
            }
        }
    }
}
