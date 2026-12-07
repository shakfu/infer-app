import Foundation

/// Common message type for cloud providers. Roles match the wire format for
/// both OpenAI (chat.completions) and Anthropic (messages) — anthropic drops
/// `system` from the list and moves it to a top-level field at send time.
public struct CloudChatMessage: Sendable, Equatable {
    public enum Role: String, Sendable { case system, user, assistant }
    public let role: Role
    public let content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

public enum CloudError: Error, LocalizedError, Equatable {
    case notConfigured
    case missingKey
    case invalidEndpoint
    case invalidResponse
    case http(status: Int, body: String)
    case decodingFailed(String)
    case cancelled
    /// The stream ended without any reply text. `maxTokens` is the cap sent.
    case emptyReply(stopReason: String?, maxTokens: Int)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "Cloud backend not configured"
        case .missingKey: return "No API key set for this provider"
        case .invalidEndpoint:
            return "Endpoint URL must use https:// (or http://localhost for local runtimes)"
        case .invalidResponse: return "Unexpected response from cloud provider"
        case .http(let s, let b):
            // Body may contain structured error JSON; truncate so a giant
            // payload doesn't overflow the UI. Body has already been
            // scrubbed of any leading-bytes match against the API key
            // (see `CloudClients.checkHTTP`).
            let trimmed = b.count > 400 ? String(b.prefix(400)) + "…" : b
            return "HTTP \(s): \(trimmed)"
        case .decodingFailed(let d): return "Decode error: \(d)"
        case .cancelled: return "Cancelled"
        case .emptyReply(let reason, let maxTokens):
            if reason == "max_tokens" {
                return "The model used all \(maxTokens) output tokens before replying, likely on reasoning."
            }
            return "The model returned no reply (stop reason: \(reason ?? "none"))."
        }
    }
}

/// Carrier for everything `streamChat` needs beyond messages + model. Lets
/// the protocol grow new sampling / generation knobs without breaking every
/// adapter signature. Each provider client picks the subset that applies and
/// silently ignores the rest (e.g. Anthropic ignores `seed`,
/// `reasoningEffort`; OpenAI ignores `thinkingBudgetTokens`).
///
/// Field semantics that are *non-obvious* are commented inline. Per-provider
/// guards (model-id whitelisting for `reasoningEffort` / `verbosity`,
/// `temperature` clamp when `thinkingBudgetTokens` is set) live in the
/// concrete client `streamChat` implementations — the runner just forwards
/// the user's preferences and doesn't try to second-guess.
public struct CloudGenerationParams: Sendable, Equatable {
    public var temperature: Double
    public var topP: Double
    public var maxTokens: Int

    // Tier 1
    /// OpenAI only. Anthropic has no equivalent and ignores the value.
    public var seed: UInt64?
    /// Maps to `stop` (OpenAI) / `stop_sequences` (Anthropic). Empty array
    /// = omit the field.
    public var stopSequences: [String]
    /// Anthropic-only "extended thinking" budget. `nil` = omit. When set,
    /// the Anthropic client forces `temperature = 1.0` (the API rejects
    /// non-default temperature combined with thinking).
    public var thinkingBudgetTokens: Int?

    // Tier 2
    /// OpenAI o-series + gpt-5 only. The OpenAI client checks the model id
    /// before attaching — passing this with a non-reasoning model is a
    /// no-op, not an error.
    public var reasoningEffort: ReasoningEffort?
    /// OpenAI: forwarded as `prompt_cache_key`. Anthropic uses a different
    /// `cache_control` mechanism, gated by `anthropicPromptCaching` below.
    public var promptCacheKey: String?
    /// Anthropic-only flag. When true, the Anthropic client tags the
    /// system prompt with `cache_control: { type: "ephemeral" }` so the
    /// re-sent system prefix is billed at the cached rate.
    public var anthropicPromptCaching: Bool

