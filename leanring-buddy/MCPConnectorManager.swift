//
//  MCPConnectorManager.swift
//  leanring-buddy
//
//  Keeps the user's list of MCP connectors (their "app connections"),
//  starts them on demand, and exposes their tools to agents under unique,
//  provider-safe names.
//

import Combine
import Foundation

/// Where Clicky keeps its own files (memory, agents, routines, connectors).
enum ClickyStoragePaths {
    static var applicationSupportFolderURL: URL {
        let baseFolderURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let clickyFolderURL = baseFolderURL.appendingPathComponent("Clicky", isDirectory: true)
        try? FileManager.default.createDirectory(at: clickyFolderURL, withIntermediateDirectories: true)
        return clickyFolderURL
    }

    static func fileURL(named fileName: String) -> URL {
        applicationSupportFolderURL.appendingPathComponent(fileName)
    }

    static func makeJSONEncoder() -> JSONEncoder {
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        jsonEncoder.dateEncodingStrategy = .iso8601
        return jsonEncoder
    }

    static func makeJSONDecoder() -> JSONDecoder {
        let jsonDecoder = JSONDecoder()
        jsonDecoder.dateDecodingStrategy = .iso8601
        return jsonDecoder
    }
}

struct MCPToolBinding {
    /// The name the model sees, e.g. "mcp_notion__search".
    let exposedToolName: String
    let serverIdentifier: UUID
    let serverName: String
    let originalToolName: String
    let toolDescription: String
    let inputSchema: [String: Any]

    var aiToolDefinition: AIToolDefinition {
        AIToolDefinition(
            name: exposedToolName,
            description: "[\(serverName) connector] \(toolDescription)",
            inputSchema: inputSchema
        )
    }
}

@MainActor
final class MCPConnectorManager: ObservableObject {
    @Published private(set) var serverConfigurations: [MCPServerConfiguration] = []
    @Published private(set) var statusTextByServerID: [UUID: String] = [:]

    private var liveSessionsByServerID: [UUID: MCPClientSession] = [:]
    private let storageFileURL = ClickyStoragePaths.fileURL(named: "connectors.json")

    init() {
        loadServerConfigurations()
    }

    // MARK: - Configuration

    func addServer(_ serverConfiguration: MCPServerConfiguration) {
        serverConfigurations.append(serverConfiguration)
        saveServerConfigurations()
    }

    func updateServer(_ updatedServerConfiguration: MCPServerConfiguration) {
        guard let serverIndex = serverConfigurations.firstIndex(where: { $0.id == updatedServerConfiguration.id }) else { return }
        serverConfigurations[serverIndex] = updatedServerConfiguration
        // Settings changed, so the running connection is stale.
        disconnectServer(serverIdentifier: updatedServerConfiguration.id)
        saveServerConfigurations()
    }

    func removeServer(serverIdentifier: UUID) {
        disconnectServer(serverIdentifier: serverIdentifier)
        if let removedServer = serverConfigurations.first(where: { $0.id == serverIdentifier }) {
            KeychainStore.deleteSecret(forAccount: removedServer.bearerTokenKeychainAccount)
        }
        serverConfigurations.removeAll { $0.id == serverIdentifier }
        statusTextByServerID[serverIdentifier] = nil
        saveServerConfigurations()
    }

    private func loadServerConfigurations() {
        guard let storedData = try? Data(contentsOf: storageFileURL),
              let decodedConfigurations = try? ClickyStoragePaths.makeJSONDecoder().decode([MCPServerConfiguration].self, from: storedData) else {
            return
        }
        serverConfigurations = decodedConfigurations
    }

    private func saveServerConfigurations() {
        guard let encodedData = try? ClickyStoragePaths.makeJSONEncoder().encode(serverConfigurations) else { return }
        try? encodedData.write(to: storageFileURL, options: .atomic)
    }

    // MARK: - Connections

    private func liveSession(for serverConfiguration: MCPServerConfiguration) throws -> MCPClientSession {
        if let existingSession = liveSessionsByServerID[serverConfiguration.id] {
            return existingSession
        }
        let bearerToken = KeychainStore.readSecret(forAccount: serverConfiguration.bearerTokenKeychainAccount)
        let newSession = try MCPClientSession(serverConfiguration: serverConfiguration, bearerToken: bearerToken)
        liveSessionsByServerID[serverConfiguration.id] = newSession
        return newSession
    }

