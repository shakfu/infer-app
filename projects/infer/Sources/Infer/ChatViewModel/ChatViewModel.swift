import Foundation
import InferAgents
import InferAppCore
import InferCore
import InferRAG
import InferSession

@MainActor
@Observable
final class ChatViewModel {
    var messages: [ChatMessage] = []
    var input: String = ""
    var backend: Backend = .llama
    var modelLoaded: Bool = false
    var modelStatus: String = "No model loaded"
    var isLoadingModel = false
    var isGenerating = false
    var errorMessage: String? = nil
    /// User-entered model input. For MLX this is an HF repo id (empty =>
    /// registry default). For llama this is an absolute path, a bare filename
    /// resolved against the configured GGUF directory, or an http(s):// URL
    /// to download before loading.
    var modelInput: String = ""
    /// Canonical id of the currently-loaded model; populated on successful load.
    /// For llama this is the absolute .gguf path; for MLX the HF id (or the
    /// registry default's resolved name).
    var currentModelId: String? = nil
    /// Directory used to store .gguf files downloaded via URL and to resolve
    /// bare filenames from the text field. Empty => ModelStore default.
    var ggufDirectory: String = UserDefaults.standard.string(forKey: PersistKey.ggufDirectory) ?? "" {
        didSet { UserDefaults.standard.set(ggufDirectory, forKey: PersistKey.ggufDirectory) }
    }

    /// Selected provider for the Cloud backend. Persisted separately from
    /// `backend` so flipping back to Cloud restores the last-used provider.
    var cloudProviderKind: CloudProviderKind = {
        if let raw = UserDefaults.standard.string(forKey: PersistKey.cloudProviderKind),
           let k = CloudProviderKind(rawValue: raw) {
            return k
        }
        return .openai
    }() {
        didSet {
            UserDefaults.standard.set(cloudProviderKind.rawValue, forKey: PersistKey.cloudProviderKind)
        }
    }
    /// Per-provider model id. Three slots so switching providers in the
    /// picker restores the right model (a `gpt-5` selection shouldn't
    /// follow you into Anthropic). Empty string is allowed: the user
    /// must enter a model before Load. Defaults seeded from the
    /// `CloudRecommendedModels` first entry.
    var cloudOpenAIModel: String = UserDefaults.standard.string(forKey: PersistKey.cloudOpenAIModel)
        ?? CloudRecommendedModels.defaultModelId(for: .openai) {
        didSet { UserDefaults.standard.set(cloudOpenAIModel, forKey: PersistKey.cloudOpenAIModel) }
    }
    var cloudAnthropicModel: String = UserDefaults.standard.string(forKey: PersistKey.cloudAnthropicModel)
        ?? CloudRecommendedModels.defaultModelId(for: .anthropic) {
        didSet { UserDefaults.standard.set(cloudAnthropicModel, forKey: PersistKey.cloudAnthropicModel) }
    }
    var cloudOpenRouterModel: String = UserDefaults.standard.string(forKey: PersistKey.cloudOpenRouterModel)
        ?? CloudRecommendedModels.defaultModelId(for: .openrouter) {
        didSet { UserDefaults.standard.set(cloudOpenRouterModel, forKey: PersistKey.cloudOpenRouterModel) }
    }
    var cloudCompatModel: String = UserDefaults.standard.string(forKey: PersistKey.cloudCompatModel) ?? "" {
        didSet { UserDefaults.standard.set(cloudCompatModel, forKey: PersistKey.cloudCompatModel) }
    }
    /// Human-readable name for the active OpenAI-compatible endpoint. Drives
    /// the keychain account string (`compat.<normalized-name>`) so multiple
    /// endpoints don't share credentials.
    var cloudCompatName: String = UserDefaults.standard.string(forKey: PersistKey.cloudCompatName) ?? "" {
        didSet { UserDefaults.standard.set(cloudCompatName, forKey: PersistKey.cloudCompatName) }
    }
    /// Base URL for the active OpenAI-compatible endpoint. Validated by
    /// `CloudEndpointPolicy.isAcceptable` at Load time — `https://` or
    /// `http://localhost`.
    var cloudCompatURL: String = UserDefaults.standard.string(forKey: PersistKey.cloudCompatURL) ?? "" {
        didSet { UserDefaults.standard.set(cloudCompatURL, forKey: PersistKey.cloudCompatURL) }
    }
    /// Preset id (`compat:<slug>`) identifying which preloaded
    /// OpenAI-compatible endpoint from `cloud-providers.json` is
    /// active. Empty string = no preset (the user typed name + URL
    /// by hand). Only meaningful when `cloudProviderKind` is
    /// `.openaiCompatible`. `makeCloudProvider()` reads this to choose
    /// between preset-derived and free-form name/URL.
    var cloudCompatPresetId: String = UserDefaults.standard.string(forKey: PersistKey.cloudCompatPresetId) ?? "" {
        didSet { UserDefaults.standard.set(cloudCompatPresetId, forKey: PersistKey.cloudCompatPresetId) }
    }
    /// Incremented after each model-list fetch so the picker re-reads
    /// `CloudModelCatalog`'s cache, which is not observable itself.
    var cloudModelCatalogRevision = 0
    var isRefreshingCloudModels = false

    // MARK: - Stable Diffusion state

