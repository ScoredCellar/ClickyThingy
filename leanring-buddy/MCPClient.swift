//
//  MCPClient.swift
//  leanring-buddy
//
//  A small Model Context Protocol client so agents can use the user's apps
//  through MCP connectors — either a local server started from a command
//  (stdio, e.g. `npx -y @modelcontextprotocol/server-filesystem ~/Documents`)
//  or a remote server reached by URL (Streamable HTTP, optional bearer token).
//
//  Only the client side of tools is implemented: initialize, tools/list
//  and tools/call. That covers what agents need.
//

import Foundation

nonisolated enum MCPTransportKind: String, Codable, CaseIterable, Identifiable {
    case localCommand
    case remoteURL

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .localCommand: return "Local command (stdio)"
        case .remoteURL: return "Remote URL (HTTP)"
        }
    }
}

nonisolated struct MCPServerConfiguration: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var transportKind: MCPTransportKind
    /// For local servers: the full command line, run through the user's login shell.
    var commandLine: String
    var environmentVariables: [String: String]
    /// For remote servers: the endpoint URL.
    var serverURL: String
    var isEnabled: Bool

    static func makeEmpty() -> MCPServerConfiguration {
        MCPServerConfiguration(
            id: UUID(),
            name: "New connector",
            transportKind: .localCommand,
            commandLine: "",
            environmentVariables: [:],
            serverURL: "",
            isEnabled: true
        )
    }

    /// Keychain account holding this server's bearer token (remote servers).
    var bearerTokenKeychainAccount: String {
        KeychainAccounts.mcpServerSecret(serverIdentifier: id.uuidString)
    }
}

nonisolated struct MCPToolDescription {
    let name: String
    let description: String
    let inputSchema: [String: Any]
}

nonisolated struct MCPToolCallOutput {
    let text: String
    let imageAttachments: [AIImageAttachment]
    let isError: Bool
}

nonisolated struct MCPClientError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Transports

nonisolated protocol MCPTransport: AnyObject {
    func sendRequest(method: String, params: [String: Any], timeoutSeconds: TimeInterval) async throws -> [String: Any]
    func sendNotification(method: String, params: [String: Any]) async
    func close()
}