    // Tier 3
    /// OpenAI gpt-5 only. Controls response length.
    public var verbosity: Verbosity?
    /// OpenAI only. `nil` = omit.
    public var frequencyPenalty: Double?
    /// OpenAI only. `nil` = omit.
    public var presencePenalty: Double?
    /// Provider-specific values — OpenAI accepts `auto|default|flex|scale|priority`,
    /// Anthropic accepts `auto|standard_only`. Stored as a String because
    /// the two enums don't unify; each client forwards as-is and the
    /// provider rejects anything it doesn't recognise.
    public var serviceTier: String?

    public enum ReasoningEffort: String, Sendable, Equatable, CaseIterable {
        case none, minimal, low, medium, high, xhigh
    }

    public enum Verbosity: String, Sendable, Equatable, CaseIterable {
        case low, medium, high
    }

    public init(
        temperature: Double = 0.8,
        topP: Double = 0.95,
        maxTokens: Int = 512,
        seed: UInt64? = nil,
        stopSequences: [String] = [],
        thinkingBudgetTokens: Int? = nil,
        reasoningEffort: ReasoningEffort? = nil,
        promptCacheKey: String? = nil,
        anthropicPromptCaching: Bool = false,
        verbosity: Verbosity? = nil,
        frequencyPenalty: Double? = nil,
        presencePenalty: Double? = nil,
        serviceTier: String? = nil
    ) {
        self.temperature = temperature
        self.topP = topP
        self.maxTokens = maxTokens
        self.seed = seed
        self.stopSequences = stopSequences
        self.thinkingBudgetTokens = thinkingBudgetTokens
        self.reasoningEffort = reasoningEffort
        self.promptCacheKey = promptCacheKey
        self.anthropicPromptCaching = anthropicPromptCaching
        self.verbosity = verbosity
        self.frequencyPenalty = frequencyPenalty
        self.presencePenalty = presencePenalty
        self.serviceTier = serviceTier
    }
}

/// Minimal interface both providers implement. Concrete types differ in how
/// they format the request body and parse the SSE stream; the runner only
/// cares about the streaming text deltas.
public protocol CloudClient: Sendable {
    func streamChat(
        messages: [CloudChatMessage],
        model: String,
        params: CloudGenerationParams
    ) -> AsyncThrowingStream<String, Error>
}

// MARK: - OpenAI

/// Streams `chat.completions` with `stream: true`. Parses SSE lines of the
/// form `data: {json}` and yields `choices[0].delta.content`.
///
/// Also serves the `.openaiCompatible` provider — same wire format, just a
/// different `baseURL`. That's why `baseURL` is a public init parameter
/// rather than locked down: it's structural for compat support, not
/// just a test seam. For canonical OpenAI the runner passes the default.
///
/// `baseURL` includes the API version segment (`https://api.openai.com/v1`,
/// `https://openrouter.ai/api/v1`, `http://localhost:11434/v1`), matching
/// the OpenAI SDK `base_url` convention that compat providers document.
public struct OpenAIClient: CloudClient {
    public let apiKey: String
    public let baseURL: URL
    public let session: URLSession

    public init(
        apiKey: String,
        baseURL: URL = CloudProvider.openAIBaseURL,
        session: URLSession = CloudClients.sharedSession
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.session = session
    }

    /// Reasoning-effort capable: o-series and gpt-5.x.
    private static func supportsReasoningEffort(_ modelId: String) -> Bool {
        let lc = modelId.lowercased()
        return lc.hasPrefix("o1") || lc.hasPrefix("o3") || lc.hasPrefix("o4")
            || lc.hasPrefix("gpt-5")
    }

    /// Verbosity is documented for the gpt-5 family only. Older models
    /// reject the parameter; reasoning-only o-series doesn't accept it
    /// either.
    private static func supportsVerbosity(_ modelId: String) -> Bool {
        modelId.lowercased().hasPrefix("gpt-5")
    }

