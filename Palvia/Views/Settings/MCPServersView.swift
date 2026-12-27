import SwiftUI
import SwiftData

/// Settings surface for non-secret MCP server metadata. Credentials are only
/// accepted through SecureField and immediately written to Keychain.
struct MCPServersView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \MCPServer.createdAt) private var servers: [MCPServer]
    @State private var showAdd = false

    var body: some View {
        List {
            Section {
                ForEach(servers) { server in
                    NavigationLink { MCPServerEditView(server: server) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(server.name).font(.headline)
                            Text(server.endpoint).font(.caption).foregroundStyle(.secondary)
                            Text(server.status.rawValue.capitalized).font(.caption2).foregroundStyle(statusColor(server))
                        }
                    }
                }
                .onDelete(perform: delete)
            } footer: {
                Text("MCP credentials are stored in Keychain and are never shown to agents.")
            }
        }
        .navigationTitle("MCP Servers")
        .toolbar {
            Button { showAdd = true } label: { Label("Add MCP server", systemImage: "plus") }
        }
        .sheet(isPresented: $showAdd) { NavigationStack { MCPServerEditView(server: nil) } }
    }

    private func delete(at offsets: IndexSet) {
        let service = MCPService(modelContext: modelContext)
        offsets.map { servers[$0] }.forEach(service.delete)
    }

    private func statusColor(_ server: MCPServer) -> Color {
        switch server.status { case .connected: return .green; case .error, .unsupported: return .red; default: return .secondary }
    }
}

private struct MCPServerEditView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    let server: MCPServer?
    @State private var name = ""
    @State private var endpoint = ""
    @State private var enabled = true
    @State private var credential = ""
    @State private var error: String?
    @State private var isDiscovering = false

    var body: some View {
        Form {
            Section("Server") {
                TextField("Name", text: $name)
                TextField("HTTPS endpoint", text: $endpoint).textInputAutocapitalization(.never).keyboardType(.URL)
                Toggle("Enabled", isOn: $enabled)
            }
            Section {
                SecureField("Bearer token (stored in Keychain)", text: $credential)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Authentication")
            } footer: {
                Text("Leave blank to keep the saved token. Discover Tools saves your current entries before connecting.")
            }
            if let server {
                Section {
                    Button {
                        discover()
                    } label: {
                        if isDiscovering {
                            HStack {
                                ProgressView()
                                Text("Discovering tools…")
                            }
                        } else {
                            Label("Discover Tools", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(isDiscovering)
                    .accessibilityIdentifier(AccessibilityID.MCPServer.discoverToolsButton)

                    LabeledContent("Status", value: server.status.rawValue.capitalized)
                    if let responseFormat = server.lastResponseFormat {
                        LabeledContent("Last response", value: responseFormat)
                            .font(.caption)
                    }
                } header: {
                    Text("Server connection")
                } footer: {
                    if let lastError = server.lastError, !lastError.isEmpty {
                        Text(lastError)
                            .foregroundStyle(.red)
                    } else {
                        Text("Discover Tools saves your current entries before connecting.")
                    }
                }
            }
            if let server, !server.discoveredTools.isEmpty {
                Section("Discovered tools") { ForEach(server.discoveredTools, id: \.name) { Text($0.name) } }
            }
            if let error { Section { Text(error).foregroundStyle(.red) } }
        }
        .navigationTitle(server == nil ? "Add MCP Server" : "MCP Server")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(name.isEmpty || endpoint.isEmpty) }
        }
        .onAppear {
            guard let server else { return }
            name = server.name; endpoint = server.endpoint; enabled = server.isEnabled
        }
    }

    private func save() {
        let target = server ?? MCPServer(name: name, endpoint: endpoint)
        do {
            try persistEntries(for: target)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func persistEntries(for target: MCPServer) throws {
        guard let validatedEndpoint = MCPServerEndpoint.url(from: endpoint) else {
            throw MCPClientError.invalidEndpoint
        }
        let replacement = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        if !replacement.isEmpty {
            try MCPService(modelContext: modelContext).updateCredential(replacement, for: target)
        }
        if server == nil { modelContext.insert(target) }
        target.name = name
        target.endpoint = validatedEndpoint.absoluteString
        target.isEnabled = enabled
        target.updatedAt = Date()
        try modelContext.save()
        credential = ""
    }

    private func discover() {
        guard let server else { return }
        isDiscovering = true; error = nil
        Task { @MainActor in
            defer { isDiscovering = false }
            do {
                try persistEntries(for: server)
                try await MCPService(modelContext: modelContext).discover(server)
            }
            catch { self.error = error.localizedDescription }
        }
    }
}
