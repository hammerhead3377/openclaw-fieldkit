import SwiftUI

struct SettingsView: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var address = ""
    @State private var password = ""
    @State private var nodeID = ""
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://nvidiaaiui-desktop.….ts.net:8444", text: $address)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                } header: {
                    Text("Server address")
                } footer: {
                    Text("The Jetson's Tailscale HTTPS address. deploy-jetson.sh prints it at the end.")
                }

                Section {
                    SecureField(store.hasPassword ? "Saved — leave empty to keep" : "Shared password",
                                text: $password)
                    if store.hasPassword {
                        Button("Forget saved password", role: .destructive) { store.forgetPassword() }
                    }
                } header: {
                    Text("Shared password")
                } footer: {
                    Text("Stored in this device's Keychain. To read it on the Jetson:\nsudo grep '^SPRING_TOKEN=' /opt/waiting-room/.env")
                        .textSelection(.enabled)
                }

                Section("This device's name in Waiting Room logs") {
                    TextField(ChatStore.defaultNodeID, text: $nodeID)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }

                Section {
                    Button("Save and test connection") { Task { await saveAndTest() } }
                    StatusDot(status: store.status)
                    if let message {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if save() == nil { dismiss() }
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                address = store.serverAddress
                nodeID = store.nodeID
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    @discardableResult
    private func save() -> String? {
        let problem = store.saveSettings(address: address, password: password, nodeID: nodeID)
        if problem == nil { password = "" }
        message = problem
        return problem
    }

    private func saveAndTest() async {
        guard save() == nil else { return }
        message = "Testing…"
        message = await store.testConnection()
    }
}