    public func streamChat(
        messages: [CloudChatMessage],
        model: String,
        params: CloudGenerationParams
    ) -> AsyncThrowingStream<String, Error> {
        let apiKey = self.apiKey
        let baseURL = self.baseURL
        let session = self.session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let url = baseURL.appendingPathComponent("chat/completions")
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 60
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                    var body: [String: Any] = [
                        "model": model,
                        "stream": true,
                        "temperature": params.temperature,
                        "top_p": params.topP,
                        // o-series and GPT-5 reject `max_tokens` outright;
                        // `max_completion_tokens` is accepted by all current
                        // chat-completions models, so use it unconditionally.
                        "max_completion_tokens": params.maxTokens,
                        "messages": messages.map {
                            ["role": $0.role.rawValue, "content": $0.content]
                        },
                    ]
                    if let seed = params.seed {
                        // OpenAI's `seed` is documented as int64; cast through
                        // a clamp so a UInt64 above Int64.max doesn't overflow
                        // the JSONSerialization path silently.
                        body["seed"] = Int(min(seed, UInt64(Int64.max)))
                    }
                    if !params.stopSequences.isEmpty {
                        // OpenAI accepts up to 4 stop sequences. Trim the
                        // tail so we don't 400 on an over-eager UI.
                        body["stop"] = Array(params.stopSequences.prefix(4))
                    }
                    if let effort = params.reasoningEffort,
                       Self.supportsReasoningEffort(model) {
                        body["reasoning_effort"] = effort.rawValue
                    }
                    if let verbosity = params.verbosity,
                       Self.supportsVerbosity(model) {
                        body["verbosity"] = verbosity.rawValue
                    }
                    if let fp = params.frequencyPenalty {
                        body["frequency_penalty"] = fp
                    }
                    if let pp = params.presencePenalty {
                        body["presence_penalty"] = pp
                    }
                    if let tier = params.serviceTier, !tier.isEmpty {
                        body["service_tier"] = tier
                    }
                    if let cacheKey = params.promptCacheKey, !cacheKey.isEmpty {
                        body["prompt_cache_key"] = cacheKey
                    }

                    let bytes = try await CloudClients.openStream(
                        request: req, body: body, model: model,
                        session: session, apiKey: apiKey
                    )

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8),
                              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let choices = obj["choices"] as? [[String: Any]],
                              let delta = choices.first?["delta"] as? [String: Any],
                              let text = delta["content"] as? String,
                              !text.isEmpty
                        else { continue }
                        continuation.yield(text)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CloudError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
}

// MARK: - Anthropic

/// Streams the `/v1/messages` endpoint. Unlike OpenAI, Anthropic takes the
/// system prompt as a top-level `system` field (not a message with
/// `role: system`) and emits typed SSE events. We only need
/// `content_block_delta` with `delta.type == "text_delta"`.
///
/// `baseURL` is exposed for tests; **do not** route user input here for
/// canonical Anthropic. Bedrock / Vertex use entirely different auth
/// (AWS SigV4, GCP service accounts) and need separate adapter types,
/// not a base-URL swap.
public struct AnthropicClient: CloudClient {
    static var summarizedAdaptiveThinking: [String: Any] { ["type": "adaptive", "display": "summarized"] }

    /// Models that run adaptive thinking when `thinking` is omitted: Opus,
    /// Sonnet and Haiku from major version 5, and every Fable and Mythos
    /// model. Parsed from the id, not listed, so later releases match.
    /// Older models (e.g. Opus 4.8) would start thinking if sent adaptive.
    static func thinksByDefault(_ model: String) -> Bool {
        let parts = model.split(separator: "-")
        guard parts.count >= 3, parts[0] == "claude" else { return false }
        switch parts[1] {
        case "fable", "mythos": return true
        case "opus", "sonnet", "haiku": return (Int(parts[2]) ?? 0) >= 5
        default: return false
        }
    }

