import SwiftUI

struct ContentView: View {
    @Environment(ChatStore.self) private var store
    @State private var draft = ""
    @State private var showSettings = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                conversation
                if let message = store.errorMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                        .textSelection(.enabled)
                }
                Divider()
                inputBar
            }
            .navigationTitle("Patricia")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    StatusDot(status: store.status)
                        .onTapGesture { Task { await store.refreshHealth() } }
                }
                ToolbarItem(placement: .automatic) {
                    Button("Clear", systemImage: "trash") { store.clearConversation() }
                        .disabled(store.turns.isEmpty || store.isSending)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
                    .environment(store)
            }
            .task {
                if !store.isConfigured { showSettings = true }
                await store.refreshHealth()
            }
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if store.turns.isEmpty {
                        Text("Messages go through your Waiting Room on the Jetson, over Tailscale.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.top, 40)
                            .padding(.horizontal)
                    }
                    ForEach(store.turns) { turn in
                        Bubble(turn: turn).id(turn.id)
                    }
                    if store.isSending {
                        HStack {
                            ProgressView()
                            Text("Patricia is thinking…").foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal)
                        .id("thinking")
                    }
                }
                .padding(.vertical)
            }
            .onChange(of: store.turns.count) {
                withAnimation { proxy.scrollTo(store.turns.last?.id, anchor: .bottom) }
            }
            .onChange(of: store.isSending) {
                if store.isSending { withAnimation { proxy.scrollTo("thinking", anchor: .bottom) } }
            }
        }
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message Patricia", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.roundedBorder)
                .focused($inputFocused)
                .onSubmit(sendDraft)
                .disabled(store.isSending)
            Button(action: sendDraft) {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(store.isSending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("Send")
        }
        .padding()
    }

    private func sendDraft() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        Task { await store.send(text) }
    }
}

private struct Bubble: View {
    let turn: ChatTurn

    var body: some View {
        let mine = turn.role == .user
        VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
            Text(turn.text)
                .textSelection(.enabled)
                .padding(10)
                .background(mine ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.15),
                            in: RoundedRectangle(cornerRadius: 14))
                .foregroundStyle(mine ? Color.white : Color.primary)
            if let model = turn.modelUsed {
                Text(model).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .padding(.horizontal)
    }
}

struct StatusDot: View {
    let status: ServerStatus

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(label).font(.caption)
        }
        .help(detail)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Waiting Room \(label). \(detail)")
    }

    private var color: Color {
        switch status {
        case .online: .green
        case .offline: .red
        case .checking: .yellow
        case .unknown: .gray
        }
    }

    private var label: String {
        switch status {
        case .online: "Online"
        case .offline: "Offline"
        case .checking: "Checking"
        case .unknown: "Unknown"
        }
    }

    private var detail: String {
        switch status {
        case .online(let models):
            let live = models.filter(\.value).map(\.key).sorted()
            return live.isEmpty ? "No models live" : "Live: " + live.joined(separator: ", ")
        case .offline(let reason): return reason
        case .checking: return "Checking the Waiting Room"
        case .unknown: return "Tap to check"
        }
    }
}
