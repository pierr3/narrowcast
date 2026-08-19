import SwiftUI

struct ServersView: View {
    @EnvironmentObject var store: ServerStore

    /// Raised when the user asks to scan a code. The scanner and the confirm
    /// sheet are presented by RootView rather than here, because a scan and a
    /// tapped `narrowcast://` link end at the same sheet and because that
    /// sheet has to appear over whatever is on screen — including ListenView,
    /// which sits above this one.
    var onScanRequested: () -> Void = {}

    @State private var showAdd = false
    @State private var sharing: Server?

    var body: some View {
        List {
            if store.servers.isEmpty {
                Text("No servers yet. Add one to start listening.")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.servers) { server in
                NavigationLink(value: server) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(server.name).font(.headline)
                        Text(server.hostPort).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .contextMenu {
                    Button {
                        sharing = server
                    } label: {
                        Label("Share…", systemImage: "qrcode")
                    }
                }
            }
            .onDelete { idx in
                idx.map { store.servers[$0] }.forEach { store.remove($0) }
            }
        }
        .navigationTitle("Servers")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { showAdd = true } label: { Label("Add Manually", systemImage: "keyboard") }
                    Button(action: onScanRequested) { Label("Scan Code", systemImage: "qrcode.viewfinder") }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showAdd) {
            NavigationStack { AddServerView() }
        }
        .sheet(item: $sharing) { server in
            ShareServerView(server: server, password: store.password(for: server.id))
        }
        .navigationDestination(for: Server.self) { server in
            ListenView(server: server)
        }
    }
}

struct AddServerView: View {
    @EnvironmentObject var store: ServerStore
    @Environment(\.dismiss) var dismiss

    @State private var name = ""
    @State private var host = ""
    @State private var port: String = "443"
    @State private var requiresPassword = true
    @State private var allowSelfSigned = false
    @State private var password = ""

    var body: some View {
        Form {
            Section("Identity") {
                TextField("Friendly name", text: $name)
                    .textInputAutocapitalization(.words)
            }
            Section("Endpoint") {
                TextField("host or relay.example.com", text: $host)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("port", text: $port)
                    .keyboardType(.numberPad)
                Toggle("Self-signed cert (direct Pi)", isOn: $allowSelfSigned)
            }
            Section("Auth") {
                Toggle("Password required", isOn: $requiresPassword)
                if requiresPassword {
                    SecureField("password", text: $password)
                }
            }
        }
        .navigationTitle("Add Server")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Save") { save() }
                    .disabled(host.isEmpty || name.isEmpty)
            }
        }
    }

    private func save() {
        let p = UInt16(port) ?? 443
        let s = Server(name: name, host: host, port: p,
                       requiresPassword: requiresPassword,
                       allowSelfSigned: allowSelfSigned)
        store.add(s, password: requiresPassword ? password : nil)
        dismiss()
    }
}

// What a scanned or tapped link would add, shown before it is added. A code
// is handed over by someone else, so it never plants a server silently —
// the host it points at is the whole of what the app will connect to.
struct ConfirmServerLinkView: View {
    let payload: ServerLink.Payload

    @EnvironmentObject var store: ServerStore
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    LabeledContent("Name", value: payload.name)
                    LabeledContent("Address", value: "\(payload.host):\(payload.port)")
                    if payload.allowSelfSigned {
                        LabeledContent("Certificate", value: "self-signed")
                    }
                }
                Section("Auth") {
                    if payload.password != nil {
                        Label("Password included in the code", systemImage: "key.fill")
                            .foregroundStyle(.secondary)
                    } else if payload.requiresPassword {
                        SecureField("password", text: $password)
                    } else {
                        Text("No password required").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Add Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Add") { add() }
                }
            }
        }
    }

    private func add() {
        // makeServer() mints an identity, so it is called once and the
        // password filed against that same one.
        let server = payload.makeServer()
        store.add(server, password: payload.password ?? (password.isEmpty ? nil : password))
        dismiss()
    }
}
