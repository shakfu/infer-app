import Foundation
import InferAgents
import InferCore

/// Mutable per-user-turn state shared with the composition driver's
/// `@Sendable` runOne closure. A class (rather than `inout` / captured
/// var) so mutation is legal under strict Swift concurrency. Always
/// mutated on `MainActor` via the closure body, which hops back to
/// MainActor before reading/writing — `@unchecked Sendable` documents
/// the expected isolation.
final class SegmentDispatchState: @unchecked Sendable {
    /// Index of the most recently dispatched segment's assistant
    /// message. After dispatch returns, `send()` reads this to address
    /// the LAST segment's row for TTS / KV-compaction.
    var lastAssistantIndex: Int
    /// Number of segments dispatched so far. The runOne closure uses
    /// `segmentCount == 0` to distinguish "first segment, reuse the
    /// existing assistant skeleton" from "follow-on segment, switch
    /// agent and append a new one."
    var segmentCount: Int

    init(lastAssistantIndex: Int, segmentCount: Int) {
        self.lastAssistantIndex = lastAssistantIndex
        self.segmentCount = segmentCount
    }
}

extension ChatViewModel {
    /// User turn → assistant reply.
    ///
    /// **Why this does NOT call `ChatTurnDriver.runOneTurn`.** The driver
    /// is `setHistory` + `respondToUser` + collect; `send()` is
    /// `respondToUser` + collect, *without* `setHistory`. All three
    /// runners accumulate conversation state across successive
    /// `respondToUser` calls — Llama keeps its KV cache, MLX rebuilds
    /// `ChatSession` from internal `history`, Cloud appends to its
    /// in-memory `messages`. Calling `setHistory` every turn would
    /// re-prefill the KV cache from scratch on each user message
    /// (multi-hundred-millisecond regression that grows with
    /// conversation length on local models). The chat-VM only invokes
    /// `setHistory` for preparatory operations — `loadTranscript`
    /// (`restoreBackendHistory`), end-of-reasoning-turn KV compaction
    /// (`compactKVForVisibleHistory`) — where the rebuild cost is
    /// acceptable in exchange for visible-vs-runner-state coherence.
    /// `ChatTurnDriver` exists as the testable kernel for the
    /// rebuild-then-send shape; `send()` is the incremental-state
    /// shape and stays inline.
    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, modelLoaded, !isGenerating else { return }

        let attachedImage = self.pendingImageURL
        messages.append(ChatMessage(role: .user, text: text, imageURL: attachedImage))
        let nameSnapshot = activeAgentId == DefaultAgent.id ? nil : activeAgentName()
        let labelSnapshot: String? = nameSnapshot.map { name in
            availableAgents.first { $0.id == activeAgentId }?.displayLabel
                ?? AgentListing.makeDisplayLabel(from: name, fallbackId: activeAgentId)
        }
        messages.append(ChatMessage(
            role: .assistant,
            text: "",
            agentId: activeAgentId,
            agentName: nameSnapshot,
            agentLabel: labelSnapshot
        ))
        let assistantIndex = messages.count - 1
        input = ""
        pendingImageURL = nil
        isGenerating = true
        generationTokenCount = 0
        netTokenCount = 0
        generationStart = Date()
        generationEnd = nil

        let backend = self.backend
        // Active agent's decoding params drive the runner-side caps for
        // this turn. `activeDecodingParams` is kept in sync by
        // `switchAgent` (non-Default) and `applySettings` (Default).
        let maxTokens = self.activeDecodingParams.maxTokens
        // Reasoning models (Qwen-3, DeepSeek-R1, etc.) emit
        // `<think>…</think>` content that counts against the runner's
        // decode cap but is stripped from the rendered reply. Treat
        // the user's `maxTokens` as a cap on *net* output (the reply
        // the user actually sees): give the runner
        // `maxTokens + thinkingBudget` of headroom, and stop the
        // stream ourselves once net output hits the user's setting.
        // For non-reasoning models no thinking fires and the two
        // caps are effectively simultaneous.
        let runnerMaxTokens = maxTokens + self.settings.thinkingBudget
        // Cloud replies end at the provider's `max_tokens` and report why.
        // The net cap counts stream chunks, which for cloud hold several
        // tokens each, and it cut replies off silently.
        let netCap = backend == .cloud ? Int.max : maxTokens

        // Record the turn in the vault (best-effort; never blocks generation).
        // Under a non-Default agent the raw system prompt is owned by the
        // agent definition, not by `InferSettings`; persist the agent-id
        // tag so vault rows remain interpretable after schema expands.
        let systemPrompt = activeAgentId == DefaultAgent.id
            ? self.settings.systemPrompt
            : "(agent: \(activeAgentName()))"
        let modelIdForVault = self.vaultModelId()
        let backendName = backend.rawValue
        let workspaceId = self.activeWorkspaceId
        Task { [weak self] in
            guard let self else { return }
            do {
                let cid: Int64
                if let existing = self.currentConversationId {
                    cid = existing
                } else {
                    cid = try await self.vault.startConversation(
                        backend: backendName,
                        modelId: modelIdForVault,
                        systemPrompt: systemPrompt,
                        workspaceId: workspaceId
                    )
                    await MainActor.run { self.currentConversationId = cid }
                }
                try await self.vault.appendMessage(
                    conversationId: cid, role: "user", content: text
                )
                await MainActor.run { self.refreshVaultRecents() }
            } catch {
                // Vault errors are non-fatal. Routed through LogCenter
                // (visible in the Console tab) and mirrored to stderr;
                // we never surface them in the chat UI.
                self.logs.logFromBackground(
                    .error,
                    source: "vault",
                    message: "write failed (user turn)",
                    payload: String(describing: error)
                )
            }
        }