    public let apiKey: String
    public let baseURL: URL
    public let session: URLSession
    public let version: String

    public init(
        apiKey: String,
        baseURL: URL = URL(string: "https://api.anthropic.com")!,
        session: URLSession = CloudClients.sharedSession,
        version: String = "2023-06-01"
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.session = session
        self.version = version
    }

    public func streamChat(
        messages: [CloudChatMessage],
        model: String,
        params: CloudGenerationParams
    ) -> AsyncThrowingStream<String, Error> {
        let apiKey = self.apiKey
        let baseURL = self.baseURL
        let session = self.session
        let version = self.version
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let url = baseURL.appendingPathComponent("/v1/messages")
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 60
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                    req.setValue(version, forHTTPHeaderField: "anthropic-version")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                    // Split: system prompt goes to top-level; user/assistant
                    // become the messages array. Anthropic rejects a `system`
                    // role inside messages.
                    let systemText = messages.first(where: { $0.role == .system })?.content
                    let convo: [[String: Any]] = messages
                        .filter { $0.role != .system }
                        .map { ["role": $0.role.rawValue, "content": $0.content] }

                    // Anthropic rejects sending both `temperature` and
                    // `top_p` for Claude 4.x models — `top_p` from params
                    // is intentionally ignored here.
                    //
                    // Any `thinking` field (enabled, or the adaptive one sent
                    // to default-thinking models) requires `temperature = 1.0`,
                    // so clamp. Models that reject `temperature` or
                    // `thinking.type: enabled` outright are handled by
                    // `CloudClients.openStream`.
                    let thinkingEnabled = (params.thinkingBudgetTokens ?? 0) > 0
                    let sendsThinking = thinkingEnabled || Self.thinksByDefault(model)
                    let effectiveTemperature: Double = sendsThinking ? 1.0 : params.temperature

                    var body: [String: Any] = [
                        "model": model,
                        "stream": true,
                        "temperature": effectiveTemperature,
                        "max_tokens": params.maxTokens,
                        "messages": convo,
                    ]
                    if let s = systemText, !s.isEmpty {
                        if params.anthropicPromptCaching {
                            // Tag the system prompt as cacheable. Anthropic
                            // requires the structured-content form (array of
                            // text blocks with cache_control) — a bare
                            // string can't carry the marker.
                            body["system"] = [
                                [
                                    "type": "text",
                                    "text": s,
                                    "cache_control": ["type": "ephemeral"],
                                ]
                            ]
                        } else {
                            body["system"] = s
                        }
                    }
                    if thinkingEnabled, let budget = params.thinkingBudgetTokens {
                        body["thinking"] = [
                            "type": "enabled",
                            "budget_tokens": budget,
                        ]
                    } else if sendsThinking {
                        // These models think anyway but stream empty thinking
                        // text unless asked; this changes only visibility.
                        body["thinking"] = Self.summarizedAdaptiveThinking
                    }
                    if !params.stopSequences.isEmpty {
                        body["stop_sequences"] = params.stopSequences
                    }
                    if let tier = params.serviceTier, !tier.isEmpty {
                        body["service_tier"] = tier
                    }

                    let bytes = try await CloudClients.openStream(
                        request: req, body: body, model: model,
                        session: session, apiKey: apiKey
                    )

                    // Thinking blocks are re-emitted between the think
                    // filter's sentinels so it drives the live indicator and
                    // disclosure. Sentinels, not `<think>` tags, so a reply
                    // that mentions the tag literally is not hidden.
                    // Consumers that keep history strip them.
                    var inThinkingBlock = false
                    var sawText = false
                    var stopReason: String?
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload.isEmpty { continue }
                        guard let data = payload.data(using: .utf8),
                              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let type = obj["type"] as? String
                        else { continue }
                        switch type {
                        case "content_block_start":
                            let btype = (obj["content_block"] as? [String: Any])?["type"] as? String
                            if btype == "thinking" || btype == "redacted_thinking" {
                                inThinkingBlock = true
                                continuation.yield(ThinkBlockStreamFilter.openSentinel)
                            }
                        case "content_block_stop":
                            if inThinkingBlock {
                                inThinkingBlock = false
                                continuation.yield(ThinkBlockStreamFilter.closeSentinel)
                            }
                        case "content_block_delta":
                            guard let delta = obj["delta"] as? [String: Any] else { continue }
                            switch delta["type"] as? String {
                            case "text_delta":
                                if let text = delta["text"] as? String, !text.isEmpty {
                                    sawText = true
                                    continuation.yield(text)
                                }
                            case "thinking_delta":
                                if let text = delta["thinking"] as? String, !text.isEmpty {
                                    continuation.yield(text)
                                }
                            default:
                                continue
                            }
                        case "message_delta":
                            if let reason = (obj["delta"] as? [String: Any])?["stop_reason"] as? String {
                                stopReason = reason
                            }
                        case "message_stop":
                            break  // fall through; stream closes after this event
                        case "error":
                            let msg = (obj["error"] as? [String: Any])?["message"] as? String
                                ?? "Anthropic stream error"
                            throw CloudError.decodingFailed(msg)
                        default:
                            continue
                        }
                    }
                    if inThinkingBlock { continuation.yield(ThinkBlockStreamFilter.closeSentinel) }
                    // A reply with no text (all tokens spent thinking, or a
                    // refusal) would otherwise end as a silent empty message.
                    guard sawText else {
                        throw CloudError.emptyReply(stopReason: stopReason, maxTokens: params.maxTokens)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CloudError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
}

// MARK: - Shared helpers

public enum CloudClients {
    /// POST `body` and return the SSE byte stream once the response is 2xx.
    ///
    /// Newer models reject sampling fields that older ones require
    /// (`claude-opus-4-7`: non-default `temperature`; gpt-5.x with reasoning
    /// on: `temperature`, `top_p`; adaptive-only Claude models:
    /// `thinking.type: enabled`). On a 400 naming one of those fields, the
    /// field is relaxed and the request resent. Relaxations are memoized per
    /// endpoint + model so later turns skip the failing round trip. Chosen
    /// over a model-id allowlist, which goes stale with each release. Other
    /// 400s surface unchanged.
    static func openStream(
        request: URLRequest,
        body: [String: Any],
        model: String,
        session: URLSession,
        apiKey: String
    ) async throws -> URLSession.AsyncBytes {
        var req = request
        var body = body
        let memoKey = "\(request.url?.absoluteString ?? "")|\(model)"
        for relaxation in ParamRelaxation.known(for: memoKey) {
            _ = relaxation.apply(to: &body)
        }
        while true {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (bytes, response) = try await session.bytes(for: req)
            try Task.checkCancellation()
            do {
                try await checkHTTP(response: response, bytes: bytes, apiKey: apiKey)
                return bytes
            } catch CloudError.http(400, let errorBody) {
                // Each relaxation removes or rewrites a field, so the loop
                // ends after at most `ParamRelaxation.allCases.count` retries.
                guard let relaxation = ParamRelaxation.matching(errorBody: errorBody, body: body)
                else { throw CloudError.http(status: 400, body: errorBody) }
                _ = relaxation.apply(to: &body)
                ParamRelaxation.remember(relaxation, for: memoKey)
            }
        }
    }