    func disconnectServer(serverIdentifier: UUID) {
        liveSessionsByServerID[serverIdentifier]?.close()
        liveSessionsByServerID[serverIdentifier] = nil
    }

    func disconnectAll() {
        for liveSession in liveSessionsByServerID.values {
            liveSession.close()
        }
        liveSessionsByServerID.removeAll()
    }

    /// Connects for real and lists tools, so the user knows the token and command work.
    func testConnection(serverIdentifier: UUID) async {
        guard let serverConfiguration = serverConfigurations.first(where: { $0.id == serverIdentifier }) else { return }
        disconnectServer(serverIdentifier: serverIdentifier)
        statusTextByServerID[serverIdentifier] = "Connecting…"
        do {
            let session = try liveSession(for: serverConfiguration)
            let toolDescriptions = try await session.listTools()
            let toolNamesPreview = toolDescriptions.prefix(6).map(\.name).joined(separator: ", ")
            statusTextByServerID[serverIdentifier] = "Connected · \(toolDescriptions.count) tools (\(toolNamesPreview)\(toolDescriptions.count > 6 ? "…" : ""))"
        } catch {
            disconnectServer(serverIdentifier: serverIdentifier)
            statusTextByServerID[serverIdentifier] = "Failed: \(error.localizedDescription)"
        }
    }

    /// Tools from every enabled connector, ready to hand to an agent. Connectors
    /// that fail to start are skipped (and their status shows why).
    func loadToolBindingsForEnabledServers() async -> [MCPToolBinding] {
        var toolBindings: [MCPToolBinding] = []
        var usedExposedToolNames = Set<String>()

        for serverConfiguration in serverConfigurations where serverConfiguration.isEnabled {
            do {
                let session = try liveSession(for: serverConfiguration)
                let toolDescriptions = try await session.listTools()
                for toolDescription in toolDescriptions {
                    var exposedToolName = Self.makeExposedToolName(serverName: serverConfiguration.name, toolName: toolDescription.name)
                    var uniquenessSuffix = 2
                    while usedExposedToolNames.contains(exposedToolName) {
                        exposedToolName = String(exposedToolName.prefix(60)) + "_\(uniquenessSuffix)"
                        uniquenessSuffix += 1
                    }
                    usedExposedToolNames.insert(exposedToolName)
                    toolBindings.append(MCPToolBinding(
                        exposedToolName: exposedToolName,
                        serverIdentifier: serverConfiguration.id,
                        serverName: serverConfiguration.name,
                        originalToolName: toolDescription.name,
                        toolDescription: toolDescription.description,
                        inputSchema: toolDescription.inputSchema
                    ))
                }
                statusTextByServerID[serverConfiguration.id] = "Connected · \(toolDescriptions.count) tools"
            } catch {
                disconnectServer(serverIdentifier: serverConfiguration.id)
                statusTextByServerID[serverConfiguration.id] = "Failed: \(error.localizedDescription)"
                print("⚠️ MCP: \(serverConfiguration.name) failed to load tools: \(error.localizedDescription)")
            }
        }
        return toolBindings
    }

    func callTool(_ toolBinding: MCPToolBinding, arguments: [String: Any]) async throws -> MCPToolCallOutput {
        guard let serverConfiguration = serverConfigurations.first(where: { $0.id == toolBinding.serverIdentifier }) else {
            throw MCPClientError(message: "That connector was removed.")
        }
        let session = try liveSession(for: serverConfiguration)
        return try await session.callTool(named: toolBinding.originalToolName, arguments: arguments)
    }

    /// Tool names must match ^[a-zA-Z0-9_-]{1,64}$ for every major provider.
    static func makeExposedToolName(serverName: String, toolName: String) -> String {
        func sanitize(_ rawName: String) -> String {
            let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
            let sanitizedScalars = rawName.lowercased().unicodeScalars.map { allowedCharacters.contains($0) && $0.isASCII ? Character($0) : "_" }
            return String(sanitizedScalars)
        }
        let sanitizedServerName = String(sanitize(serverName).prefix(16))
        let combinedName = "mcp_\(sanitizedServerName)__\(sanitize(toolName))"
        return String(combinedName.prefix(64))
    }
}
