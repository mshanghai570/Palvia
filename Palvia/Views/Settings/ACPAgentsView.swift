import SwiftUI
import SwiftData

struct ACPAgentsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ACPAgentConfiguration.createdAt) private var agents: [ACPAgentConfiguration]
    @State private var showAdd = false

    var body: some View {
        List {
            Section {
                ForEach(agents) { agent in
                    NavigationLink { ACPAgentEditView(agent: agent) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(agent.name).font(.headline)
                            Text(agent.endpoint).font(.caption).foregroundStyle(.secondary)
                            if agent.hasValidWorkingDirectory {
                                Text(agent.workingDirectory).font(.caption2).foregroundStyle(.secondary)
                            } else {
                                Text("No working directory set").font(.caption2).foregroundStyle(.orange)
                            }
                            Text(agent.status.rawValue.capitalized).font(.caption2).foregroundStyle(agent.status == .connected ? .green : .secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    let service = ACPService(modelContext: modelContext)
                    offsets.map { agents[$0] }.forEach(service.delete)
                }
            } footer: { Text("ACP agents receive only the MCP servers explicitly selected for them. Selected server credentials are sent only in that agent's ACP session setup.") }
        }
        .navigationTitle("ACP Agents")
        .toolbar { Button { showAdd = true } label: { Label("Add ACP agent", systemImage: "plus") } }
        .sheet(isPresented: $showAdd) { NavigationStack { ACPAgentEditView(agent: nil) } }
    }
}

private struct ACPAgentEditView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    let agent: ACPAgentConfiguration?
    @State private var name = ""
    @State private var endpoint = ""
    @State private var workingDirectory = ""
    @State private var credential = ""
    @State private var enabled = true
    @State private var forwardedMCPServerIDs: Set<UUID> = []
    @State private var error: String?
    @State private var isDiscovering = false

    @Query(sort: \MCPServer.createdAt) private var mcpServers: [MCPServer]

    private var eligibleMCPServers: [MCPServer] {
        mcpServers.filter { server in
            server.isEnabled &&
            server.transport == .streamableHTTP &&
            URL(string: server.endpoint)?.scheme?.lowercased() == "https"
        }
    }

    private var trimmedWorkingDirectory: String {
        workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Nil when the field is blank (allowed — the agent simply cannot be
    /// delegated to yet) or when it holds a usable absolute path.
    private var workingDirectoryProblem: String? {
        let value = trimmedWorkingDirectory
        if value.isEmpty { return nil }
        do {
            _ = try ACPWorkspace.validatedRoot(value)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        Form {
            Section("External agent") {
                TextField("Name", text: $name)
                TextField("Secure WebSocket endpoint", text: $endpoint).textInputAutocapitalization(.never).keyboardType(.URL)
                Toggle("Enabled", isOn: $enabled)
            }
            Section {
                TextField("Working directory", text: $workingDirectory).textInputAutocapitalization(.never)
            } header: {
                Text("Working directory")
            } footer: {
                if let workingDirectoryProblem {
                    Text(workingDirectoryProblem).foregroundStyle(.red)
                } else if trimmedWorkingDirectory.isEmpty {
                    Text("Required before delegating. ACP resolves this path on the agent's own machine, so it must be absolute — for example /Users/you/project.")
                } else {
                    Text("Resolved on the agent's machine, not on this device.")
                }
            }
            Section {
                if eligibleMCPServers.isEmpty {
                    Text("No enabled HTTPS MCP servers are available.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(eligibleMCPServers) { server in
                        Toggle(server.name, isOn: Binding(
                            get: { forwardedMCPServerIDs.contains(server.id) },
                            set: { isSelected in
                                if isSelected {
                                    forwardedMCPServerIDs.insert(server.id)
                                } else {
                                    forwardedMCPServerIDs.remove(server.id)
                                }
                            }
                        ))
                    }
                }
            } header: {
                Text("MCP access")
            } footer: {
                Text("Selected servers are connected directly by this external agent. Each selected server may expose all of its tools.")
            }
            Section("Authentication") { SecureField("Bearer token (stored in Keychain)", text: $credential) }
            if let agent, agent.status == .connected { Section("Capabilities") { Text(agent.capabilities.supportsCancellation ? "Supports cancellation" : "No cancellation support") } }
            if let error { Section { Text(error).foregroundStyle(.red) } }
        }
        .navigationTitle(agent == nil ? "Add ACP Agent" : "ACP Agent")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(name.isEmpty || endpoint.isEmpty || workingDirectoryProblem != nil) }
            if agent != nil { ToolbarItem(placement: .bottomBar) { Button(isDiscovering ? "Connecting…" : "Discover") { discover() }.disabled(isDiscovering) } }
        }
        .onAppear {
            guard let agent else { return }
            name = agent.name
            endpoint = agent.endpoint
            workingDirectory = agent.workingDirectory
            enabled = agent.isEnabled
            forwardedMCPServerIDs = agent.forwardedMCPServerIDs
        }
    }

    private func save() {
        let target = agent ?? ACPAgentConfiguration(name: name, endpoint: endpoint)
        if agent == nil { modelContext.insert(target) }
        target.name = name; target.endpoint = endpoint; target.isEnabled = enabled; target.updatedAt = Date()
        target.workingDirectory = trimmedWorkingDirectory
        target.forwardedMCPServerIDs = forwardedMCPServerIDs
        do { try ACPService(modelContext: modelContext).saveCredential(credential.isEmpty ? nil : credential, for: target); try modelContext.save(); dismiss() }
        catch { self.error = error.localizedDescription }
    }

    private func discover() {
        guard let agent else { return }
        isDiscovering = true; error = nil
        Task { @MainActor in
            defer { isDiscovering = false }
            do { _ = try await ACPService(modelContext: modelContext).discover(agent) }
            catch { self.error = error.localizedDescription }
        }
    }
}