    /// Either a local file path, an `https://` URL, or an HF reference of
    /// the form `repo/path/to/file.safetensors`. Resolved at Load time.
    var sdModelInput: String = UserDefaults.standard.string(forKey: PersistKey.sdModelInput) ?? "" {
        didSet { UserDefaults.standard.set(sdModelInput, forKey: PersistKey.sdModelInput) }
    }
    /// Multi-file (Z-Image, Flux) component paths. Each accepts the same
    /// shapes as `sdModelInput`: local path, `https://` URL, or
    /// `namespace/name/path/file.ext` HF reference. Empty = unused.
    var sdDiffusionModelInput: String = UserDefaults.standard.string(forKey: PersistKey.sdDiffusionModelInput) ?? "" {
        didSet { UserDefaults.standard.set(sdDiffusionModelInput, forKey: PersistKey.sdDiffusionModelInput) }
    }
    var sdVAEInput: String = UserDefaults.standard.string(forKey: PersistKey.sdVAEInput) ?? "" {
        didSet { UserDefaults.standard.set(sdVAEInput, forKey: PersistKey.sdVAEInput) }
    }
    var sdLLMInput: String = UserDefaults.standard.string(forKey: PersistKey.sdLLMInput) ?? "" {
        didSet { UserDefaults.standard.set(sdLLMInput, forKey: PersistKey.sdLLMInput) }
    }
    var sdT5XXLInput: String = UserDefaults.standard.string(forKey: PersistKey.sdT5XXLInput) ?? "" {
        didSet { UserDefaults.standard.set(sdT5XXLInput, forKey: PersistKey.sdT5XXLInput) }
    }
    var sdClipLInput: String = UserDefaults.standard.string(forKey: PersistKey.sdClipLInput) ?? "" {
        didSet { UserDefaults.standard.set(sdClipLInput, forKey: PersistKey.sdClipLInput) }
    }
    var sdOffloadToCPU: Bool = UserDefaults.standard.bool(forKey: PersistKey.sdOffloadToCPU) {
        didSet { UserDefaults.standard.set(sdOffloadToCPU, forKey: PersistKey.sdOffloadToCPU) }
    }
    /// CPU thread count for sd-cpp. 0 = auto (half of `activeProcessorCount`).
    /// Surface as a stepper in the Components disclosure so users can dial
    /// it down further on machines that need more headroom for the
    /// WindowServer or up on Mac Pros where 8 threads under-utilises.
    var sdNThreads: Int = UserDefaults.standard.integer(forKey: PersistKey.sdNThreads) {
        didSet { UserDefaults.standard.set(sdNThreads, forKey: PersistKey.sdNThreads) }
    }
    var sdPrompt: String = UserDefaults.standard.string(forKey: PersistKey.sdPrompt) ?? "" {
        didSet { UserDefaults.standard.set(sdPrompt, forKey: PersistKey.sdPrompt) }
    }
    var sdNegativePrompt: String = UserDefaults.standard.string(forKey: PersistKey.sdNegativePrompt) ?? "" {
        didSet { UserDefaults.standard.set(sdNegativePrompt, forKey: PersistKey.sdNegativePrompt) }
    }
    var sdWidth: Int = {
        let v = UserDefaults.standard.integer(forKey: PersistKey.sdWidth)
        return v > 0 ? v : 512
    }() {
        didSet { UserDefaults.standard.set(sdWidth, forKey: PersistKey.sdWidth) }
    }
    var sdHeight: Int = {
        let v = UserDefaults.standard.integer(forKey: PersistKey.sdHeight)
        return v > 0 ? v : 512
    }() {
        didSet { UserDefaults.standard.set(sdHeight, forKey: PersistKey.sdHeight) }
    }
    var sdSteps: Int = {
        let v = UserDefaults.standard.integer(forKey: PersistKey.sdSteps)
        return v > 0 ? v : 20
    }() {
        didSet { UserDefaults.standard.set(sdSteps, forKey: PersistKey.sdSteps) }
    }
    var sdCfgScale: Double = {
        let v = UserDefaults.standard.double(forKey: PersistKey.sdCfgScale)
        return v > 0 ? v : 7.0
    }() {
        didSet { UserDefaults.standard.set(sdCfgScale, forKey: PersistKey.sdCfgScale) }
    }
    var sdSampler: SDSampler = {
        if let raw = UserDefaults.standard.string(forKey: PersistKey.sdSampler),
           let s = SDSampler(rawValue: raw) {
            return s
        }
        return .eulerA
    }() {
        didSet { UserDefaults.standard.set(sdSampler.rawValue, forKey: PersistKey.sdSampler) }
    }
    /// Stored as String so "blank = random per generation" survives a
    /// `UserDefaults.integer(forKey:)` call (which would otherwise return
    /// 0 indistinguishably from absent).
    var sdSeedInput: String = UserDefaults.standard.string(forKey: PersistKey.sdSeed) ?? "" {
        didSet { UserDefaults.standard.set(sdSeedInput, forKey: PersistKey.sdSeed) }
    }
    /// Active image-generation backend for the Image tab. Independent
    /// of the chat `Backend` enum.
    var imageBackend: ImageBackend = {
        if let raw = UserDefaults.standard.string(forKey: PersistKey.imageBackend),
           let v = ImageBackend(rawValue: raw) {
            return v
        }
        return .localSD
    }() {
        didSet { UserDefaults.standard.set(imageBackend.rawValue, forKey: PersistKey.imageBackend) }
    }

    /// OpenAI image-gen params. Persisted independently of the local-SD
    /// width/height/steps so flipping back and forth doesn't clobber
    /// either side's settings.
    var openaiImageSize: CloudImageParams.Size = {
        if let raw = UserDefaults.standard.string(forKey: PersistKey.openaiImageSize),
           let v = CloudImageParams.Size(rawValue: raw) {
            return v
        }
        return .auto
    }() {
        didSet { UserDefaults.standard.set(openaiImageSize.rawValue, forKey: PersistKey.openaiImageSize) }
    }
    var openaiImageQuality: CloudImageParams.Quality = {
        if let raw = UserDefaults.standard.string(forKey: PersistKey.openaiImageQuality),
           let v = CloudImageParams.Quality(rawValue: raw) {
            return v
        }
        return .auto
    }() {
        didSet { UserDefaults.standard.set(openaiImageQuality.rawValue, forKey: PersistKey.openaiImageQuality) }
    }
    var openaiImageFormat: CloudImageParams.OutputFormat = {
        if let raw = UserDefaults.standard.string(forKey: PersistKey.openaiImageFormat),
           let v = CloudImageParams.OutputFormat(rawValue: raw) {
            return v
        }
        return .png
    }() {
        didSet { UserDefaults.standard.set(openaiImageFormat.rawValue, forKey: PersistKey.openaiImageFormat) }
    }
    var openaiImageBackground: CloudImageParams.Background = {
        if let raw = UserDefaults.standard.string(forKey: PersistKey.openaiImageBackground),
           let v = CloudImageParams.Background(rawValue: raw) {
            return v
        }
        return .auto
    }() {
        didSet { UserDefaults.standard.set(openaiImageBackground.rawValue, forKey: PersistKey.openaiImageBackground) }
    }