/// Runs a local MCP server as a child process and speaks newline-delimited
/// JSON-RPC over its stdin/stdout.
nonisolated final class MCPStdioTransport: MCPTransport {
    private let serverProcess = Process()
    private let standardInputPipe = Pipe()
    private let standardOutputPipe = Pipe()
    private let standardErrorPipe = Pipe()
    private let stateLock = NSLock()
    private var pendingResponseContinuationsByRequestID: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var nextRequestIdentifier = 1
    private var bufferedStandardOutput = Data()
    private var recentStandardErrorLines: [String] = []
    private let serverDisplayName: String

    init(commandLine: String, environmentVariables: [String: String], serverDisplayName: String) throws {
        self.serverDisplayName = serverDisplayName

        // A login shell picks up the user's PATH (Homebrew, nvm, uv…) so
        // commands like `npx` and `uvx` resolve the same way as in Terminal.
        serverProcess.executableURL = URL(fileURLWithPath: "/bin/zsh")
        serverProcess.arguments = ["-l", "-c", commandLine]
        var mergedEnvironment = ProcessInfo.processInfo.environment
        for (variableName, variableValue) in environmentVariables {
            mergedEnvironment[variableName] = variableValue
        }
        serverProcess.environment = mergedEnvironment
        serverProcess.standardInput = standardInputPipe
        serverProcess.standardOutput = standardOutputPipe
        serverProcess.standardError = standardErrorPipe

        standardOutputPipe.fileHandleForReading.readabilityHandler = { [weak self] readableHandle in
            let incomingData = readableHandle.availableData
            self?.handleIncomingStandardOutput(incomingData)
        }
        standardErrorPipe.fileHandleForReading.readabilityHandler = { [weak self] readableHandle in
            let incomingData = readableHandle.availableData
            self?.handleIncomingStandardError(incomingData)
        }
        serverProcess.terminationHandler = { [weak self] _ in
            self?.failAllPendingRequests(reason: "The connector process exited.")
        }

        try serverProcess.run()
    }

    func sendRequest(method: String, params: [String: Any], timeoutSeconds: TimeInterval) async throws -> [String: Any] {
        guard serverProcess.isRunning else {
            throw MCPClientError(message: "\(serverDisplayName) isn't running. \(lastStandardErrorSummary)")
        }

        let requestIdentifier = allocateRequestIdentifier()

        let requestMessage: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestIdentifier,
            "method": method,
            "params": params
        ]
        var requestData = try JSONSerialization.data(withJSONObject: requestMessage)
        requestData.append(0x0A)

        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            self?.resolvePendingRequest(
                requestIdentifier: requestIdentifier,
                with: .failure(MCPClientError(message: "\(self?.serverDisplayName ?? "Connector") didn't answer \(method) within \(Int(timeoutSeconds))s."))
            )
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWorkItem)
        defer { timeoutWorkItem.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            registerPendingResponse(continuation, requestIdentifier: requestIdentifier)
            standardInputPipe.fileHandleForWriting.write(requestData)
        }
    }

    func sendNotification(method: String, params: [String: Any]) async {
        let notificationMessage: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        guard var notificationData = try? JSONSerialization.data(withJSONObject: notificationMessage) else { return }
        notificationData.append(0x0A)
        standardInputPipe.fileHandleForWriting.write(notificationData)
    }

    func close() {
        standardOutputPipe.fileHandleForReading.readabilityHandler = nil
        standardErrorPipe.fileHandleForReading.readabilityHandler = nil
        if serverProcess.isRunning {
            serverProcess.terminate()
        }
        failAllPendingRequests(reason: "The connector was closed.")
    }

    private func allocateRequestIdentifier() -> Int {
        stateLock.withLock {
            let requestIdentifier = nextRequestIdentifier
            nextRequestIdentifier += 1
            return requestIdentifier
        }
    }

    private func registerPendingResponse(_ continuation: CheckedContinuation<[String: Any], Error>, requestIdentifier: Int) {
        stateLock.withLock {
            pendingResponseContinuationsByRequestID[requestIdentifier] = continuation
        }
    }

    private var lastStandardErrorSummary: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return recentStandardErrorLines.suffix(4).joined(separator: " ")
    }

    private func handleIncomingStandardOutput(_ incomingData: Data) {
        guard !incomingData.isEmpty else { return }

        stateLock.lock()
        bufferedStandardOutput.append(incomingData)
        var completeLines: [Data] = []
        while let newlineIndex = bufferedStandardOutput.firstIndex(of: 0x0A) {
            let lineData = bufferedStandardOutput[bufferedStandardOutput.startIndex..<newlineIndex]
            completeLines.append(Data(lineData))
            bufferedStandardOutput.removeSubrange(bufferedStandardOutput.startIndex...newlineIndex)
        }
        stateLock.unlock()

        for lineData in completeLines {
            guard let incomingMessage = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            handleIncomingMessage(incomingMessage)
        }
    }

    private func handleIncomingMessage(_ incomingMessage: [String: Any]) {
        // A request from the server to us (e.g. ping): answer politely.
        if let serverMethod = incomingMessage["method"] as? String, let serverRequestIdentifier = incomingMessage["id"] {
            var replyMessage: [String: Any] = ["jsonrpc": "2.0", "id": serverRequestIdentifier]
            if serverMethod == "ping" {
                replyMessage["result"] = [String: Any]()
            } else {
                replyMessage["error"] = ["code": -32601, "message": "Clicky doesn't support \(serverMethod)."]
            }
            if var replyData = try? JSONSerialization.data(withJSONObject: replyMessage) {
                replyData.append(0x0A)
                standardInputPipe.fileHandleForWriting.write(replyData)
            }
            return
        }

        guard let responseIdentifier = (incomingMessage["id"] as? Int) ?? (incomingMessage["id"] as? NSNumber)?.intValue else {
            return
        }

        if let errorObject = incomingMessage["error"] as? [String: Any] {
            let errorMessage = errorObject["message"] as? String ?? "Unknown connector error"
            resolvePendingRequest(requestIdentifier: responseIdentifier, with: .failure(MCPClientError(message: errorMessage)))
        } else {
            let resultObject = incomingMessage["result"] as? [String: Any] ?? [:]
            resolvePendingRequest(requestIdentifier: responseIdentifier, with: .success(resultObject))
        }
    }

    private func handleIncomingStandardError(_ incomingData: Data) {
        guard !incomingData.isEmpty, let errorText = String(data: incomingData, encoding: .utf8) else { return }
        stateLock.lock()
        recentStandardErrorLines.append(contentsOf: errorText.components(separatedBy: .newlines).filter { !$0.isEmpty })
        if recentStandardErrorLines.count > 40 {
            recentStandardErrorLines.removeFirst(recentStandardErrorLines.count - 40)
        }
        stateLock.unlock()
    }

    private func resolvePendingRequest(requestIdentifier: Int, with result: Result<[String: Any], Error>) {
        stateLock.lock()
        let pendingContinuation = pendingResponseContinuationsByRequestID.removeValue(forKey: requestIdentifier)
        stateLock.unlock()
        pendingContinuation?.resume(with: result)
    }

    private func failAllPendingRequests(reason: String) {
        stateLock.lock()
        let pendingContinuations = Array(pendingResponseContinuationsByRequestID.values)
        pendingResponseContinuationsByRequestID.removeAll()
        let standardErrorSummary = recentStandardErrorLines.suffix(4).joined(separator: " ")
        stateLock.unlock()
        for pendingContinuation in pendingContinuations {
            pendingContinuation.resume(throwing: MCPClientError(message: "\(reason) \(standardErrorSummary)"))
        }
    }
}

