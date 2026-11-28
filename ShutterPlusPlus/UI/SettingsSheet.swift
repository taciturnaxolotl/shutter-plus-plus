import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var store: CameraStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Transfer") {
                    Picker("JPEG Size", selection: $store.preferredQuality) {
                        ForEach(DownloadQuality.allCases) { quality in
                            Text(quality.rawValue).tag(quality)
                        }
                    }
                    Toggle("Auto-save camera-selected photos", isOn: $store.autoSavePushMode)
                    Toggle("Skip already imported photos", isOn: $store.skipAlreadySaved)
                }

                Section("History") {
                    LabeledContent("Tracked imports", value: "\(store.importedKeys.count)")
                    Button("Clear Import History", role: .destructive) {
                        store.clearImportHistory()
                    }
                    .disabled(store.importedKeys.isEmpty)
                }

                Section("About") {
                    LabeledContent("Protocol", value: "Sony UPnP / SOAP")
                    LabeledContent("Format", value: "JPEG (Wi-Fi)")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