    var sdModelLoaded: Bool = false
    var sdModelStatus: String = "No image model loaded"
    var sdIsLoadingModel: Bool = false
    var sdIsGenerating: Bool = false
    var sdProgress: SDProgress? = nil
    var sdDownloadProgress: Double? = nil
    var sdErrorMessage: String? = nil
    /// Set when the heavy-model gate refused a load. Carries the
    /// human-readable reason and the acknowledgement key that
    /// `acknowledgeHeavySDModelAndLoad()` would persist. Cleared on the
    /// next successful load attempt.
    var sdHeavyModelGate: SDHeavyModelGate? = nil
    /// Identifiers (trimmed primary inputs) the user has explicitly
    /// acknowledged. Persisted as a JSON-encoded `[String]` under
    /// `PersistKey.sdAcknowledgedHeavyModels` so the warning isn't
    /// repeated on subsequent loads of the same model.
    var sdAcknowledgedHeavyModels: [String] = {
        guard let data = UserDefaults.standard.data(forKey: PersistKey.sdAcknowledgedHeavyModels),
              let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return list
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(sdAcknowledgedHeavyModels) {
                UserDefaults.standard.set(data, forKey: PersistKey.sdAcknowledgedHeavyModels)
            }
        }
    }
    /// Persistent gallery, sorted newest-first. Built at launch by scanning
    /// the output directory's PNG + JSON sidecar pairs and appended to as
    /// each new generation completes.
    var sdGallery: [SDGalleryEntry] = []
    var sdLoadTask: Task<Void, Never>? = nil
    var sdGenerationTask: Task<Void, Never>? = nil
    /// Previously-loaded models from the vault, filtered to those whose local
    /// artifact still exists. Refreshed after each successful load and on init.
    var availableModels: [VaultModelEntry] = []
    var settings: InferSettings = InferSettings.load()
    var downloadProgress: Double? = nil
    var tokenUsage: TokenUsage? = nil
    /// `n_ctx_train` of the currently-loaded llama model. Nil for MLX,
    /// cloud, and the no-model state. Surfaced so the Settings UI can
    /// clamp the user-facing `nCtx` slider to what the model was
    /// actually trained on. Refreshed at load time.
    var modelContextTrainLimit: Int? = nil
    /// Number of stream pieces received for the current or most-recent
    /// generation. For both backends, stream pieces correspond 1:1 with
    /// sampled tokens in the common case (they may merge for multi-byte UTF-8
    /// fragments — close enough for a user-facing tok/s readout).
    var generationTokenCount: Int = 0
    /// Subset of `generationTokenCount` representing "net" output —
    /// pieces that arrived as the rendered reply body rather than
    /// inside a `<think>…</think>` reasoning block. The user's
    /// `maxTokens` setting is interpreted as a cap on this net
    /// count; thinking gets its own budget on top. Lets the header
    /// expose "X net · Y generated" when reasoning models inflate
    /// the total beyond the actual reply length. Approximated by
    /// counting non-empty returns from `ThinkBlockStreamFilter.feed()`
    /// — undercounts slightly when a held-back partial tag gets
    /// released later in the stream, but the slip is at most a few
    /// characters per turn (tag-length bounded). For non-reasoning
    /// models this equals `generationTokenCount` exactly.
    var netTokenCount: Int = 0
    var generationStart: Date? = nil
    var generationEnd: Date? = nil

    /// Tokens + tok/s for the current (if generating) or most-recent
    /// generation. `net` is the subset that landed in the rendered
    /// reply body (i.e. not inside a `<think>` block); `tokens` is
    /// the raw decode count. Nil when no generation has happened in
    /// this session.
    var generationStats: (tokens: Int, net: Int, tps: Double)? {
        guard let start = generationStart, generationTokenCount > 0 else { return nil }
        let end = generationEnd ?? Date()
        let elapsed = end.timeIntervalSince(start)
        guard elapsed > 0 else { return nil }
        return (generationTokenCount, netTokenCount, Double(generationTokenCount) / elapsed)
    }
    /// State machine for agent selection. Owns the registry, the
    /// `activeAgentId`, the sorted `availableAgents` snapshot, and the
    /// cached `activeDecodingParams`. The VM is a thin adapter that
    /// translates the effects it returns into runner and transcript
    /// mutations (see `Agents.swift`). Extracted to `InferAgents` so the
    /// selection logic is unit-testable without the runner stack.
    let agentController: AgentController
    /// Dedicated llama.cpp context configured for embedding inference.
    /// Loaded lazily on the first RAG ingest/query; stays resident
    /// after that. Independent of the chat `LlamaRunner`/`MLXRunner`.
    let embedder = EmbeddingRunner()
    /// Cross-encoder reranker (bge-reranker-v2-m3). Scores (query,
    /// chunk) pairs and is used by the RAG pipeline to reorder
    /// hybrid-search candidates when the user enables reranking on
    /// a workspace. Lazy-loads; stays resident after first use.
    let reranker = RerankerRunner()
    /// RAG vector store (sqlite-vec via SQLiteVec's bundled SQLite).
    /// One shared instance for the whole app; separate DB file from
    /// the main vault. Schema is bootstrapped lazily on first use.
    let vectorStore: VectorStore
    /// Non-modal notification surface for background confirmations
    /// (duplicate success, non-fatal warnings). Overlaid on `ChatView`;
    /// any `@MainActor` code can call `toasts.show(_:)` to surface a
    /// short message without an alert dialog.
    let toasts = ToastCenter()
    /// Structured log sink. All code paths that previously wrote to
    /// stderr now also call `logs.log(...)`; stderr remains the
    /// fallback so developers running from a shell still see output.
    /// Surfaced in the Console sidebar tab.
    let logs: LogCenter
    /// True while a background download of the embedding model is
    /// in flight. Observed by the workspace sheet to show progress
    /// and disable scan affordances.
    var embeddingModelDownloading: Bool = false
    /// Fractional progress of the embedding model download [0, 1].
    var embeddingModelDownloadProgress: Double = 0
    /// Same pair for the reranker model.
    var rerankerModelDownloading: Bool = false
    var rerankerModelDownloadProgress: Double = 0
    /// Live ingestion progress, non-nil while a scan is running.
    /// Observed by the workspace sheet's progress UI.
    var ingestProgress: IngestProgress? = nil
    /// Corpus stats for the workspace currently visible in the
    /// management sheet. Refreshed after `refreshCorpusStats`; nil
    /// if the sheet isn't open or no workspace is selected.
    var corpusStats: (workspaceId: Int64, sources: Int, chunks: Int)? = nil

    /// All workspaces in the vault. Refreshed on launch and after
    /// create/rename/delete. The Default workspace (created by the v4
    /// migration) is always present — this array is never empty on a
    /// healthy vault.
    var workspaces: [WorkspaceSummary] = []
    /// Id of the currently-active workspace. Persisted to UserDefaults.
    /// Every new conversation is created against this workspace; the
    /// RAG pipeline scopes its queries to this workspace's corpus.
    /// Nil at first launch before workspaces are loaded; set to the
    /// persisted value (or the Default workspace id) after bootstrap.
    var activeWorkspaceId: Int64? = nil
    /// Workspace currently open in the management sheet (nil = sheet
    /// dismissed). Presenting the sheet from the header switcher sets
    /// this to the currently-active workspace, which prefills fields.
    var workspaceInSheet: WorkspaceSummary? = nil
    /// True when the management sheet is presenting the create-new form
    /// rather than editing an existing workspace.
    var creatingWorkspace: Bool = false

    /// Listing currently displayed in the agent inspector sheet.
    /// Single source of truth so the sheet can be triggered from
    /// anywhere — library row click, app-level command (`Cmd+Shift+I`),
    /// or future plugin-driven openers — and always present on `ChatView`,
    /// which stays in the view hierarchy regardless of which sidebar
    /// tab is active. Setting to nil dismisses.
    var inspectorListing: AgentListing? = nil

    /// Mirror of `mcpHost.summaries` for the Agents tab UI. Refreshed
    /// after every bootstrap / reload by the host wiring code in
    /// `bootstrapAgents`. Sorted by id (the host already returns it
    /// sorted) so the list view doesn't shuffle on refresh. Empty
    /// when the user has no MCP configs in their app-support dir.
    var mcpServers: [MCPServerSummary] = []
    /// Mirror of the most recent `MCPLoadDiagnostic` batch — surfaced
    /// in the Agents tab as a banner above the server list. Reset on
    /// every reload so the user sees only currently-broken servers.
    var mcpDiagnostics: [MCPLoadDiagnostic] = []
    /// Per-plugin status assembled at startup by `bootstrapAgents` from
    /// `PluginLoader.loadAll`'s result. Drives the Plugins tab in the
    /// Settings window — one row per compiled-in plugin, showing
    /// either the tools it contributed (loaded path) or the failure
    /// message (error path). Order matches `allPluginTypes` (which in
    /// turn matches `plugins.json`).
    var pluginStatus: [PluginStatusEntry] = []
    /// True while a reload is in flight so the UI can disable the
    /// reload button and show a spinner. Set on the MainActor by the
    /// VM before kicking off the reload task; cleared after the host
    /// finishes.
    var mcpReloading: Bool = false

    /// Registry of locally-implemented Swift tools. Populated at init
    /// with the PR 2 built-ins (`clock.now`, `text.wordcount`). Grows
    /// as more tools ship. MCP-backed tools land here too via
    /// `mcpHost.bootstrap`, which spawns each configured server,
    /// runs `initialize` + `tools/list`, and registers one
    /// `MCPBuiltinTool` adapter per discovered tool. The agent loop's
    /// `invoke(name:arguments:)` path consumes the merged catalog.
    let toolRegistry = ToolRegistry()
    /// Snapshot of tool names currently in the registry (built-ins +
    /// plugin-registered + MCP-discovered). Refreshed on demand by
    /// `refreshAvailableToolNames`; consumed by the per-workspace
    /// "Available tools" disclosure in `WorkspaceSettingsInline`
    /// which needs to enumerate every tool in order to render
    /// per-row checkboxes. Sorted alphabetically so the rendered
    /// list is stable across refreshes.
    var availableToolNames: [String] = []

    /// Owns the running MCP server subprocesses. Bootstrapped during
    /// `bootstrapAgents` from `~/Library/Application Support/Infer/mcp/`
    /// and torn down by `AppDelegate.applicationWillTerminate` so
    /// child processes don't leak across app restarts. Empty in unit
    /// tests; the chat UI works fine with no MCP servers configured.
    let mcpHost = MCPHost()

    let llama = LlamaRunner()
    let mlx = MLXRunner()
    /// Hosted-API runner (OpenAI, Anthropic, OpenAI-compatible). Configured
    /// lazily on first cloud "Load" — there's no model file to mmap, only a
    /// provider + model id + key. See `Loading.swift:loadCloud` for the
    /// configure path.
    let cloud = CloudRunner()
    /// Stable Diffusion (image generation) runner. Lives outside the
    /// `Backend` enum because image gen is a dedicated sidebar panel
    /// rather than a chat backend — see `Sidebar/ImagePanel.swift`.
    let sd = StableDiffusionRunner()
    /// Cloud image runner (OpenAI gpt-image-1). Independent of `sd` so
    /// the user can flip the Image tab between local SD and cloud
    /// without affecting the local-SD model load. Configured lazily on
    /// first cloud generate; see `cloudImageGenerate()`.
    let cloudImage = CloudImageRunner()
    let ggufDownloader = GGUFDownloader()
    let speechRecognizer = SpeechRecognizer()
    let speechSynthesizer = SpeechSynthesizer()
    let bargeInMonitor = TTSBargeInMonitor()
    let whisperModels: WhisperModelManager
    let whisperDictation: WhisperDictation
    let pushToTalkMonitor = PushToTalkMonitor()
    let audioRecorder = AudioFileRecorder()

    /// True while a dropped audio file is being transcribed. Mutually
    /// exclusive for simplicity — the second drop is ignored with a banner.
    var isTranscribingFile: Bool = false
    var transcriptionStatus: String? = nil

    /// Image queued to be sent with the next message. Ephemeral: cleared on
    /// send, on reset, or when the user clicks the × on the preview chip.
    var pendingImageURL: URL? = nil

    let vault: VaultStore
    /// Per-workspace markdown wiki — curated, always-injected context
    /// composed alongside RAG. See `WikiStore` for the storage model
    /// and `buildWikiContextIfAvailable()` below for the per-turn
    /// injection helper.
    let wiki: WikiStore
    /// Token budget for the always-inject wiki context. Defaults to
    /// 8k — generous enough that authored notes for typical projects
    /// fit, conservative enough to leave room for RAG chunks +
    /// conversation history. Pinned roots bypass the cap so the user
    /// is never surprised by a pinned page being dropped.
    var wikiBudgetTokens: Int = UserDefaults.standard.integer(forKey: PersistKey.wikiBudgetTokens) > 0
        ? UserDefaults.standard.integer(forKey: PersistKey.wikiBudgetTokens)
        : 8000
    {
        didSet { UserDefaults.standard.set(wikiBudgetTokens, forKey: PersistKey.wikiBudgetTokens) }
    }
    /// Pages list for the active workspace, refreshed via
    /// `refreshWiki()` when the workspace switches or after a
    /// save/delete. Empty when no workspace is active.
    var wikiPages: [WikiPage] = []
    /// Pinned page ids for the active workspace (cached for O(1) UI
    /// pin toggle rendering). Refreshed alongside `wikiPages`.
    var wikiPins: Set<String> = []
    /// Every folder under the active workspace's wiki root, even
    /// folders containing no pages — needed so a freshly-created
    /// empty folder still renders in the tree (without this list, the
    /// tree was synthesised purely from page paths and empty folders
    /// were invisible). Refreshed alongside `wikiPages`.
    var wikiFolders: [String] = []
    /// Inverse backlinks index: lowercased page id → array of source
    /// page ids whose body contains a wikilink resolving to that
    /// target. Built once per `refreshWiki` so the per-page editor
    /// can look up backlinks in O(1) instead of walking every page
    /// in the workspace on every open + every debounced edit.
    var wikiBacklinksIndex: [String: [String]] = [:]
    /// Per-workspace sidebar page-sort preference, keyed by workspace
    /// id (as a string so it round-trips cleanly through the
    /// `UserDefaults` dictionary). The observable map drives tree
    /// re-renders; the `wikiSortMode` computed accessor reads/writes
    /// the entry for the active workspace and persists on change.
    /// Seeded from `UserDefaults` in the initializer.
    var wikiSortModeByWorkspace: [String: String] =
        (UserDefaults.standard.dictionary(forKey: "infer.wiki.sortModeByWorkspace")
            as? [String: String]) ?? [:]
    /// Active workspace's sort mode (defaults to `.alphabetical`).
    /// Setting it persists the whole map back to `UserDefaults`.
    var wikiSortMode: WikiSortMode {
        get {
            guard let id = activeWorkspaceId,
                  let raw = wikiSortModeByWorkspace[String(id)],
                  let mode = WikiSortMode(rawValue: raw) else { return .alphabetical }
            return mode
        }
        set {
            guard let id = activeWorkspaceId else { return }
            wikiSortModeByWorkspace[String(id)] = newValue.rawValue
            UserDefaults.standard.set(
                wikiSortModeByWorkspace,
                forKey: "infer.wiki.sortModeByWorkspace"
            )
        }
    }
    /// Pending refresh task. Cancelled before starting a new refresh
    /// so rapid back-to-back calls (which happen on every save / pin
    /// / move / folder op) can't race and stomp fresh state with
    /// stale snapshots — manifested as "tree flickering" or rows
    /// briefly disappearing during interaction.
    @ObservationIgnored
    var wikiRefreshTask: Task<Void, Never>? = nil
    /// Open tabs in the main content area. Tab 0 is always Chat
    /// (uncloseable, ordering-fixed); subsequent tabs are wiki pages
    /// opened from the sidebar. New entries are appended; reopening a
    /// page that's already a tab focuses it instead of duplicating.
    var openTabs: [WikiTab] = [.chat]
    /// Currently-rendered tab. Defaults to chat; switches when the
    /// user clicks a tab strip entry or opens a wiki page from the
    /// sidebar.
    var activeTab: WikiTab = .chat
    /// Backing session for the terminal tab (SPIKE). Lazily created by
    /// `openTerminal()`, retained here so the shell + scrollback survive
    /// tab switches (the content-area `switch` would otherwise deallocate
    /// the view). Nilled when the terminal tab closes.
    @ObservationIgnored
    var terminalSession: TerminalSession? = nil
    /// Fuzzy quick-switcher visibility. Bound to Cmd+O on the chat
    /// surface; the modal sheet renders `WikiQuickSwitcher`.
    var showQuickSwitcher: Bool = false
    /// Cmd+F transcript search state. `query` drives the find bar's
    /// text field and the matched-range highlighting in `MessageRow`;
    /// nil means the find bar is closed. Match positions are
    /// recomputed lazily on render — the matchCount + activeMatch
    /// fields below track the user's current navigation cursor.
    var transcriptFindQuery: String? = nil
    /// Index into the global ordered list of matches across all
    /// rendered messages. Cmd+G increments; Shift+Cmd+G decrements.
    /// Starts at 0 when the find bar opens.
    var transcriptFindActiveMatch: Int = 0
    /// Sentinel id used by the "new page" flow before the user has
    /// picked a name. New pages get a temp tab whose id is this
    /// sentinel until the first save.
    static let newWikiPageSentinel: String = ""
    /// Body of the unsaved new-page draft. Held here, not in the page
    /// view, because only the active tab is rendered: switching to chat
    /// to copy another message would otherwise discard the draft.
    var newWikiPageDraft: String = ""
    /// Folder the new-page draft saves into; empty means the wiki root.
    var newWikiPageFolder: String = ""
    /// Cached preview of what the next chat turn will inject from the
    /// wiki — page count, dropped count, approximate tokens. Refreshed
    /// alongside `wikiPages` / `wikiPins` in `refreshWiki`. Surfaced in
    /// the sidebar footer so the user can tell at a glance how much
    /// context they're committing on each turn.
    var wikiContextStats: WikiContextStats? = nil

    /// Row id of the in-progress vault conversation, or nil if no turns have
    /// been recorded yet (next `send()` will create a new row).
    var currentConversationId: Int64? = nil

    // Vault search UI state.
    var vaultQuery: String = ""
    var vaultResults: [VaultSearchHit] = []
    var vaultRecents: [VaultConversationSummary] = []
    var vaultSearchTask: Task<Void, Never>? = nil
    /// Active tag filter for the History list. AND-match — a
    /// conversation has to carry every tag in the set to be shown.
    /// Empty set = no filter.
    var vaultTagFilter: Set<String> = []
    /// Distinct tag names currently in the vault (refreshed alongside
    /// recents). Drives the tag facet filter in the History section.
    var allVaultTags: [String] = []

    var ttsEnabled: Bool = UserDefaults.standard.bool(forKey: PersistKey.ttsEnabled) {
        didSet { UserDefaults.standard.set(ttsEnabled, forKey: PersistKey.ttsEnabled) }
    }
    var ttsVoiceId: String = UserDefaults.standard.string(forKey: PersistKey.ttsVoiceId) ?? "" {
        didSet { UserDefaults.standard.set(ttsVoiceId, forKey: PersistKey.ttsVoiceId) }
    }
    /// Trailing phrase that, when detected at the end of dictated text,
    /// strips itself and submits the message. Empty disables voice send.
    var voiceSendPhrase: String = UserDefaults.standard.string(forKey: PersistKey.voiceSendPhrase) ?? "send it" {
        didSet { UserDefaults.standard.set(voiceSendPhrase, forKey: PersistKey.voiceSendPhrase) }
    }
    /// Continuous-voice ("voice loop") mode: after each assistant reply
    /// finishes being spoken, the mic auto-arms so the user can dictate the
    /// next turn. Requires TTS — toggling this on force-enables TTS;
    /// toggling TTS off clears this flag.
    var continuousVoice: Bool = UserDefaults.standard.bool(forKey: PersistKey.continuousVoice) {
        didSet { UserDefaults.standard.set(continuousVoice, forKey: PersistKey.continuousVoice) }
    }
    /// Sub-toggle of `continuousVoice`: while the loop is on, arm the
    /// barge-in mic monitor during TTS so the user can interrupt by
    /// speaking. Defaults on (headphones use case). Disable when working
    /// on speakers so TTS doesn't self-trigger via mic pickup.
    var bargeInEnabled: Bool = {
        // Default true: no prior key means new install, treat as opted in.
        UserDefaults.standard.object(forKey: PersistKey.bargeInEnabled) as? Bool ?? true
    }() {
        didSet { UserDefaults.standard.set(bargeInEnabled, forKey: PersistKey.bargeInEnabled) }
    }