/// Talks to a remote MCP server over Streamable HTTP: each JSON-RPC message
/// is a POST, and the reply comes back as JSON or as a short SSE stream.
nonisolated final class MCPStreamableHTTPTransport: MCPTransport {
    private let serverURL: URL
    private let bearerToken: String?
    private let stateLock = NSLock()
    private var sessionIdentifier: String?
    private var nextRequestIdentifier = 1
    private let urlSession: URLSession

    init(serverURL: URL, bearerToken: String?) {
        self.serverURL = serverURL
        self.bearerToken = bearerToken
        let sessionConfiguration = URLSessionConfiguration.default
        sessionConfiguration.timeoutIntervalForRequest = 120
        self.urlSession = URLSession(configuration: sessionConfiguration)
    }

    private func allocateRequestIdentifier() -> Int {
        stateLock.withLock {
            let requestIdentifier = nextRequestIdentifier
            nextRequestIdentifier += 1
            return requestIdentifier
        }
    }

    private func storeSessionIdentifier(_ newSessionIdentifier: String) {
        stateLock.withLock {
            sessionIdentifier = newSessionIdentifier
        }
    }

    private func makeURLRequest(bodyObject: [String: Any]) throws -> URLRequest {
        var urlRequest = URLRequest(url: serverURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue(MCPClientSession.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        if let bearerToken, !bearerToken.isEmpty {
            urlRequest.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let currentSessionIdentifier = stateLock.withLock { sessionIdentifier }
        if let currentSessionIdentifier {
            urlRequest.setValue(currentSessionIdentifier, forHTTPHeaderField: "Mcp-Session-Id")
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: bodyObject)
        return urlRequest
    }

    func sendRequest(method: String, params: [String: Any], timeoutSeconds: TimeInterval) async throws -> [String: Any] {
        let requestIdentifier = allocateRequestIdentifier()

        var urlRequest = try makeURLRequest(bodyObject: [
            "jsonrpc": "2.0",
            "id": requestIdentifier,
            "method": method,
            "params": params
        ])
        urlRequest.timeoutInterval = timeoutSeconds

        let (responseData, urlResponse) = try await urlSession.data(for: urlRequest)
        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw MCPClientError(message: "The connector returned an invalid response.")
        }

        if let returnedSessionIdentifier = httpResponse.value(forHTTPHeaderField: "Mcp-Session-Id") {
            storeSessionIdentifier(returnedSessionIdentifier)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let responseText = String(data: responseData, encoding: .utf8) ?? ""
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                throw MCPClientError(message: "The connector rejected the token (HTTP \(httpResponse.statusCode)). Servers that need an OAuth sign-in aren't supported yet; use one that accepts an API token. \(responseText.prefix(200))")
            }
            throw MCPClientError(message: "Connector error (HTTP \(httpResponse.statusCode)): \(responseText.prefix(300))")
        }

        let contentType = (httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let responseMessages: [[String: Any]]
        if contentType.contains("text/event-stream") {
            responseMessages = Self.parseServerSentEventMessages(from: responseData)
        } else if let singleMessage = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] {
            responseMessages = [singleMessage]
        } else if let messageBatch = try? JSONSerialization.jsonObject(with: responseData) as? [[String: Any]] {
            responseMessages = messageBatch
        } else {
            responseMessages = []
        }

        for responseMessage in responseMessages {
            let responseIdentifier = (responseMessage["id"] as? Int) ?? (responseMessage["id"] as? NSNumber)?.intValue
            guard responseIdentifier == requestIdentifier else { continue }
            if let errorObject = responseMessage["error"] as? [String: Any] {
                throw MCPClientError(message: errorObject["message"] as? String ?? "Unknown connector error")
            }
            return responseMessage["result"] as? [String: Any] ?? [:]
        }

        throw MCPClientError(message: "The connector didn't send a reply to \(method).")
    }

    func sendNotification(method: String, params: [String: Any]) async {
        guard let urlRequest = try? makeURLRequest(bodyObject: ["jsonrpc": "2.0", "method": method, "params": params]) else { return }
        _ = try? await urlSession.data(for: urlRequest)
    }

    func close() {
        urlSession.invalidateAndCancel()
    }

    static func parseServerSentEventMessages(from responseData: Data) -> [[String: Any]] {
        let responseText = String(decoding: responseData, as: UTF8.self)
        var parsedMessages: [[String: Any]] = []
        var currentEventDataLines: [String] = []

        func flushCurrentEvent() {
            guard !currentEventDataLines.isEmpty else { return }
            let eventPayload = currentEventDataLines.joined(separator: "\n")
            currentEventDataLines.removeAll()
            if let eventData = eventPayload.data(using: .utf8),
               let eventMessage = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any] {
                parsedMessages.append(eventMessage)
            }
        }

        for responseLine in responseText.components(separatedBy: .newlines) {
            if responseLine.isEmpty {
                flushCurrentEvent()
            } else if responseLine.hasPrefix("data:") {
                currentEventDataLines.append(String(responseLine.dropFirst("data:".count)).trimmingCharacters(in: .whitespaces))
            }
        }
        flushCurrentEvent()
        return parsedMessages
    }
}