    /// A request-body change that makes a model accept the request.
    enum ParamRelaxation: CaseIterable, Sendable {
        case dropTemperature
        case dropTopP
        case adaptiveThinking

        private static let lock = NSLock()
        nonisolated(unsafe) private static var memo: [String: Set<ParamRelaxation>] = [:]

        static func known(for key: String) -> Set<ParamRelaxation> {
            lock.lock(); defer { lock.unlock() }
            return memo[key] ?? []
        }

        static func remember(_ r: ParamRelaxation, for key: String) {
            lock.lock(); defer { lock.unlock() }
            memo[key, default: []].insert(r)
        }

        /// Returns true when `body` changed.
        func apply(to body: inout [String: Any]) -> Bool {
            switch self {
            case .dropTemperature:
                return body.removeValue(forKey: "temperature") != nil
            case .dropTopP:
                return body.removeValue(forKey: "top_p") != nil
            case .adaptiveThinking:
                guard let thinking = body["thinking"] as? [String: Any],
                      thinking["type"] as? String == "enabled"
                else { return false }
                body["thinking"] = AnthropicClient.summarizedAdaptiveThinking
                return true
            }
        }

        /// The relaxation a 400 error body asks for, if it names a field
        /// present in `body`. OpenAI reports `error.param` plus an
        /// `unsupported_*` code; Anthropic names the field in `error.message`.
        static func matching(errorBody: String, body: [String: Any]) -> ParamRelaxation? {
            let error = (try? JSONSerialization.jsonObject(with: Data(errorBody.utf8)))
                .flatMap { ($0 as? [String: Any])?["error"] as? [String: Any] }
            let param = error?["param"] as? String
            let code = error?["code"] as? String ?? ""
            let message = error?["message"] as? String ?? ""
            let unsupported = code.hasPrefix("unsupported")
                || message.contains("deprecated")
                || message.contains("not supported")

            func names(_ field: String) -> Bool {
                guard unsupported else { return false }
                return param == field || message.contains("`\(field)`")
                    || message.contains("'\(field)'")
            }

            for r in allCases {
                var probe = body
                guard r.apply(to: &probe) else { continue }
                switch r {
                case .dropTemperature where names("temperature"): return r
                case .dropTopP where names("top_p"): return r
                case .adaptiveThinking where message.contains("thinking.type.enabled"): return r
                default: continue
                }
            }
            return nil
        }
    }