/// Alternative voice-send trigger: submit after this many seconds without
    /// a new partial transcript. nil = disabled. Works alongside the trigger
    /// phrase; whichever fires first wins. Stored as string since
    /// `UserDefaults.double(forKey:)` can't distinguish 0 from absent.
    var voiceSendSilenceSeconds: Double? = {
        guard let s = UserDefaults.standard.string(forKey: PersistKey.voiceSendSilenceSeconds),
              !s.isEmpty else { return nil }
        return Double(s)
    }() {
        didSet {
            if let v = voiceSendSilenceSeconds {
                UserDefaults.standard.set(String(v), forKey: PersistKey.voiceSendSilenceSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: PersistKey.voiceSendSilenceSeconds)
            }
        }
    }
    var dictationBackend: DictationBackend = UserDefaults.standard.string(forKey: PersistKey.dictationBackend)
        .flatMap(DictationBackend.init(rawValue:)) ?? .system {
        didSet {
            guard dictationBackend != oldValue else { return }
            UserDefaults.standard.set(dictationBackend.rawValue, forKey: PersistKey.dictationBackend)
            // The other engine may be mid-recording; it is no longer
            // reachable through `dictation`.
            cancelSilenceTimer()
            engine(for: oldValue).cancel()
        }
    }
    var dictationMode: DictationMode = UserDefaults.standard.string(forKey: PersistKey.dictationMode)
        .flatMap(DictationMode.init(rawValue:)) ?? .toggle {
        didSet {
            UserDefaults.standard.set(dictationMode.rawValue, forKey: PersistKey.dictationMode)
            configurePushToTalk()
        }
    }
    var pushToTalkKey: PushToTalkKey = UserDefaults.standard.string(forKey: PersistKey.pushToTalkKey)
        .flatMap(PushToTalkKey.init(rawValue:)) ?? .rightOption {
        didSet {
            UserDefaults.standard.set(pushToTalkKey.rawValue, forKey: PersistKey.pushToTalkKey)
            configurePushToTalk()
        }
    }
    /// Composer text before a push-to-talk hold, restored on a chord.
    private var pushToTalkBaseline: String?

    /// The engine behind the mic button, push-to-talk, and voice loop.
    var dictation: any DictationEngine { engine(for: dictationBackend) }

    private func engine(for backend: DictationBackend) -> any DictationEngine {
        switch backend {
        case .system: return speechRecognizer
        case .whisper: return whisperDictation
        }
    }

    /// Pending silence-timeout submit. Armed on each partial transcript;
    /// fires `send()` if it survives `voiceSendSilenceSeconds` of no updates.
    private var silenceTimer: Task<Void, Never>?

    var generationTask: Task<Void, Never>? = nil
    var loadTask: Task<Void, Never>? = nil

    /// Storage-owning dependencies are injectable so the view model can
    /// be constructed against temp directories under test. Every default
    /// reproduces production behaviour exactly, and the single
    /// production call site (`InferApp.swift:11`) needs no change.
    ///
    /// Without this, merely constructing a `ChatViewModel` in a test
    /// would read and write the user's real conversation vault, vector
    /// store, wiki directory, and on-disk log — `init` calls
    /// `bootstrapAgents()`, `refreshWorkspaces()` and
    /// `logRAGIndexHealth()`, so the damage would happen before the
    /// first assertion ran. Same reasoning that made `VaultStore` take
    /// an explicit URL: a component is testable exactly when its
    /// storage locations are parameters.
    ///
    /// Not yet injectable: the runner (`activeChatRunner` is computed
    /// from the active backend) and the agents root (a static). Testing
    /// the generation path needs the former.
    init(
        vectorStore: VectorStore = VectorStore(),
        vault: VaultStore = .shared,
        wiki: WikiStore = WikiStore(),
        logs: LogCenter = LogCenter(),
        runner: (any ChatRunner)? = nil
    ) {
        self.vectorStore = vectorStore
        self.vault = vault
        self.wiki = wiki
        self.logs = logs
        self.runnerOverride = runner
        let whisperModels = WhisperModelManager()
        self.whisperModels = whisperModels
        self.whisperDictation = WhisperDictation(models: whisperModels)
        // Build the agent controller with a warning sink that routes
        // hook failures into the Console. Keeps a strong ref to the
        // log center via `[weak logs]` — `logs` outlives the
        // controller, so a hook that fires after VM teardown still
        // has a place to log (not that it should happen).
        let logSink = self.logs
        self.agentController = AgentController(
            warn: { [weak logSink] source, message, payload in
                logSink?.logFromBackground(
                    .warning,
                    source: source,
                    message: message,
                    payload: payload
                )
            }
        )
        // Wire TTS completion to auto-arm the mic when in voice-loop mode.
        // onFinish fires only on natural completion — a user-initiated Stop
        // (didCancel) skips the callback so the loop doesn't resume over an
        // interrupt.
        speechSynthesizer.onFinish = { [weak self] in
            guard let self else { return }
            self.bargeInMonitor.stop()
            if self.continuousVoice {
                self.startDictation()
            }
        }
        // Any termination path (user Stop, barge-in's own synth.stop, etc.)
        // tears down the barge-in monitor without auto-arming dictation.
        // Barge-in fires startDictation itself before calling synth.stop, so
        // by the time this runs the recognizer is already being brought up.
        speechSynthesizer.onCancel = { [weak self] in
            self?.bargeInMonitor.stop()
        }
        bootstrapAgents()
        refreshWorkspaces()
        logRAGIndexHealth()
    }

    /// Speak the assistant's completed reply and, in voice-loop mode, arm
    /// the barge-in monitor so the user can interrupt by speaking over it.
    /// Called from the Generation stream on successful completion.
    func speakAssistantReply(_ text: String) {
        speechSynthesizer.speak(
            text,
            voiceIdentifier: ttsVoiceId.isEmpty ? nil : ttsVoiceId
        )
        if continuousVoice, bargeInEnabled {
            bargeInMonitor.start { [weak self] in
                guard let self else { return }
                // Order matters: arm the recognizer first so the user's
                // interrupting audio continues into dictation without a gap.
                // `synth.stop` then fires `onCancel` which tears down the
                // monitor (already stopped from its single-shot fire).
                self.startDictation()
                self.speechSynthesizer.stop()
            }
        }
    }

    /// Begin (or resume) on-device dictation feeding the composer. Factored
    /// so the mic button and the voice-loop auto-arm share one path.
    /// Trigger-phrase detection auto-submits; so does a silence timeout if
    /// `voiceSendSilenceSeconds` is set. Otherwise partial transcripts
    /// overwrite `input` each update.
    func startDictation() {
        let dictation = self.dictation
        guard !dictation.isRecording, !dictation.isStarting else { return }
        cancelSilenceTimer()
        dictation.start(baseline: input) { [weak self] text in
            guard let self else { return }
            if let stripped = Self.stripTrailingTrigger(text, phrase: self.voiceSendPhrase) {
                self.cancelSilenceTimer()
                self.pushToTalkBaseline = nil
                self.input = stripped
                dictation.cancel()
                if self.modelLoaded, !stripped.isEmpty { self.send() }
            } else {
                self.input = text
                self.armSilenceTimer()
            }
        }
    }

    /// Reset the silence-timeout countdown. Called on every partial update
    /// during dictation: as long as new text keeps arriving, the timer
    /// stays armed. When the recognizer goes quiet (user stopped speaking),
    /// no new updates arrive, the timer fires, and the turn is submitted.
    private func armSilenceTimer() {
        silenceTimer?.cancel()
        guard let seconds = voiceSendSilenceSeconds, seconds > 0 else { return }
        silenceTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.silenceTimer = nil
                let text = self.input.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, self.modelLoaded, self.dictation.isRecording else { return }
                self.pushToTalkBaseline = nil
                self.dictation.cancel()
                self.send()
            }
        }
    }

    private func cancelSilenceTimer() {
        silenceTimer?.cancel()
        silenceTimer = nil
    }

    /// Toggle dictation the way the mic button does — the existing inline
    /// logic in `ChatComposer`'s `micButton` is now in one place.
    func toggleDictation() {
        if dictation.isRecording {
            cancelSilenceTimer()
            dictation.stop()
        } else {
            startDictation()
        }
    }

    /// Install or remove the push-to-talk key monitor to match settings.
    /// Called from the window's `onAppear` rather than `init`, so a VM
    /// built under test never installs an `NSEvent` monitor.
    func configurePushToTalk() {
        if dictationMode == .pushToTalk {
            pushToTalkMonitor.install(key: pushToTalkKey) { [weak self] action in
                self?.handlePushToTalk(action)
            }
        } else {
            pushToTalkMonitor.uninstall()
        }
    }

    func handlePushToTalk(_ action: PushToTalkGesture.Action) {
        switch action {
        case .begin:
            guard !dictation.isRecording, !dictation.isStarting else { return }
            pushToTalkBaseline = input
            startDictation()
        case .chord:
            // The modifier was part of a shortcut or a typed character.
            guard let baseline = pushToTalkBaseline else { return }
            pushToTalkBaseline = nil
            cancelSilenceTimer()
            dictation.cancel()
            input = baseline
        case .end:
            // Nil when a trigger phrase or the silence timer already sent.
            guard let baseline = pushToTalkBaseline else { return }
            pushToTalkBaseline = nil
            cancelSilenceTimer()
            let dictation = self.dictation
            Task { [weak self] in
                await dictation.stopAndFinalize()
                guard let self else { return }
                // Unchanged input means nothing was transcribed; do not
                // send a draft the user typed before the hold.
                let text = self.input.trimmingCharacters(in: .whitespacesAndNewlines)
                guard self.modelLoaded, !text.isEmpty, self.input != baseline else { return }
                self.send()
            }
        }
    }

    /// Enable or disable voice-loop mode, handling cross-coupling: turning
    /// the loop on force-enables TTS and arms the mic immediately (the loop
    /// needs a starting point). Turning it off is a soft disable — in-flight
    /// dictation or TTS continue.
    func setContinuousVoice(_ on: Bool) {
        continuousVoice = on
        if on {
            ttsEnabled = true
            startDictation()
        }
    }

    /// Called from the TTS toggle in the sidebar. Disabling TTS while the
    /// voice loop is on would break it (no `didFinish` callback to trigger
    /// auto-arm) — clear the loop flag so the UI stays coherent.
    func setTTSEnabled(_ on: Bool) {
        ttsEnabled = on
        if !on {
            continuousVoice = false
            speechSynthesizer.stop()
        }
    }

    /// Clear the transcript, cancel any in-flight generation, and reset both
    /// backends' conversation state. Model stays loaded; settings untouched.
    func reset() {
        // Capture the in-flight turn before `stop()` nils it out. That turn is
        // suspended at an `await` inside the stream loop while holding indices
        // (`assistantIndex`) into `messages`; clearing the array now would make
        // those indices dangle and crash when the turn resumes its post-stream
        // finalization. So cancel first, then clear transcript + counters only
        // once the turn has fully unwound (it sets `isGenerating = false` at
        // the tail of its task). When idle, `inflight` is nil and this runs on
        // the next hop.
        let inflight = generationTask
        stop()
        let runner = self.activeChatRunner
        Task { @MainActor in
            await inflight?.value
            self.messages.removeAll()
            self.generationTokenCount = 0
            self.netTokenCount = 0
            self.generationStart = nil
            self.generationEnd = nil
            self.currentConversationId = nil
            self.pendingImageURL = nil
            await runner.resetConversation()
            self.refreshTokenUsage()
        }
    }

    /// Stable identifier string used as the vault's `model_id` column.
    func vaultModelId() -> String {
        currentModelId ?? ""
    }

    /// The chat runner for the currently-active backend, surfaced as the
    /// shared `ChatRunner` protocol so call sites that previously had a
    /// three-way `switch backend` over `setHistory` / `requestStop` /
    /// `resetConversation` collapse to one line. The concrete `llama` /
    /// `mlx` / `cloud` properties stay live for the parts of the chat-VM
    /// that need backend-specific entry points (load, configure,
    /// updateSettings, sampling, multimodal `sendUserMessage`).
    /// Test-only substitute for the backend-selected runner. Nil in
    /// production, where `activeChatRunner` resolves from `backend` as
    /// it always has.
    ///
    /// This exists because the generation path — `send()`, the stream
    /// loop, segment dispatch, KV compaction — is the most concurrency-
    /// dense code in the app and was untestable for want of a seam, not
    /// for any structural reason. `MockChatRunner` already models this
    /// protocol for `InferAppCore` and `InferSession`; it simply had no
    /// way in here.
    let runnerOverride: (any ChatRunner)?

    /// Runner for an explicitly-named backend. `send()` captures
    /// `backend` once at the top of a turn and must keep using that
    /// snapshot even if the user flips the picker mid-generation, so it
    /// calls this rather than `activeChatRunner` (which reads live
    /// state).
    func chatRunner(for backend: Backend) -> any ChatRunner {
        if let runnerOverride { return runnerOverride }
        switch backend {
        case .llama: return llama
        case .mlx: return mlx
        case .cloud: return cloud
        }
    }

    var activeChatRunner: any ChatRunner {
        chatRunner(for: backend)
    }
}