// MARK: - Session

/// One connected MCP server: handles the initialize handshake, caches the
/// tool list, and converts tool results into text plus images.
nonisolated final class MCPClientSession {
    static let protocolVersion = "2025-06-18"

    let serverConfiguration: MCPServerConfiguration
    private let transport: MCPTransport
    private var hasCompletedInitialization = false
    private var cachedToolDescriptions: [MCPToolDescription]?

    init(serverConfiguration: MCPServerConfiguration, bearerToken: String?) throws {
        self.serverConfiguration = serverConfiguration
        switch serverConfiguration.transportKind {
        case .localCommand:
            let trimmedCommandLine = serverConfiguration.commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCommandLine.isEmpty else {
                throw MCPClientError(message: "\(serverConfiguration.name) has no command set.")
            }
            transport = try MCPStdioTransport(
                commandLine: trimmedCommandLine,
                environmentVariables: serverConfiguration.environmentVariables,
                serverDisplayName: serverConfiguration.name
            )
        case .remoteURL:
            guard let serverURL = URL(string: serverConfiguration.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  serverURL.scheme?.hasPrefix("http") == true else {
                throw MCPClientError(message: "\(serverConfiguration.name) has an invalid URL.")
            }
            transport = MCPStreamableHTTPTransport(serverURL: serverURL, bearerToken: bearerToken)
        }
    }

    func initializeIfNeeded() async throws {
        guard !hasCompletedInitialization else { return }
        _ = try await transport.sendRequest(
            method: "initialize",
            params: [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [String: Any](),
                "clientInfo": ["name": "Clicky", "version": "2.0"]
            ],
            // Local servers launched with npx may need to download first.
            timeoutSeconds: 90
        )
        await transport.sendNotification(method: "notifications/initialized", params: [:])
        hasCompletedInitialization = true
    }

    func listTools() async throws -> [MCPToolDescription] {
        if let cachedToolDescriptions {
            return cachedToolDescriptions
        }
        try await initializeIfNeeded()

        var collectedToolDescriptions: [MCPToolDescription] = []
        var paginationCursor: String?
        repeat {
            var listParameters: [String: Any] = [:]
            if let paginationCursor {
                listParameters["cursor"] = paginationCursor
            }
            let listResult = try await transport.sendRequest(method: "tools/list", params: listParameters, timeoutSeconds: 30)
            let rawTools = listResult["tools"] as? [[String: Any]] ?? []
            for rawTool in rawTools {
                guard let toolName = rawTool["name"] as? String else { continue }
                collectedToolDescriptions.append(MCPToolDescription(
                    name: toolName,
                    description: rawTool["description"] as? String ?? "",
                    inputSchema: rawTool["inputSchema"] as? [String: Any] ?? ["type": "object", "properties": [String: Any]()]
                ))
            }
            paginationCursor = listResult["nextCursor"] as? String
        } while paginationCursor != nil && collectedToolDescriptions.count < 500

        cachedToolDescriptions = collectedToolDescriptions
        return collectedToolDescriptions
    }

    func callTool(named toolName: String, arguments: [String: Any]) async throws -> MCPToolCallOutput {
        try await initializeIfNeeded()
        let callResult = try await transport.sendRequest(
            method: "tools/call",
            params: ["name": toolName, "arguments": arguments],
            timeoutSeconds: 180
        )

        var textParts: [String] = []
        var imageAttachments: [AIImageAttachment] = []
        for contentItem in callResult["content"] as? [[String: Any]] ?? [] {
            switch contentItem["type"] as? String {
            case "text":
                textParts.append(contentItem["text"] as? String ?? "")
            case "image":
                if let base64ImageData = contentItem["data"] as? String,
                   let imageData = Data(base64Encoded: base64ImageData) {
                    imageAttachments.append(AIImageAttachment(
                        imageData: imageData,
                        mediaType: contentItem["mimeType"] as? String ?? "image/png",
                        label: nil
                    ))
                }
            case "resource":
                if let resource = contentItem["resource"] as? [String: Any] {
                    let resourceURI = resource["uri"] as? String ?? "resource"
                    let resourceText = resource["text"] as? String ?? "(binary resource)"
                    textParts.append("[\(resourceURI)]\n\(resourceText)")
                }
            case "resource_link":
                textParts.append("Link: \(contentItem["uri"] as? String ?? "") \(contentItem["name"] as? String ?? "")")
            default:
                break
            }
        }

        if textParts.isEmpty,
           let structuredContent = callResult["structuredContent"],
           JSONSerialization.isValidJSONObject(structuredContent),
           let structuredData = try? JSONSerialization.data(withJSONObject: structuredContent, options: [.prettyPrinted]),
           let structuredText = String(data: structuredData, encoding: .utf8) {
            textParts.append(structuredText)
        }

        return MCPToolCallOutput(
            text: textParts.joined(separator: "\n"),
            imageAttachments: imageAttachments,
            isError: callResult["isError"] as? Bool ?? false
        )
    }

    func close() {
        transport.close()
    }
}