    /// Shared URLSession tuned for streaming SSE: no response caching, and a
    /// generous per-resource timeout since long completions naturally exceed
    /// the default 60s when many tokens are requested.
    public static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config)
    }()

    /// Verify a 2xx response, otherwise drain the body (bounded) and surface
    /// as a `CloudError.http`. Runs before the SSE reader begins yielding —
    /// callers treat a throw here as a terminal stream error.
    ///
    /// Belt-and-suspenders against an upstream that mirrors request data
    /// in errors: the body is scrubbed of any literal `apiKey` substring
    /// before being included in the thrown error. OpenAI and Anthropic
    /// don't echo auth headers today, but the cost of scrubbing is
    /// negligible and removes the dependency on provider goodwill.
    public static func checkHTTP(
        response: URLResponse,
        bytes: URLSession.AsyncBytes,
        apiKey: String
    ) async throws {
        guard let http = response as? HTTPURLResponse else {
            throw CloudError.invalidResponse
        }
        if (200..<300).contains(http.statusCode) { return }

        var data = Data()
        let cap = 4096
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= cap { break }
            }
        } catch {
            // If body read fails we still want the status code surfaced.
        }
        let body = String(data: data, encoding: .utf8) ?? ""
        throw CloudError.http(status: http.statusCode, body: scrubKey(from: body, apiKey: apiKey))
    }

    /// Replace any occurrence of `apiKey` (or its first 8 chars, to catch
    /// providers that echo a truncated form) with `***`. Runs only on the
    /// error path, so the cost is in the noise. Key is required to be ≥ 12
    /// chars before partial scrubbing kicks in — short test keys would
    /// otherwise collide with arbitrary 4-char substrings.
    static func scrubKey(from body: String, apiKey: String) -> String {
        guard !apiKey.isEmpty else { return body }
        var out = body.replacingOccurrences(of: apiKey, with: "***")
        if apiKey.count >= 12 {
            let prefix = String(apiKey.prefix(8))
            out = out.replacingOccurrences(of: prefix, with: "***")
        }
        return out
    }
}