        generationTask = Task {
            // Retrieval-augmented generation: if the active workspace
            // has an indexed corpus, embed the user query, fetch
            // top-K chunks, and build a context-prefixed prompt.
            // Failures downgrade cleanly to a plain reply (no error
            // surfaced to the user); the vault still stores the
            // *original* user text, not the augmented prompt, so
            // history stays clean.
            let augmentation = await self.runRAGIfAvailable(userText: text)
            if augmentation.didAugment,
               assistantIndex < self.messages.count {
                self.messages[assistantIndex].retrievedChunks = augmentation.chunks
            }
            let basePromptText = augmentation.didAugment
                ? augmentation.augmentedText
                : text
            // Wiki context: pinned pages (and their transitive
            // [[wikilinks]]) for the active workspace, prepended to
            // the user-facing message. Composes alongside RAG —
            // wiki = curated authored context, RAG = retrieved bulk —
            // so both can fire on the same turn. Build failures
            // (missing dir, decode error) downgrade silently to no
            // wiki injection; logging happens in the helper.
            let wikiContext = await self.buildWikiContextIfAvailable()
            // Per-turn supplement: any `[[Page]]` mentions in the
            // user's message expand to include those pages' content
            // for this turn only. Mentions are scoped to the
            // *original* user text (`text`), not RAG's augmented
            // form, so the user's literal `[[Page]]` syntax drives
            // the lookup even when RAG also fired.
            let mentionsContext = await self.buildWikiMentionsContext(in: text)
            var prefix = ""
            if !wikiContext.text.isEmpty { prefix += wikiContext.text + "\n" }
            if !mentionsContext.text.isEmpty { prefix += mentionsContext.text + "\n" }
            let promptText = prefix + basePromptText
            if !mentionsContext.pageIds.isEmpty {
                self.logs.log(
                    .debug,
                    source: "wiki",
                    message: "mentions: \(mentionsContext.pageIds.count) page\(mentionsContext.pageIds.count == 1 ? "" : "s") (~\(mentionsContext.approximateTokens) tok)"
                )
            }
            if !mentionsContext.unresolvedTargets.isEmpty {
                self.logs.log(
                    .debug,
                    source: "wiki",
                    message: "unresolved mentions: \(mentionsContext.unresolvedTargets.joined(separator: ", "))"
                )
            }

            // Build the composition plan for the active agent. `.single`
            // for every persona / non-composition agent (most cases);
            // `.chain` / `.fallback` for agents that declared composition
            // fields in their JSON. Plan resolution falls back to
            // `.single(activeAgentId)` if the registry can't find the
            // agent (Default), which exercises the same dispatch path.
            //
            // Auto is special: the picker entry maps to a synthetic
            // `.delegate` plan whose router is AutoAgent itself and
            // whose candidates are every compatible non-Default,
            // non-Auto listing. The router needs to *see* those
            // candidates, so the user text gets a `# Available agents`
            // prefix before we hand it to the dispatch driver. See
            // `AutoAgent.swift`.
            let plan: CompositionPlan
            let dispatchUserText: String
            if self.activeAgentId == AutoAgent.id {
                let backendPref = self.currentBackendPreference
                let candidates = await self.agentController
                    .autoCandidateListings(backend: backendPref)
                let candidateIds = candidates.map(\.id)
                if candidateIds.isEmpty {
                    // No compatible candidates — fall back to letting
                    // the router answer directly via `.single`. The
                    // protocol prompt already covers this case
                    // ("if no candidate is a clear fit, answer
                    // yourself"); the user gets a sensible answer
                    // rather than a no-op dispatch failure.
                    plan = .single(AutoAgent.id)
                    dispatchUserText = promptText
                } else {
                    plan = .delegate(
                        router: AutoAgent.id,
                        candidates: candidateIds,
                        maxHops: AutoAgent.maxHops
                    )
                    dispatchUserText = AutoAgent.renderRouterInput(
                        userText: promptText,
                        candidates: candidates
                    )
                }
            } else if let active = await self.agentController.registry.agent(id: self.activeAgentId) {
                plan = CompositionPlan.make(for: active)
                dispatchUserText = promptText
            } else {
                plan = .single(self.activeAgentId)
                dispatchUserText = promptText
            }

            // Phase B: the runOne closure handles per-segment lifecycle
            // — agent switching mid-turn, fresh assistant message
            // creation, per-segment vault writes. State threaded through
            // a class wrapper because the closure is `@Sendable` and
            // SwiftConcurrency rejects captured-var mutation.
            let dispatchState = SegmentDispatchState(
                lastAssistantIndex: assistantIndex,
                segmentCount: 0
            )
            let driver = CompositionController()
            let result = await driver.dispatch(
                plan: plan,
                userText: dispatchUserText,
                budget: self.settings.maxAgentSteps,
                runOne: { @Sendable [weak self] segmentAgentId, segmentText in
                    guard let self else {
                        return .failed(message: "vm gone", trace: StepTrace())
                    }
                    return await self.runOneSegment(
                        agentId: segmentAgentId,
                        userText: segmentText,
                        firstSegmentAssistantIndex: assistantIndex,
                        state: dispatchState,
                        runnerMaxTokens: runnerMaxTokens,
                        netCap: netCap,
                        backend: backend,
                        attachedImage: attachedImage
                    )
                }
            )

            // Post-dispatch lifecycle. Per `agent_implementation_plan.md`
            // M5a-runtime decision 4: TTS / KV-compaction fire once per
            // *user* turn — not per segment — against the LAST segment's
            // assistant message. Per-segment vault writes happen inside
            // `runOneSegment`. The dispatch outcome carries the final
            // text; we look up the last assistant index from the state.
            let finalIndex = dispatchState.lastAssistantIndex
            switch result.outcome {
            case .completed, .handoff:
                if self.generationEnd == nil { self.generationEnd = Date() }
                if finalIndex < self.messages.count,
                   self.messages[finalIndex].thinkingText?.isEmpty == false {
                    // KV cache holds raw decoded tokens (incl. <think>
                    // blocks); visible reply doesn't. Without compaction
                    // the hidden reasoning carries forward and burns
                    // the context window 2-4x faster than the visible
                    // text suggests. One prefill cost at turn end.
                    self.compactKVForVisibleHistory()
                }
                if self.ttsEnabled, finalIndex < self.messages.count {
                    self.speakAssistantReply(self.messages[finalIndex].text)
                }
            case .abandoned:
                // Cancellation / intentional no-answer. Trace already
                // carries the terminator; nothing to speak, no popup.
                break
            case .failed(let message, _):
                // Real error (not cancellation — those come back as
                // .abandoned). Surface in the UI.
                self.errorMessage = "Generation error: \(message)"
            }
            self.refreshTokenUsage()
            if self.generationEnd == nil { self.generationEnd = Date() }
            self.isGenerating = false
        }
    }

    /// Phase B: per-segment dispatch. Called by the composition driver
    /// once per chain / fallback hop. Handles three concerns the
    /// `runOneAgentTurn` primitive doesn't touch:
    /// 1. **Agent switching** for follow-on segments — invokes
    ///    `AgentController.activateForSegment` (which resets the
    ///    runner's KV cache and pushes the new system prompt + sampling)
    ///    and applies the runner-state effects via `apply(_:)`.
    /// 2. **Fresh assistant message** for follow-on segments — the
    ///    first segment uses the message `send()` already created;
    ///    each subsequent segment gets its own `ChatMessage` so the
    ///    transcript shows each agent's reply distinctly.
    /// 3. **Per-segment vault write** — completed segments persist
    ///    individually so reload preserves attribution.
    /// `attachedImage` is only ever passed to the first segment because
    /// follow-on segments take their predecessor's *text* as input.
    @MainActor
    func runOneSegment(
        agentId: AgentID,
        userText: String,
        firstSegmentAssistantIndex: Int,
        state: SegmentDispatchState,
        runnerMaxTokens: Int,
        netCap: Int,
        backend: Backend,
        attachedImage: URL?
    ) async -> AgentOutcome {
        let isFirstSegment = state.segmentCount == 0
        let segmentIndex: Int
        if isFirstSegment {
            segmentIndex = firstSegmentAssistantIndex
            // Composition wrappers (chain / branch / refine) carry the
            // wrapper's AgentID into the assistant skeleton `send()`
            // pre-created, but segment 0 actually runs a different
            // agent — the chain's first member, the branch's then/else
            // dispatch, the refine's producer. Re-attribute the row so
            // its `agentId` / `agentName` / `agentLabel` reflect the
            // agent whose voice is filling the body. Orchestrator's
            // segment 0 is the router (same id as the wrapper); the
            // condition below is false there, so no re-attribution
            // and no churn.
            if segmentIndex < self.messages.count,
               self.messages[segmentIndex].agentId != agentId {
                let listing = self.availableAgents.first { $0.id == agentId }
                let nameSnapshot = agentId == DefaultAgent.id ? nil : (listing?.name ?? agentId.rawValue)
                let labelSnapshot: String? = nameSnapshot.map { name in
                    listing?.displayLabel
                        ?? AgentListing.makeDisplayLabel(from: name, fallbackId: agentId)
                }
                self.messages[segmentIndex].agentId = agentId
                self.messages[segmentIndex].agentName = nameSnapshot
                self.messages[segmentIndex].agentLabel = labelSnapshot
            }
        } else {
            // Switch runner state to the new segment's agent. Returns
            // runner-state effects only (no divider, no vault
            // invalidate); apply pushes the new system prompt + sampling
            // into both runners. KV cache is wiped inside the runner
            // by `setSystemPrompt`'s call to `resetConversation`.
            let effects = await self.agentController.activateForSegment(
                agentId: agentId,
                currentBackend: self.currentBackendPreference,
                settings: self.settings,
                enabledTools: self.effectiveEnabledTools
            )
            self.apply(effects)

            // Append a fresh assistant skeleton with the new segment's
            // agent attribution. The role label and per-message metadata
            // are snapshotted now so renaming/deleting the agent later
            // doesn't corrupt scrollback.
            let nameSnapshot = agentId == DefaultAgent.id ? nil : self.agentController.activeAgentName()
            let labelSnapshot: String? = nameSnapshot.map { name in
                self.availableAgents.first { $0.id == agentId }?.displayLabel
                    ?? AgentListing.makeDisplayLabel(from: name, fallbackId: agentId)
            }
            self.messages.append(ChatMessage(
                role: .assistant,
                text: "",
                agentId: agentId,
                agentName: nameSnapshot,
                agentLabel: labelSnapshot
            ))
            segmentIndex = self.messages.count - 1
        }
        state.lastAssistantIndex = segmentIndex
        state.segmentCount += 1

        // customLoop short-circuit. A non-LLM agent
        // (`DeterministicPipelineAgent`, an external-service adapter,
        // any conformance overriding `customLoop`) supplies its full
        // `StepTrace` directly — the chat-VM's LLM decode + tool loop
        // path is bypassed. Falls through to the standard path when
        // the agent returns nil (the common case).
        if let customOutcome = await self.runCustomLoopIfAvailable(
            agentId: agentId,
            userText: userText,
            assistantIndex: segmentIndex
        ) {
            return customOutcome
        }

        let outcome = await self.runOneAgentTurn(
            userText: userText,
            assistantIndex: segmentIndex,
            runnerMaxTokens: runnerMaxTokens,
            netCap: netCap,
            backend: backend,
            // Image only attaches to the first segment — chain segments
            // beyond the first take their predecessor's text as input,
            // not the user's original attachment.
            attachedImage: isFirstSegment ? attachedImage : nil
        )

        // Per-segment vault write: each completed segment persists as
        // its own assistant row. Skip on .abandoned / .failed so
        // partial-output rows don't accumulate in history.
        if case .completed = outcome,
           segmentIndex < self.messages.count,
           let cid = self.currentConversationId {
            let segmentText = self.messages[segmentIndex].text
            let stats = self.generationStats
            Task { [vault = self.vault, logs = self.logs] in
                do {
                    try await vault.appendMessage(
                        conversationId: cid,
                        role: "assistant",
                        content: segmentText,
                        tokens: stats?.tokens,
                        tokPerSec: stats?.tps
                    )
                } catch {
                    logs.logFromBackground(
                        .error,
                        source: "vault",
                        message: "write failed (assistant segment)",
                        payload: String(describing: error)
                    )
                }
            }
        }

        return outcome
    }

    /// Single-agent turn: stream the first decode against the active
    /// runner, run the tool loop if the active agent exposes tools,
    /// and translate the message's final state into an `AgentOutcome`.
    /// All decode errors and cancellations are caught here and converted
    /// to outcomes — the function does not throw — so
    /// `CompositionController` can drive multi-segment dispatches
    /// without per-segment try/catch.
    ///
    /// Phase A wires this for `.single` plans only; Phase B will
    /// handle agent-switching + per-segment assistant-message creation
    /// for chain/fallback dispatches.
    @MainActor
    func runOneAgentTurn(
        userText: String,
        assistantIndex: Int,
        runnerMaxTokens: Int,
        netCap: Int,
        backend: Backend,
        attachedImage: URL?
    ) async -> AgentOutcome {
        let toolSpecs = self.agentController.activeToolSpecs
        // Tool loop is wired only for the local llama backend in this PR.
        // Cloud and MLX agents that declared tools will simply not engage
        // them — the model emits the call as visible text and the user
        // sees it. Cloud tool support is a follow-up (would need either
        // provider-native function calling or a llama-style template
        // injection scheme).
        let engageToolLoop = backend == .llama && !toolSpecs.isEmpty

        // Per-turn telemetry (item 8). Captured locally here so the
        // segment-level numbers are independent of the VM's running
        // totals (which span the whole user turn, including segments
        // before this one). Stamped onto the message's trace right
        // before the function returns so all return paths see it —
        // success, cancellation, error.
        let segmentStart = Date()
        let baselineNetTokens = self.netTokenCount

        do {
            // One call through `ChatRunner`, replacing the per-backend
            // switch that used to live here. Behaviour is unchanged:
            // MLX overrides the image-taking variant, while llama and
            // cloud inherit the protocol default that drops images —
            // which is what their branches did anyway (llama's send
            // button is disabled with an attachment; cloud dropped them
            // silently). `runnerMaxTokens` semantics are identical
            // across backends; the cloud runner forwards it as
            // `max_tokens` on the wire.
            //
            // Going through the protocol is also what makes the decode
            // loop testable: `chatRunner(for:)` honours an injected
            // runner, so `MockChatRunner` can drive this path. The
            // captured `backend` snapshot is passed explicitly rather
            // than reading `activeChatRunner`, so flipping the backend
            // picker mid-turn cannot redirect a stream in flight.
            let imgs: [URL] = attachedImage.map { [$0] } ?? []
            let stream = await self.chatRunner(for: backend).respondToUser(
                userText,
                imageURLs: imgs,
                maxTokens: runnerMaxTokens
            )
            // Strip <think>…</think> reasoning blocks from the visible
            // body and capture them into the message's `thinkingText` for
            // the collapsible disclosure, count tokens, and apply the
            // net-token cap. The loop body is the shared `StreamTurnConsumer`
            // kernel (also used by the headless `ChatEngine`); the closures
            // below project its deltas onto this message. `firstDecodeText`
            // accumulates the *raw* stream (incl. <think> text) because the
            // tool loop parses tool calls out of the unfiltered output.
            var firstDecodeText = ""
            _ = try await StreamTurnConsumer.consume(
                stream,
                netCap: netCap,
                onDisplayDelta: { delta in
                    if assistantIndex < self.messages.count {
                        self.messages[assistantIndex].text += delta
                    }
                },
                onThinking: { thinking, inThink in
                    guard assistantIndex < self.messages.count else { return }
                    self.messages[assistantIndex].isThinking = inThink
                    if !thinking.isEmpty {
                        self.messages[assistantIndex].thinkingText = thinking
                    }
                },
                onRawPiece: { piece in firstDecodeText += piece },
                onToken: { net in
                    self.generationTokenCount += 1
                    if net { self.netTokenCount += 1 }
                    if self.generationTokenCount % 16 == 0 {
                        self.refreshTokenUsage()
                    }
                },
                netCountSoFar: { self.netTokenCount },
                requestStop: { await self.requestStopCurrentRunner() }
            )

            if engageToolLoop {
                try await self.maybeRunToolLoop(
                    firstDecodeText: firstDecodeText,
                    assistantIndex: assistantIndex,
                    maxTokens: runnerMaxTokens,
                    netCap: netCap
                )
            }

            self.generationEnd = Date()

            // Translate the final message state into an outcome. The
            // tool loop already stamped `.finalAnswer(...)` as the
            // trace terminator on success; for the no-tool path we
            // synthesise a single-step trace from the visible body.
            let finalText = assistantIndex < self.messages.count
                ? self.messages[assistantIndex].text
                : ""
            // Same bounds guard as `finalText` above: the message can vanish
            // mid-turn (e.g. transcript cleared) while we're suspended, so
            // don't subscript unconditionally.
            var trace = (assistantIndex < self.messages.count
                ? self.messages[assistantIndex].steps
                : nil)
                ?? StepTrace.finalAnswer(finalText)
            self.stampSegmentTelemetry(
                trace: &trace,
                at: assistantIndex,
                segmentStart: segmentStart,
                baselineNetTokens: baselineNetTokens
            )

            // Structured handoff (preferred): the agent emitted an
            // `agents.handoff` tool call. The call lands in the trace
            // via the standard tool-loop path; the inert ack is what
            // the model sees as feedback. We extract the target +
            // payload here and return a `.handoff` outcome the
            // composition driver will follow. The visible body is left
            // untouched — the tool tokens were already stripped during
            // the tool-loop's stage-1 pass.
            if let dispatch = HandoffDispatch.parse(
                outcome: .completed(text: finalText, trace: trace)
            ) {
                return .handoff(
                    target: dispatch.target,
                    payload: dispatch.payload,
                    trace: trace
                )
            }

            // Free-text envelope (fallback): older agent configs that
            // emit `<<HANDOFF target="…">>` … `<<END_HANDOFF>>` in
            // their visible body. Stripped from the rendered reply
            // and converted to a `.handoff` outcome the same way the
            // structured route is. Will be removed once no shipping
            // agent relies on it.
            let parsed = HandoffEnvelope.parse(finalText)
            if let handoff = parsed.handoff {
                if assistantIndex < self.messages.count {
                    self.messages[assistantIndex].text = parsed.visibleText
                }
                return .handoff(target: handoff.target, payload: handoff.payload, trace: trace)
            }

            return .completed(text: finalText, trace: trace)
        } catch is CancellationError {
            self.finalizeIncompleteTrace(at: assistantIndex, with: .cancelled)
            return .abandoned(
                reason: "cancelled",
                trace: self.stampedTraceForAbnormalExit(
                    at: assistantIndex,
                    fallback: StepTrace(steps: [.cancelled]),
                    segmentStart: segmentStart,
                    baselineNetTokens: baselineNetTokens
                )
            )
        } catch LlamaError.cancelled {
            self.finalizeIncompleteTrace(at: assistantIndex, with: .cancelled)
            return .abandoned(
                reason: "cancelled",
                trace: self.stampedTraceForAbnormalExit(
                    at: assistantIndex,
                    fallback: StepTrace(steps: [.cancelled]),
                    segmentStart: segmentStart,
                    baselineNetTokens: baselineNetTokens
                )
            )
        } catch MLXRunnerError.cancelled {
            self.finalizeIncompleteTrace(at: assistantIndex, with: .cancelled)
            return .abandoned(
                reason: "cancelled",
                trace: self.stampedTraceForAbnormalExit(
                    at: assistantIndex,
                    fallback: StepTrace(steps: [.cancelled]),
                    segmentStart: segmentStart,
                    baselineNetTokens: baselineNetTokens
                )
            )
        } catch {
            let message = String(describing: error)
            self.finalizeIncompleteTrace(at: assistantIndex, with: .error(message))
            return .failed(
                message: message,
                trace: self.stampedTraceForAbnormalExit(
                    at: assistantIndex,
                    fallback: StepTrace(steps: [.error(message)]),
                    segmentStart: segmentStart,
                    baselineNetTokens: baselineNetTokens
                )
            )
        }
    }

    /// Populate `trace.telemetry` with this segment's measurements and
    /// write it back to the assistant message at `index`. The token
    /// count is the delta of `netTokenCount` since segment start so
    /// composition turns attribute decode work to the right segment.
    /// Tool latencies are merged from any prior `recordToolLatency`
    /// call inside this segment (the tool loop stamps directly onto
    /// `messages[index].steps?.telemetry` mid-flight).
    @MainActor
    func stampSegmentTelemetry(
        trace: inout StepTrace,
        at index: Int,
        segmentStart: Date,
        baselineNetTokens: Int
    ) {
        var telemetry = trace.telemetry ?? StepTrace.TurnTelemetry()
        // Carry forward any per-tool latency the tool loop already
        // recorded against the message's stored trace — that value is
        // authoritative because the loop wrote it during invocation,
        // before the trace snapshot we're stamping was even read.
        if index < self.messages.count,
           let stored = self.messages[index].steps?.telemetry {
            for (name, ms) in stored.toolLatencyMillisByName {
                telemetry.toolLatencyMillisByName[name, default: 0] = max(
                    telemetry.toolLatencyMillisByName[name] ?? 0, ms
                )
            }
        }
        telemetry.tokens = max(0, self.netTokenCount - baselineNetTokens)
        telemetry.durationMillis = Int(Date().timeIntervalSince(segmentStart) * 1000)
        telemetry.refreshCounts(from: trace.steps)
        trace.telemetry = telemetry
        if index < self.messages.count {
            self.messages[index].steps = trace
        }
    }

    /// Cancellation / error paths reach for whatever trace the message
    /// currently holds, fall back to a minimal terminator-only trace if
    /// none exists, then stamp telemetry the same way the success path
    /// does. Mirrors `stampSegmentTelemetry` but works against a value
    /// (vs `inout`) so the caller can inline it into the catch arms.
    @MainActor
    func stampedTraceForAbnormalExit(
        at index: Int,
        fallback: StepTrace,
        segmentStart: Date,
        baselineNetTokens: Int
    ) -> StepTrace {
        // Bounds-guarded like the success path (line ~558) and
        // `stampSegmentTelemetry`: a mid-turn `messages` mutation
        // (transcript load, conversation switch) can shrink the array
        // while this turn is suspended, and every catch arm routes here.
        var trace = (index < self.messages.count ? self.messages[index].steps : nil) ?? fallback
        self.stampSegmentTelemetry(
            trace: &trace,
            at: index,
            segmentStart: segmentStart,
            baselineNetTokens: baselineNetTokens
        )
        return trace
    }

    /// Signal whichever backend is currently running to stop at the
    /// next cancellation check. Used by both the user-initiated Stop
    /// button and the internal net-token-cap breaker (when reasoning
    /// models finish their reply inside a larger decode budget).
    /// Unlike `stop()`, doesn't cancel the VM-level `generationTask`
    /// — the stream loop is breaking out on its own and needs to
    /// finish committing state (vault write, TTS, KV compaction).
    func requestStopCurrentRunner() async {
        await self.activeChatRunner.requestStop()
    }

    func stop() {
        let runner = self.activeChatRunner
        Task {
            await runner.requestStop()
        }
        generationTask?.cancel()
        generationTask = nil
        speechSynthesizer.stop()
    }

    /// Regenerate the most recent assistant response. Pops the last
    /// user+assistant pair from the transcript, rewinds the backend so its
    /// KV cache matches, then re-sends the original user turn (with any
    /// attached image) via `send()`.
    ///
    /// No-op when a generation is in flight, when the last two messages
    /// aren't a user→assistant pair, or when no model is loaded.
    func regenerateLast() {
        guard unspoolLastTurn() else { return }
        let runner = self.activeChatRunner
        Task {
            await runner.rewindLastTurn()
            await MainActor.run { self.send() }
        }
    }

    /// Pop the most recent user turn (and its assistant reply) back into the
    /// composer for editing. Next press of Send re-runs the turn. Same rewind
    /// mechanics as `regenerateLast` — the backend's pre-turn state is
    /// restored — but control returns to the user before sending.
    func editLastUserMessage() {
        guard unspoolLastTurn() else { return }
        let runner = self.activeChatRunner
        Task {
            await runner.rewindLastTurn()
        }
    }

    /// After the first decode completes, look for a Llama 3.1 tool call
    /// in the assistant text. If found: strip the raw tool tokens from
    /// the visible body, stamp the trace with the request (so the UI
    /// shows a spinner while the tool runs), invoke the tool, stamp the
    /// result, then run a second decode for the final answer.
    ///
    /// The trace is stamped in three stages so `StepTraceDisclosure` can
    /// render intermediate states:
    ///   1. `.assistantText(prefix)` + `.toolCall` — spinner: "running X…"
    ///   2. `.toolResult` appended — spinner: "awaiting final answer…"
    ///   3. `.finalAnswer` appended — terminator; disclosure settles.
    ///
    /// If the turn is cancelled or errors out before reaching stage 3,
    /// the caller (`send`) finalises the trace with the appropriate
    /// terminator so historical rows never show a perpetual spinner.
    ///
    /// One step per turn (`maxSteps = 1`). Multi-step is deferred to a
    /// later PR — this fires at most once.
    @MainActor
    func maybeRunToolLoop(
        firstDecodeText: String,
        assistantIndex: Int,
        maxTokens: Int,
        netCap: Int
    ) async throws {
        let parser = ToolCallParser(
            family: ToolCallParser.Family(agentController.activeToolFamily)
        )
        guard let match = parser.findFirstCall(in: firstDecodeText) else { return }
        guard assistantIndex < self.messages.count else { return }

        // All trace mutations route through `emitToolLoopEvent` so the
        // bytewise shape of `messages[i].steps` is dictated by
        // `AgentEvent.applyToTrace`. Visible body / `isThinking` /
        // `thinkingText` mutations remain inline because they depend on
        // the streaming think-block filter, not on the trace.

        // Stage 1: strip the tool-call tag from the visible body and
        // stamp the in-flight trace. Disclosure UI shows "running <tool>…".
        //
        // `match.prefix` is the *raw* prefix from the unfiltered stream
        // — including any `<think>...</think>` blocks the model emitted
        // before the tool call. Both the visible body and the trace's
        // `.assistantText` step want the *filtered* prefix instead, so
        // the slice we compute from the already-filtered
        // `messages[i].text` is the source of truth.
        let visiblePrefix: String
        if assistantIndex < self.messages.count,
           let tagRange = self.messages[assistantIndex].text.range(of: parser.openTag) {
            visiblePrefix = String(
                self.messages[assistantIndex].text[..<tagRange.lowerBound]
            )
            self.messages[assistantIndex].text = visiblePrefix
        } else {
            visiblePrefix = assistantIndex < self.messages.count
                ? self.messages[assistantIndex].text
                : ""
        }
        self.emitToolLoopEvent(
            .toolRequested(prefix: visiblePrefix, call: match.call),
            at: assistantIndex
        )
        self.emitToolLoopEvent(
            .toolRunning(name: match.call.name),
            at: assistantIndex
        )

        // Stage 2: invoke the tool. Registry errors surface into
        // `ToolResult` with an `error` field; the model sees them as
        // ipython content and can recover. Wall-clock around the
        // invoke goes into the trace's per-tool latency map (item 8
        // telemetry); the ack is fast for the synthetic tools but real
        // ones (http.fetch, fs.read on large files) can dominate the
        // turn so this number is what the user is asking about when
        // they look at the disclosure.
        let toolStart = Date()
        // Drains the streaming tool invocation through `ToolStreamConsumer`.
        // Per-line `.log` events from the tool become both a transient
        // `latestToolProgress` on the assistant message (drives the
        // disclosure's pendingRow) and an `AgentEvent.toolProgress`
        // (drives the controller's event stream). Plain (non-streaming)
        // tools come through the consumer as a single `.result` event;
        // `latestToolProgress` simply never gets set for them.
        let toolName = match.call.name
        // Callbacks are declared `@MainActor` so each `await` inside
        // `ToolStreamConsumer.consume` hops to the main actor in the
        // same order the events arrive on the stream. Ordering matters:
        // the post-loop `latestToolProgress = nil` (below the consume
        // call) must land *after* every progress update — using a
        // detached `Task { @MainActor in }` here would queue updates
        // that could race past the nil clear and leave a stale line
        // visible after the tool resolves.
        let toolResult = await ToolStreamConsumer.consume(
            registry: self.toolRegistry,
            name: toolName,
            arguments: match.call.arguments,
            onProgress: { @MainActor [weak self] line in
                guard let self else { return }
                if assistantIndex < self.messages.count {
                    self.messages[assistantIndex].latestToolProgress = line
                }
            },
            onEvent: { @MainActor [weak self] event in
                self?.emitToolLoopEvent(event, at: assistantIndex)
            }
        )
        let toolMillis = Int(Date().timeIntervalSince(toolStart) * 1000)
        if assistantIndex < self.messages.count {
            var trace = self.messages[assistantIndex].steps ?? StepTrace()
            var telemetry = trace.telemetry ?? StepTrace.TurnTelemetry()
            telemetry.recordToolLatency(match.call.name, millis: toolMillis)
            trace.telemetry = telemetry
            self.messages[assistantIndex].steps = trace
            // Clear the transient progress string once the tool has
            // resolved — the disclosure's pendingRow falls back to
            // "awaiting final answer..." for the second-decode pause.
            self.messages[assistantIndex].latestToolProgress = nil
            self.emitToolLoopEvent(.toolResulted(toolResult), at: assistantIndex)
        }

        // Stage 3: feed the tool output back as an ipython-role message
        // and decode the final answer. Prefer `error` when set so the
        // model sees what failed.
        let feedback = toolResult.error ?? toolResult.output
        let secondStream = await self.llama.appendToolResultAndContinue(
            toolResult: feedback,
            family: agentController.activeToolFamily,
            maxTokens: maxTokens
        )
        var finalAnswer = ""
        // Same think-block filter as the first decode — reasoning
        // models can emit <think> in either decode pass.
        var thinkFilter2 = ThinkBlockStreamFilter()
        for try await piece in secondStream {
            let display = thinkFilter2.feed(piece)
            if assistantIndex < self.messages.count {
                if !display.isEmpty {
                    self.messages[assistantIndex].text += display
                }
                self.messages[assistantIndex].isThinking = thinkFilter2.inThink
                if !thinkFilter2.thinking.isEmpty {
                    self.messages[assistantIndex].thinkingText = thinkFilter2.thinking
                }
            }
            finalAnswer += piece
            // Notify observers of the streamed second-decode chunk.
            // No trace effect — `AgentEvent.applyToTrace` ignores
            // `.finalChunk`. Carries the post-think-filter text so a UI
            // observer sees what the user is about to read; the raw
            // piece is preserved in the `finalAnswer` accumulator that
            // lands as `.finalAnswer(...)` below.
            if !display.isEmpty {
                self.emitToolLoopEvent(.finalChunk(display), at: assistantIndex)
            }
            self.generationTokenCount += 1
            if !display.isEmpty {
                self.netTokenCount += 1
            }
            // Match the periodic refresh in the first-decode loop
            // so the header keeps climbing during the tool-loop's
            // second decode too.
            if self.generationTokenCount % 16 == 0 {
                self.refreshTokenUsage()
            }
            // Net-token cap for the tool loop's second decode.
            // Same rule as the first decode — ignore thinking
            // content, enforce the user's cap on rendered output.
            if self.netTokenCount >= netCap, !thinkFilter2.inThink {
                await self.requestStopCurrentRunner()
                break
            }
        }
        let tail2 = thinkFilter2.flush()
        if assistantIndex < self.messages.count {
            if !tail2.isEmpty {
                self.messages[assistantIndex].text += tail2
            }
            self.messages[assistantIndex].isThinking = false
            if !thinkFilter2.thinking.isEmpty {
                self.messages[assistantIndex].thinkingText = thinkFilter2.thinking
            }
        }
        if assistantIndex < self.messages.count {
            self.emitToolLoopEvent(
                .terminated(.finalAnswer(finalAnswer)),
                at: assistantIndex
            )
        }
    }

    /// Apply an `AgentEvent` to the assistant message at `index`, then
    /// forward it to `AgentController.events` so external observers
    /// (streaming disclosure UI, exporters, tests) see it.
    ///
    /// Trace mutations are delegated to `AgentEvent.applyToTrace` so
    /// there is exactly one definition of "what goes into the trace
    /// when X happens" — covered by `AgentEventTests.bytewiseFinalTrace`.
    /// Visible-body / `isThinking` mutations stay in the loop driver
    /// because they depend on the streaming `ThinkBlockStreamFilter`
    /// state that doesn't fit a per-event interface.
    @MainActor
    func emitToolLoopEvent(_ event: AgentEvent, at index: Int) {
        guard index < messages.count else { return }
        // Lazy-initialise the trace on first event.
        var trace = messages[index].steps ?? StepTrace()
        let before = trace.steps.count
        event.applyToTrace(&trace)
        if trace.steps.count != before {
            messages[index].steps = trace
        }
        agentController.emit(event)
    }

    /// Append a terminator step to an in-flight trace. Called from the
    /// cancel/error paths in `send` so the disclosure UI doesn't render
    /// a perpetual spinner on turns that ended abnormally. Also forwards
    /// the corresponding `.terminated` event to the controller's stream
    /// so subscribers see end-of-turn even on the abnormal paths.
    @MainActor
    func finalizeIncompleteTrace(
        at index: Int,
        with terminator: StepTrace.Step
    ) {
        guard index < messages.count else { return }
        guard let trace = messages[index].steps, trace.terminator == nil else { return }
        emitToolLoopEvent(.terminated(terminator), at: index)
    }

    /// Resolve the active segment's agent and call its `customLoop`
    /// hook. Returns the AgentOutcome and writes the trace + final
    /// text into the segment's `ChatMessage` when the agent has a
    /// custom implementation (deterministic / non-LLM / external-
    /// service agents). Returns nil to signal "no custom loop, host
    /// must run its standard LLM decode path."
    ///
    /// The vault write for completed segments is delegated back to
    /// `runOneSegment`'s post-call block — we return the outcome and
    /// let the existing persistence logic fire there. This keeps the
    /// short-circuit additive: it adds one branch and shares every
    /// other piece of segment-completion plumbing with the LLM path.
    @MainActor
    private func runCustomLoopIfAvailable(
        agentId: AgentID,
        userText: String,
        assistantIndex: Int
    ) async -> AgentOutcome? {
        // Default agent has no JSON-backed registry entry and never
        // overrides customLoop, so the lookup is skipped — the
        // standard LLM path handles every Default-agent turn.
        guard agentId != DefaultAgent.id else { return nil }
        // Cloud backend has no `AgentRunner` conformance yet, so the
        // decoder closure below would silently fall through to MLX —
        // wrong runner, wrong context. Skip customLoop on cloud and
        // let the host's standard decode path call into `CloudRunner`.
        // Tracked: cloud + custom-loop agents would need a CloudRunner
        // AgentRunner adapter (out of scope for this PR).
        guard self.backend != .cloud else { return nil }
        guard let agent = await agentController.registry.agent(id: agentId) else {
            return nil
        }
        let toolRegistry = self.toolRegistry
        // Phase 5c: gate the customLoop invoker against the active
        // workspace's tool allow-list. Same shape as the plugin
        // invoker in `bootstrapAgents` — main-actor read at call
        // time so workspace switches mid-session are honoured.
        let invoker: ToolInvoker = { [weak self] name, args in
            let allow = await MainActor.run { self?.effectiveEnabledTools }
            if let allow, !allow.contains(name) {
                return ToolResult(
                    output: "",
                    error: "tool '\(name)' is disabled in this workspace's tool allow-list"
                )
            }
            return try await toolRegistry.invoke(name: name, arguments: args)
        }
        // Hand the customLoop agent an LLM decode hook wired to the
        // active backend. Required by `PlannerAgent` (item 10), which
        // owns its own loop but still needs to talk to the model.
        // Deterministic / tool-only agents leave the hook unused.
        // Both backends conform to `AgentRunner` via the
        // `+AgentRunner` adapters; we pick the one matching `backend`.
        let backendCopy = self.backend
        let llamaRunner = self.llama
        let mlxRunner = self.mlx
        let decoder: AgentDecoder = { messages, params in
            let runner: any AgentRunner = backendCopy == .llama
                ? llamaRunner
                : mlxRunner
            let stream = runner.decode(messages: messages, params: params)
            var text = ""
            for try await chunk in stream {
                text += chunk
            }
            return text
        }
        let context = AgentContext(
            runner: RunnerHandle(
                backend: currentBackendPreference,
                templateFamily: agentController.activeToolFamily,
                maxContext: 0,
                currentTokenCount: 0
            ),
            tools: agentController.toolCatalog,
            transcript: [],
            stepCount: 0,
            retrieve: agentController.retriever,
            invokeTool: invoker,
            decode: decoder
        )
        let trace: StepTrace?
        do {
            trace = try await agent.customLoop(
                turn: AgentTurn(userText: userText),
                context: context
            )
        } catch {
            logs.log(
                .warning,
                source: "agents",
                message: "customLoop threw for \(agentId)",
                payload: String(describing: error)
            )
            // Fall through to LLM path on a customLoop throw — the
            // host's standard loop is the safe fallback. The error is
            // preserved in the Console for debugging.
            return nil
        }
        guard let trace else { return nil }

        // Materialise the trace into the segment's ChatMessage. Pull
        // the user-visible text from the trace's terminator (when
        // it's a finalAnswer); other terminators surface as outcomes
        // without a body so the composition layer can route them.
        let finalText: String
        switch trace.terminator {
        case .finalAnswer(let text): finalText = text
        case .cancelled, .budgetExceeded, .error, .none: finalText = ""
        default: finalText = ""
        }
        if assistantIndex < messages.count {
            messages[assistantIndex].text = finalText
            messages[assistantIndex].steps = trace
        }
        // Mirror the LLM path's event emission so observers see a
        // single `terminated` event regardless of whether the segment
        // was driven by an LLM decode or a custom loop.
        if let term = trace.terminator {
            agentController.emit(.terminated(term))
        }

        switch trace.terminator {
        case .finalAnswer(let text):
            return .completed(text: text, trace: trace)
        case .cancelled:
            return .abandoned(reason: "cancelled", trace: trace)
        case .budgetExceeded:
            return .failed(message: "step budget exhausted", trace: trace)
        case .error(let message):
            return .failed(message: message, trace: trace)
        case .none, .some:
            return .completed(text: finalText, trace: trace)
        }
    }

    /// Shared precondition + transcript mutation for regenerate and
    /// edit-and-resend. Returns `true` when the last user+assistant pair was
    /// popped and the composer repopulated with the original user text +
    /// image; `false` means the caller should abort (no-op).
    private func unspoolLastTurn() -> Bool {
        guard modelLoaded, !isGenerating else { return false }
        guard messages.count >= 2 else { return false }
        let last = messages.count - 1
        guard messages[last].role == .assistant,
              messages[last - 1].role == .user
        else { return false }

        let userTurn = messages[last - 1]
        messages.removeSubrange((last - 1)...last)
        input = userTurn.text
        pendingImageURL = userTurn.imageURL
        return true
    }
}
