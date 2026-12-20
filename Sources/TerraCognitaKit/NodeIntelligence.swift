import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// On-device Apple Intelligence integration for Terra Cognita.
///
/// Built around Apple's Foundation Models framework (iOS 26/27 & macOS 26/27),
/// running 100% on-device via `SystemLanguageModel`:
///   • **Permissive content-transformation guardrails** for user-authored
///     notes, memoirs, and historical/creative atlases.
///   • **Task-tuned adapters**: `.contentTagging` for rapid era & concept
///     classification, `.general` for synthesis and conversation.
///   • **Live on-device tool calling** (`AtlasIntelligenceTools`): the
///     model can search the full atlas (via on-device `NLEmbedding` +
///     lexical ranking), inspect graph neighbors, and read related note
///     bodies on demand — even across 15,000+ node graphs.
///   • **Real-time streaming** (`streamResponse`) for Summarize, Explain
///     Connection, and Ask Follow-up so answers appear word-by-word.
///   • **Proactive session prewarming** (`prewarm(promptPrefix:)`) so
///     Apple's Neural Engine loads weights & prefix KV-cache before the
///     user taps an action.
///   • **iOS 27 / macOS 27 enhancements**: dynamic `contextSize`-aware
///     prompt budgets, `ContextOptions(reasoningLevel:)` per task,
///     modern `LanguageModelError` handling, and automatic on-device
///     transcript compaction on `contextSizeExceeded`.
@MainActor
final class NodeIntelligence: ObservableObject {

    struct Message: Identifiable, Equatable {
        enum Role { case user, assistant, system }
        let id = UUID()
        let role: Role
        var content: String
    }

    enum Activity: Equatable {
        case idle
        case running
        case failed(String)
        case unavailable(String)
    }

    @Published private(set) var messages: [Message] = []
    @Published private(set) var activity: Activity = .idle
    /// Pending proposals from the most-recent structured-generation call.
    @Published var proposals: [NodeProposal] = []
    /// Status text shown during multi-step Capture / Genesis flows.
    @Published var captureStatus: String = ""

    /// True only when the on-device Apple Intelligence model is ready.
    var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    var availabilityNote: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return nil
            case .unavailable(.deviceNotEligible):
                return "This device doesn't support Apple Intelligence."
            case .unavailable(.appleIntelligenceNotEnabled):
                return "Turn on Apple Intelligence in Settings to enable on-device AI."
            case .unavailable(.modelNotReady):
                return "The on-device Apple Intelligence model is still downloading."
            case .unavailable(_):
                return "On-device Apple Intelligence is unavailable right now."
            }
        }
        return "Requires macOS 26 or iOS 26 with Apple Intelligence."
        #else
        return "Foundation Models framework is unavailable in this build."
        #endif
    }

    /// Reset the conversation, bind to a node with live on-device atlas
    /// tools, and proactively prewarm the Neural Engine prefix cache.
    func prepare(for node: Node,
                 graph: Graph = Graph(nodes: [:], edges: []),
                 config: AtlasConfig = .default) {
        cancel()
        messages.removeAll()
        proposals.removeAll()
        boundNodeID = node.id
        boundGraph = graph
        boundConfig = config
        boundContextPrompt = Self.contextPrompt(for: node, graph: graph)
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *), isAvailable {
            let newSession = Self.makeConversationalSession(graph: graph, config: config)
            newSession.prewarm(promptPrefix: Prompt(boundContextPrompt))
            session = newSession
        } else {
            session = nil
        }
        #else
        session = nil
        #endif
        activity = .idle
    }

    /// Prewarm the on-device model when opening Atlas Genesis Chat so
    /// the user's first message responds with minimal latency.
    func prewarmGenesis(config: AtlasConfig = .default) {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *), isAvailable, genesisSession == nil {
            let s = LanguageModelSession(
                model: Self.generalModel,
                instructions: Self.genesisInstructions(for: config)
            )
            s.prewarm()
            genesisSession = s
        }
        #endif
    }

    /// Remove a proposal after accept or reject.
    func dismissProposal(_ id: UUID) {
        proposals.removeAll { $0.id == id }
    }

    /// Run the on-device Capture flow against free-form text: extracts
    /// a constellation of new nodes + edges using semantically ranked
    /// atlas candidates, then optionally folds in Wikipedia summaries.
    func runCapture(text: String,
                    graph: Graph,
                    config: AtlasConfig = .default) async -> Constellation? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard isAvailable else {
            activity = .unavailable(availabilityNote ?? "Unavailable.")
            return nil
        }
        activity = .running
        captureStatus = "Extracting structure on device…"
        defer {
            captureStatus = ""
            activity = .idle
        }
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            do {
                var constellation = try await Self.extractConstellation(
                    text: trimmed,
                    graph: graph,
                    config: config
                )
                captureStatus = "Checking for reference context…"
                await Self.enrich(constellation: &constellation, graph: graph, config: config)
                return constellation
            } catch {
                activity = .failed(Self.userFacingError(error, fallback: "Model declined to extract — try a different framing."))
                return nil
            }
        }
        #endif
        activity = .unavailable(availabilityNote ?? "Unavailable.")
        return nil
    }

    /// Phase B of Atlas Genesis — one turn in the persistent on-device
    /// session. Automatically recovers from context-window overflow by
    /// rolling into a fresh session carrying the working constellation.
    func runGenesisExtend(
        text: String,
        current: Constellation,
        config: AtlasConfig = .default
    ) async -> (added: [Constellation.NewNode], summary: String)? {
        guard isAvailable else {
            activity = .unavailable(availabilityNote ?? "Unavailable.")
            return nil
        }
        activity = .running
        captureStatus = "Thinking on device…"
        defer {
            captureStatus = ""
            activity = .idle
        }
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            let existing = genesisSession
            do {
                var (result, usedSession) = try await Self.extendGenesis(
                    text: text,
                    current: current,
                    config: config,
                    existingSession: existing
                )
                genesisSession = usedSession
                captureStatus = "Enriching references…"
                await Self.foldWikipediaSummaries(into: &result.added)
                return result
            } catch {
                if Self.isContextWindowExceeded(error) {
                    // Transparently compact into a fresh on-device session
                    // seeded with the current constellation and retry once.
                    genesisSession = nil
                    do {
                        var (result, freshSession) = try await Self.extendGenesis(
                            text: text,
                            current: current,
                            config: config,
                            existingSession: nil
                        )
                        genesisSession = freshSession
                        captureStatus = "Enriching references…"
                        await Self.foldWikipediaSummaries(into: &result.added)
                        return result
                    } catch {
                        activity = .failed(Self.userFacingError(error, fallback: "Couldn't extend constellation — try a shorter prompt."))
                        return nil
                    }
                }
                activity = .failed(Self.userFacingError(error, fallback: "Model declined — try rephrasing."))
                return nil
            }
        }
        #endif
        activity = .unavailable(availabilityNote ?? "Unavailable.")
        return nil
    }

    /// Drop the persistent genesis session so the next turn starts clean.
    func resetGenesisSession() {
        genesisSession = nil
    }

    /// Phase C of Atlas Genesis — deepen a node in the working
    /// constellation on device.
    func runDeepen(
        node: Constellation.NewNode,
        context: Constellation,
        config: AtlasConfig = .default
    ) async -> (refinedBody: String, children: [Constellation.NewNode])? {
        guard isAvailable else {
            activity = .unavailable(availabilityNote ?? "Unavailable.")
            return nil
        }
        activity = .running
        captureStatus = "Deepening \(node.label) on device…"
        defer {
            captureStatus = ""
            activity = .idle
        }
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            do {
                var result = try await Self.extractDeepened(
                    node: node,
                    context: context,
                    config: config
                )
                captureStatus = "Enriching references…"
                await Self.foldWikipediaSummaries(into: &result.children)
                return result
            } catch {
                activity = .failed(Self.userFacingError(error, fallback: "Model declined to deepen — try a different node."))
                return nil
            }
        }
        #endif
        activity = .unavailable(availabilityNote ?? "Unavailable.")
        return nil
    }

    /// Run the Augment flow against an existing node on device.
    func runAugment(node: Node,
                    newText: String,
                    graph: Graph,
                    config: AtlasConfig = .default) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        ensureBound(node, graph: graph, config: config)
        cancel()
        proposals.removeAll()
        guard !trimmed.isEmpty else { return }
        guard isAvailable else {
            activity = .unavailable(availabilityNote ?? "Unavailable.")
            return
        }
        activity = .running
        currentTask = Task { [weak self] in
            await self?.performAugment(node: node, newText: trimmed, graph: graph, config: config)
        }
    }

    private func performAugment(node: Node,
                                newText: String,
                                graph: Graph,
                                config: AtlasConfig) async {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            do {
                let results: [NodeProposal] = try await Self.augmentProposals(
                    node: node,
                    newText: newText,
                    graph: graph,
                    config: config
                )
                if Task.isCancelled { return }
                proposals = results
                activity = .idle
            } catch {
                if Task.isCancelled { return }
                activity = .failed(Self.userFacingError(error, fallback: "Model declined to augment — try a different framing."))
            }
            return
        }
        #endif
        activity = .unavailable(availabilityNote ?? "Unavailable.")
    }

    /// Stream a concise node summary as a fresh-conversation turn.
    func summarize(node: Node,
                   graph: Graph = Graph(nodes: [:], edges: []),
                   config: AtlasConfig = .default) {
        ensureBound(node, graph: graph, config: config)
        let prompt = "Summarize this note in three or four sentences. Stay grounded in the note and its atlas context."
        send(userPrompt: prompt)
    }

    /// Stream an explanation of how the bound node relates to a neighbor.
    func explainRelationship(to other: Node,
                             relationshipType: String?,
                             currentNode: Node,
                             graph: Graph = Graph(nodes: [:], edges: []),
                             config: AtlasConfig = .default) {
        ensureBound(currentNode, graph: graph, config: config)
        let neighborSection = """

        --- Note: "\(other.label)" ---
        \(Self.trimmedBody(other.resolvedMarkdownContent() ?? "", budgetChars: 1800))
        """
        let prompt = """
        Using the note above and the note below, explain in two or three sentences \
        how "\(currentNode.label)" connects to "\(other.label)"\
        \(relationshipType.map { " (relationship type: \($0))" } ?? ""). \
        If the connection isn't clear, say so plainly rather than guessing.
        \(neighborSection)
        """
        send(userPrompt: prompt)
    }

    /// Send a free-form follow-up question. The tool-equipped session
    /// streams the response live and can search/read other atlas notes.
    func ask(_ question: String,
             currentNode: Node,
             graph: Graph = Graph(nodes: [:], edges: []),
             config: AtlasConfig = .default) {
        ensureBound(currentNode, graph: graph, config: config)
        send(userPrompt: question)
    }

    func cancel() {
        currentTask?.cancel()
        currentTask = nil
        activity = .idle
    }

    // MARK: - Internals

    private var session: Any?
    private var genesisSession: Any?
    private var currentTask: Task<Void, Never>?
    private var boundNodeID: String?
    private var boundGraph: Graph = Graph(nodes: [:], edges: [])
    private var boundConfig: AtlasConfig = .default
    private var boundContextPrompt: String = ""

    private func ensureBound(_ node: Node, graph: Graph, config: AtlasConfig) {
        if boundNodeID != node.id || (boundGraph.nodes.isEmpty && !graph.nodes.isEmpty) {
            prepare(for: node, graph: graph, config: config)
        }
    }

    private func send(userPrompt: String) {
        guard isAvailable else {
            activity = .unavailable(availabilityNote ?? "Unavailable.")
            return
        }
        cancel()

        let isFirstTurn = messages.isEmpty
        let fullPrompt = isFirstTurn
            ? boundContextPrompt + "\n\nQuestion: " + userPrompt
            : userPrompt

        messages.append(Message(role: .user, content: userPrompt))
        activity = .running

        currentTask = Task { [weak self] in
            await self?.performStreaming(prompt: fullPrompt, originalUserPrompt: userPrompt)
        }
    }

    private func performStreaming(prompt: String, originalUserPrompt: String) async {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            guard let activeSession = session as? LanguageModelSession else {
                activity = .failed("No active session.")
                return
            }

            // Insert a live assistant message bubble that updates token-by-token.
            let assistantMessage = Message(role: .assistant, content: "")
            let assistantID = assistantMessage.id
            messages.append(assistantMessage)

            func setAssistantContent(_ text: String) {
                if let idx = messages.firstIndex(where: { $0.id == assistantID }) {
                    messages[idx].content = text
                }
            }

            func removeEmptyPlaceholder() {
                if let idx = messages.firstIndex(where: { $0.id == assistantID }),
                   messages[idx].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messages.remove(at: idx)
                }
            }

            do {
                try await stream(prompt: prompt, on: activeSession) { partial in
                    setAssistantContent(partial)
                }
                if Task.isCancelled { return }
                activity = .idle
            } catch {
                if Task.isCancelled { return }
                if Self.isContextWindowExceeded(error) {
                    // Automatic on-device context compaction: create a fresh
                    // session carrying the bound node context + condensed tail,
                    // then stream the user's question cleanly.
                    let compacted = Self.makeConversationalSession(graph: boundGraph, config: boundConfig)
                    session = compacted
                    let retryPrompt = boundContextPrompt + "\n\nQuestion: " + originalUserPrompt
                    do {
                        try await stream(prompt: retryPrompt, on: compacted) { partial in
                            setAssistantContent(partial)
                        }
                        if Task.isCancelled { return }
                        activity = .idle
                        return
                    } catch {
                        if Task.isCancelled { return }
                        removeEmptyPlaceholder()
                        activity = .failed(Self.userFacingError(error, fallback: "Couldn't complete response."))
                        return
                    }
                }
                removeEmptyPlaceholder()
                activity = .failed(Self.userFacingError(error, fallback: "Model declined to respond — try rephrasing."))
            }
            return
        }
        #endif
        activity = .unavailable(availabilityNote ?? "Unavailable.")
    }

    #if canImport(FoundationModels)
    @available(macOS 26, iOS 26, visionOS 26, *)
    private func stream(prompt: String,
                        on activeSession: LanguageModelSession,
                        onPartial: (String) -> Void) async throws {
        if #available(macOS 27, iOS 27, visionOS 27, *) {
            let options = Self.makeContextOptions(
                for: Self.generalModel,
                includeSchema: nil,
                reasoning: .light
            )
            let stream = activeSession.streamResponse(
                to: prompt,
                contextOptions: options
            )
            for try await snapshot in stream {
                if Task.isCancelled { return }
                onPartial(snapshot.content)
            }
        } else {
            let stream = activeSession.streamResponse(to: prompt)
            for try await snapshot in stream {
                if Task.isCancelled { return }
                onPartial(snapshot.content)
            }
        }
    }
    #endif

    // MARK: - Structured proposals (the operations row)

    enum Operation: String, CaseIterable, Identifiable {
        case findLinks       = "Find links in current graph"
        case suggestConnect  = "Suggest connections"
        case suggestEra      = "Suggest era"
        case findWorks       = "Find and link public works"
        case extractConcepts = "Extract key concepts"
        case rewriteConcise  = "Rewrite — concise"
        case rewriteExpanded = "Rewrite — expanded"
        case rewriteFormal   = "Rewrite — formal"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .findLinks:       return "link"
            case .suggestConnect:  return "point.3.connected.trianglepath.dotted"
            case .suggestEra:      return "calendar.badge.clock"
            case .findWorks:       return "books.vertical"
            case .extractConcepts: return "lightbulb.max"
            case .rewriteConcise:  return "text.alignleft"
            case .rewriteExpanded: return "text.append"
            case .rewriteFormal:   return "text.justify"
            }
        }
    }

    func runOperation(_ op: Operation,
                      node: Node,
                      graph: Graph,
                      config: AtlasConfig = .default) {
        ensureBound(node, graph: graph, config: config)
        cancel()
        proposals.removeAll()
        guard isAvailable else {
            activity = .unavailable(availabilityNote ?? "Unavailable.")
            return
        }
        activity = .running
        currentTask = Task { [weak self] in
            await self?.performOperation(op, node: node, graph: graph, config: config)
        }
    }

    private func performOperation(_ op: Operation,
                                  node: Node,
                                  graph: Graph,
                                  config: AtlasConfig) async {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            do {
                let results: [NodeProposal] = try await Self.proposals(
                    for: op,
                    node: node,
                    graph: graph,
                    config: config
                )
                if Task.isCancelled { return }
                proposals = results
                activity = .idle
            } catch {
                if Task.isCancelled { return }
                activity = .failed(Self.userFacingError(error, fallback: "Model declined to respond — try rephrasing or a different operation."))
            }
            return
        }
        #endif
        activity = .unavailable(availabilityNote ?? "Unavailable.")
    }

    // MARK: - Dynamic ontology & prompt scaffolding

    private static func baseInstructions(for config: AtlasConfig) -> String {
        let typeNames = config.types.map(\.name).joined(separator: ", ")
        let modeNote = config.mode.displayName
        return """
        You are an on-device research assistant helping a person explore their \
        personal knowledge atlas (mode: \(modeNote); node types: \(typeNames)). \
        Stay strictly grounded in the notes and tool results from this atlas. \
        Keep conversational answers concise (one short paragraph by default). \
        When asked about other nodes or connections, use your atlas tools to \
        search and read notes rather than guessing.
        """
    }

    private static func structuredInstructions(for config: AtlasConfig) -> String {
        let typeNames = config.types.map(\.name).joined(separator: ", ")
        let modeNote = config.mode.displayName
        return """
        You help maintain a personal knowledge atlas (mode: \(modeNote); \
        node types: \(typeNames)). Stay strictly grounded in the provided notes \
        and existing node list. Never invent facts, speculate, or append \
        summary/conclusion paragraphs. Preserve every [[wikilink]] verbatim and \
        follow the output schema precisely.
        """
    }

    /// Focused copy-editor instructions for note rewrites so the on-device
    /// model edits prose faithfully without adding editorialized conclusions.
    static let rewriteInstructions = """
    You are a precise, faithful copy editor for personal markdown notes. \
    Edit ONLY the wording and phrasing of the provided note according to \
    the requested style. Strict rules:
    1. Keep every fact, name, date, and [[wikilink]] from the original text.
    2. NEVER invent new facts, claims, interpretations, or themes.
    3. NEVER append a concluding sentence, summary takeaway, or moralizing wrap-up \
       (no "In summary", "Ultimately", "Overall", or "This highlights...").
    4. End the note where the original note's content ends.
    """

    private static func genesisInstructions(for config: AtlasConfig) -> String {
        let typeNames = config.types.map(\.name).joined(separator: ", ")
        let eraNames = config.eras.map(\.name).joined(separator: ", ")
        return """
        You help design structured knowledge atlases for Terra Cognita. \
        Available node types: \(typeNames). \
        Available eras: \(eraNames.isEmpty ? "none" : eraNames). \
        Be specific, thoughtful, and concise. Avoid generic filler.
        """
    }

    private static func eraPromptClause(for config: AtlasConfig) -> String {
        let names = config.eras.map(\.name)
        guard !names.isEmpty else {
            return "Leave era empty (this atlas defines no era taxonomy)."
        }
        return "Allowed era values: \(names.joined(separator: ", "))."
    }

    private static func typePromptClause(for config: AtlasConfig) -> String {
        let names = config.types.map(\.name)
        guard !names.isEmpty else { return "concept, person, institution, event, work" }
        return names.joined(separator: ", ")
    }

    static func contextPrompt(for node: Node, graph: Graph) -> String {
        let kind = node.attributes["type"] ?? node.attributes["folder"] ?? "entry"
        let era = node.era.map { " | Era: \($0)" } ?? ""
        let directNeighbors = graph.edges
            .filter { $0.sourceID == node.id || $0.targetID == node.id }
            .prefix(12)
            .compactMap { edge -> String? in
                let otherID = edge.sourceID == node.id ? edge.targetID : edge.sourceID
                return graph.nodes[otherID]?.label
            }
        let neighborLine = directNeighbors.isEmpty
            ? ""
            : "\nConnected nodes: \(directNeighbors.joined(separator: ", "))"

        return """
        Active \(kind) note: "\(node.label)"\(era)\(neighborLine)

        \(trimmedBody(node.resolvedMarkdownContent() ?? "", budgetChars: dynamicBodyCharBudget()))
        """
    }

    /// Adapt body character budget to the live on-device model's
    /// context window on iOS 27 / macOS 27+ (conservative ~3500 chars
    /// fallback on OS 26), leaving ample room for candidates, schemas,
    /// and generated output.
    private static func dynamicBodyCharBudget() -> Int {
        #if canImport(FoundationModels)
        if #available(macOS 27, iOS 27, visionOS 27, *) {
            let tokens = SystemLanguageModel.default.contextSize
            if tokens > 0 {
                return max(3000, min(6000, Int(Double(tokens) * 0.22 * 3.5)))
            }
        }
        #endif
        return 3500
    }

    static func trimmedBody(_ raw: String, budgetChars: Int = 3500) -> String {
        var body = raw
        if body.hasPrefix("---"), body.count > 3 {
            if let end = body.range(of: "\n---",
                                    options: [],
                                    range: body.index(body.startIndex, offsetBy: 3)..<body.endIndex) {
                body = String(body[end.upperBound...])
            }
        }
        if body.count > budgetChars {
            body = String(body.prefix(budgetChars)) + "\n…"
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - FoundationModels structured generation & on-device engine

#if canImport(FoundationModels)
@available(macOS 26, iOS 26, visionOS 26, *)
extension NodeIntelligence {

    /// Primary on-device model configured with Apple's
    /// `.permissiveContentTransformations` guardrails so user-authored
    /// notes (memoirs, history, films, literature) transform reliably
    /// without false-positive refusals.
    fileprivate static var generalModel: SystemLanguageModel {
        SystemLanguageModel(useCase: .general,
                            guardrails: .permissiveContentTransformations)
    }

    fileprivate static func makeConversationalSession(
        graph: Graph,
        config: AtlasConfig
    ) -> LanguageModelSession {
        LanguageModelSession(
            model: generalModel,
            tools: AtlasIntelligenceTools.makeTools(for: graph),
            instructions: baseInstructions(for: config)
        )
    }

    /// Build `ContextOptions` on OS 27+, setting `reasoningLevel` ONLY
    /// when the selected on-device model actually advertises `.reasoning`
    /// in `model.capabilities` (avoiding `unsupportedCapability` errors).
    enum ReasoningDepth { case light, moderate }

    @available(macOS 27, iOS 27, visionOS 27, *)
    static func makeContextOptions(
        for model: SystemLanguageModel,
        includeSchema: Bool?,
        reasoning: ReasoningDepth?
    ) -> ContextOptions {
        let level: ContextOptions.ReasoningLevel? = {
            guard let reasoning, model.capabilities.contains(.reasoning) else { return nil }
            return (reasoning == .moderate) ? .moderate : .light
        }()
        return ContextOptions(includeSchemaInPrompt: includeSchema,
                              reasoningLevel: level)
    }

    private static func generate<T: Generable>(
        _ type: T.Type,
        prompt: String,
        on session: LanguageModelSession,
        model: SystemLanguageModel = generalModel,
        reasoning: ReasoningDepth = .light,
        temperature: Double = 0.2
    ) async throws -> T {
        let genOptions = GenerationOptions(temperature: temperature)
        if #available(macOS 27, iOS 27, visionOS 27, *) {
            let options = makeContextOptions(for: model,
                                             includeSchema: true,
                                             reasoning: reasoning)
            let response = try await session.respond(
                to: prompt,
                generating: type,
                options: genOptions,
                contextOptions: options
            )
            return response.content
        } else {
            let response = try await session.respond(
                to: prompt,
                generating: type,
                options: genOptions
            )
            return response.content
        }
    }

    /// Unified error check for context-window overflow across OS 26 and OS 27+.
    fileprivate static func isContextWindowExceeded(_ error: Error) -> Bool {
        if #available(macOS 27, iOS 27, visionOS 27, *) {
            if case LanguageModelError.contextSizeExceeded = error {
                return true
            }
        }
        if let localized = (error as? LocalizedError)?.errorDescription?.lowercased(),
           localized.contains("context") && (localized.contains("size") || localized.contains("window")) {
            return true
        }
        return false
    }

    /// Friendly error message mapper using modern `LanguageModelError` on OS 27+.
    fileprivate static func userFacingError(_ error: Error, fallback: String) -> String {
        if #available(macOS 27, iOS 27, visionOS 27, *) {
            if let lmError = error as? LanguageModelError {
                switch lmError {
                case .refusal, .guardrailViolation:
                    return fallback
                case .contextSizeExceeded:
                    return "This note or conversation exceeded the on-device context limit. Try a shorter prompt."
                case .rateLimited:
                    return "On-device model is momentarily busy — try again in a second."
                case .timeout:
                    return "On-device generation timed out — try a shorter request."
                case .unsupportedLanguageOrLocale:
                    return "This language isn't supported by the on-device model yet."
                default:
                    return lmError.localizedDescription
                }
            }
        }
        return error.localizedDescription
    }

    // ---- Generable schemas ----

    @Generable
    struct GenLink {
        @Guide(description: "Existing node label to link to (must be one of the provided labels)")
        let target: String
        @Guide(description: "Optional Dataview relationship type (e.g. influenced-by, worked-at). Omit if none.")
        let relationshipType: String?
        @Guide(description: "Short reason this link makes sense (one sentence)")
        let reason: String
    }

    @Generable
    struct GenLinkBatch {
        @Guide(description: "Up to six proposed links", .count(0...6))
        let proposals: [GenLink]
    }

    @Generable
    struct GenNewNode {
        @Guide(description: "Label for the new node")
        let label: String
        @Guide(description: "Optional Dataview relationship from the current note (e.g. directed, wrote, influenced-by)")
        let relationshipType: String?
        @Guide(description: "One-sentence reason this should be its own node")
        let reason: String
    }

    @Generable
    struct GenNewNodeBatch {
        @Guide(description: "Up to six proposed new nodes", .count(0...6))
        let proposals: [GenNewNode]
    }

    @Generable
    struct GenEra {
        @Guide(description: "Exactly one era name from the atlas's allowed era list")
        let era: String
        @Guide(description: "Short justification grounded in the note body")
        let reason: String
    }

    @Generable
    struct GenRewrite {
        @Guide(description: "The edited markdown note body only. Preserve every [[wikilink]] verbatim. Do NOT add a concluding or summary sentence at the end.")
        let body: String
        @Guide(description: "One brief phrase describing the edits made (e.g. 'Tightened wording and removed repetition')")
        let reason: String
    }

    @Generable
    struct GenCaptureNode {
        @Guide(description: "The node's label (concise — what you'd write on a card)")
        let label: String
        @Guide(description: "One of the atlas's allowed node types")
        let type: String
        @Guide(description: "Optional era from the atlas's allowed era list. Omit if unknown.")
        let era: String?
        @Guide(description: "Short body (1-3 sentences) synthesizing what the input says about this node")
        let body: String
        @Guide(description: "Labels of OTHER new nodes in this batch this node connects to", .count(0...6))
        let linksToNew: [String]
        @Guide(description: "Labels of EXISTING graph nodes this node connects to (must come from the provided list)", .count(0...6))
        let linksToExisting: [String]
    }

    @Generable
    struct GenConstellation {
        @Guide(description: "Up to 8 new nodes extracted from the input text", .count(0...8))
        let nodes: [GenCaptureNode]
    }

    @Generable
    struct GenLinkOnly {
        @Guide(description: "Target node label (must appear in the provided existing-labels list)")
        let target: String
        @Guide(description: "Optional Dataview relationship type")
        let relationshipType: String?
    }

    @Generable
    struct GenLinkOnlyBatch {
        @Guide(description: "Up to four additional links", .count(0...4))
        let proposals: [GenLinkOnly]
    }

    @Generable
    struct GenAugmentLinkedNode {
        @Guide(description: "Label for the new node mentioned in the user's added text")
        let label: String
        @Guide(description: "One of the atlas's allowed node types")
        let type: String
        @Guide(description: "Optional Dataview relationship type from the current note (e.g. directed, influenced-by). Omit if none.")
        let relationshipType: String?
    }

    @Generable
    struct GenAugmentResult {
        @Guide(description: "The merged markdown note body incorporating the user's new text into the existing note. Preserve every existing [[wikilink]] verbatim. Do NOT invent facts or add a concluding/summary paragraph.")
        let mergedBody: String
        @Guide(description: "One brief phrase describing how the new text was integrated")
        let bodyReason: String
        @Guide(description: "Up to four wikilinks to EXISTING graph nodes implied by the merged text. Only use labels from the provided list.", .count(0...4))
        let newLinks: [GenLinkOnly]
        @Guide(description: "Up to three NEW nodes to create that are mentioned in the user's added text and don't already exist", .count(0...3))
        let newLinkedNodes: [GenAugmentLinkedNode]
        @Guide(description: "Optional era from the atlas's allowed era list if the merged text implies a period not yet set. Omit to leave unchanged.")
        let suggestedEra: String?
        @Guide(description: "Reason for the era suggestion (if any).")
        let eraReason: String?
    }

    @Generable
    struct GenDeepenChild {
        @Guide(description: "Label for the child node — concise, what you'd write on a card")
        let label: String
        @Guide(description: "One of the atlas's allowed node types")
        let type: String
        @Guide(description: "Optional era from the atlas's allowed era list. Omit if unknown.")
        let era: String?
        @Guide(description: "Body for the child: 2-4 sentences synthesizing why this matters in relation to the parent. Be specific.")
        let body: String
        @Guide(description: "Dataview-style relationship type linking the PARENT to this child (e.g. 'created', 'influenced-by', 'worked-at', 'wrote', 'directed').")
        let relationshipType: String
        @Guide(description: "Labels of OTHER constellation nodes (not this one, not the parent) this child should also link to. Must come from the provided list.", .count(0...4))
        let linksToExisting: [String]
    }

    @Generable
    struct GenDeepenedNode {
        @Guide(description: "Refined body for the parent — 3 to 5 paragraphs synthesizing why the parent matters to this atlas. Build on the current body; preserve every existing [[wikilink]] verbatim.")
        let refinedBody: String
        @Guide(description: "Up to 8 child nodes that fill out the context around the parent", .count(0...8))
        let children: [GenDeepenChild]
    }

    @Generable
    struct GenGenesisExtension {
        @Guide(description: "New nodes to ADD to the working constellation in response to the user's latest message. Don't repeat anything already in the constellation. Up to 8.", .count(0...8))
        let nodesToAdd: [GenCaptureNode]
        @Guide(description: "One short sentence summarizing what you proposed and why. Speak directly to the user.")
        let summary: String
    }

    // ---- Capture orchestration ----

    fileprivate static func extractConstellation(text: String,
                                                 graph: Graph,
                                                 config: AtlasConfig) async throws -> Constellation {
        let session = LanguageModelSession(
            model: generalModel,
            instructions: structuredInstructions(for: config)
        )
        // Rank semantically relevant candidates across the ENTIRE atlas
        // on device instead of taking an arbitrary hash-order slice.
        let ranked = AtlasSemanticIndex.rankCandidates(for: text, in: graph, limit: 80)
        let candidates = ranked.map { node -> String in
            if let t = node.type { return "\(node.label) [\(t)]" }
            return node.label
        }
        let candidateList = candidates.joined(separator: "\n- ")

        let isFresh = candidates.isEmpty
        let externalLinkRule = isFresh
            ? "This is a fresh atlas with no existing nodes — leave `linksToExisting` empty for every node."
            : "ONLY use labels from the existing-labels list below for `linksToExisting`."
        let existingLabelsBlock = isFresh
            ? ""
            : "\n\nMost relevant existing graph labels:\n- \(candidateList)"

        let prompt = """
        Extract a graph of nodes from this captured note.
        Allowed node types: \(typePromptClause(for: config)).
        \(eraPromptClause(for: config))

        Be assertive: each distinct entity or idea in the text should be its own node.
        Each new node's `body` should synthesize (not merely quote) what the input says.

        For every new node, propose:
          • `linksToNew` — wikilinks to OTHER new nodes in this batch
          • `linksToExisting` — wikilinks to existing graph nodes that connect thematically.

        \(externalLinkRule)

        Captured note:
        \"\"\"
        \(text)
        \"\"\"\(existingLabelsBlock)
        """
        let content = try await generate(GenConstellation.self,
                                         prompt: prompt,
                                         on: session,
                                         reasoning: .moderate)

        let existingLookup: [String: String] = Dictionary(
            graph.nodes.values.map { ($0.label.lowercased(), $0.label) },
            uniquingKeysWith: { first, _ in first }
        )
        let newLabelSet = Set(content.nodes.map { $0.label.lowercased() })
        let constellationNodes: [Constellation.NewNode] = content.nodes.map { n in
            let cleanedExternal = n.linksToExisting
                .compactMap { existingLookup[$0.lowercased()] }
            let cleanedInternal = n.linksToNew
                .filter { newLabelSet.contains($0.lowercased()) && $0.lowercased() != n.label.lowercased() }
            return Constellation.NewNode(
                label: n.label,
                type: normalizeType(n.type, in: config),
                era: normalizeEra(n.era, in: config),
                body: n.body,
                linksToNew: cleanedInternal,
                linksToExisting: cleanedExternal
            )
        }
        return Constellation(inputText: text, nodes: constellationNodes)
    }

    fileprivate static func enrich(constellation: inout Constellation,
                                   graph: Graph,
                                   config: AtlasConfig) async {
        let labels = constellation.nodes.map { $0.label }
        let summaries = await WebEnrichment.shared.summaries(for: labels)
        guard !summaries.isEmpty else { return }

        let existingLookup: [String: String] = Dictionary(
            graph.nodes.values.map { ($0.label.lowercased(), $0.label) },
            uniquingKeysWith: { first, _ in first }
        )

        let additions: [UUID: (body: String, title: String, url: URL?, extraLinks: [String])]
        = await withTaskGroup(
            of: (UUID, (String, String, URL?, [String]))?.self
        ) { group in
            for node in constellation.nodes {
                guard let summary = summaries[node.label] else { continue }
                let combinedText = node.body + "\n\n" + summary.extract
                let rankedCandidates = AtlasSemanticIndex
                    .rankCandidates(for: combinedText, in: graph, limit: 60)
                    .map { n -> String in
                        if let t = n.type { return "\(n.label) [\(t)]" }
                        return n.label
                    }
                    .joined(separator: "\n- ")
                group.addTask {
                    let extra = await suggestExtraLinks(
                        body: combinedText,
                        label: node.label,
                        candidateList: rankedCandidates,
                        existingLookup: existingLookup,
                        alreadyLinked: Set(node.linksToExisting.map { $0.lowercased() }),
                        config: config
                    )
                    return (node.id, (summary.extract, summary.title, summary.pageURL, extra))
                }
            }
            var out: [UUID: (String, String, URL?, [String])] = [:]
            for await result in group {
                if let (id, payload) = result { out[id] = payload }
            }
            return out
        }

        for i in constellation.nodes.indices {
            guard let payload = additions[constellation.nodes[i].id] else { continue }
            let (extract, title, url, extras) = payload
            var body = constellation.nodes[i].body
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { body += "\n\n" }
            body += "*From Wikipedia:* \(extract)"
            constellation.nodes[i].body = body
            constellation.nodes[i].enrichmentTitle = title
            constellation.nodes[i].enrichmentURL = url
            var seen = Set(constellation.nodes[i].linksToExisting.map { $0.lowercased() })
            for label in extras where !seen.contains(label.lowercased()) {
                constellation.nodes[i].linksToExisting.append(label)
                seen.insert(label.lowercased())
            }
        }
    }

    private static func suggestExtraLinks(body: String,
                                          label: String,
                                          candidateList: String,
                                          existingLookup: [String: String],
                                          alreadyLinked: Set<String>,
                                          config: AtlasConfig) async -> [String] {
        guard !candidateList.isEmpty else { return [] }
        let session = LanguageModelSession(
            model: generalModel,
            instructions: structuredInstructions(for: config)
        )
        let prompt = """
        Note "\(label)":

        \(body)

        Propose up to four ADDITIONAL existing-graph nodes this note
        should link to. ONLY use labels from the list. Don't repeat
        anything the note already links to.

        Existing labels:
        - \(candidateList)
        """
        do {
            let content = try await generate(GenLinkOnlyBatch.self,
                                             prompt: prompt,
                                             on: session,
                                             reasoning: .light)
            return content.proposals
                .compactMap { existingLookup[$0.target.lowercased()] }
                .filter { !alreadyLinked.contains($0.lowercased()) }
        } catch {
            return []
        }
    }

    // ---- Operation dispatch ----

    fileprivate static func proposals(for op: Operation,
                                      node: Node,
                                      graph: Graph,
                                      config: AtlasConfig) async throws -> [NodeProposal] {
        let body = trimmedBody(node.resolvedMarkdownContent() ?? "", budgetChars: dynamicBodyCharBudget())
        let label = node.label
        let kind = node.attributes["type"] ?? "entry"

        switch op {
        case .findLinks:
            let session = LanguageModelSession(model: generalModel,
                                               instructions: structuredInstructions(for: config))
            return try await findLinks(session: session, body: body, label: label, kind: kind, graph: graph, currentID: node.id)
        case .suggestConnect:
            let session = LanguageModelSession(model: generalModel,
                                               instructions: structuredInstructions(for: config))
            return try await suggestConnections(session: session, body: body, label: label, kind: kind, graph: graph, currentID: node.id)
        case .suggestEra:
            let session = LanguageModelSession(model: generalModel,
                                               instructions: structuredInstructions(for: config))
            return try await suggestEra(session: session, body: body, label: label, config: config)
        case .findWorks:
            let session = LanguageModelSession(model: generalModel,
                                               instructions: structuredInstructions(for: config))
            return try await findWorks(session: session, body: body, label: label, graph: graph)
        case .extractConcepts:
            let session = LanguageModelSession(model: generalModel,
                                               instructions: structuredInstructions(for: config))
            return try await extractConcepts(session: session, body: body, label: label, graph: graph)
        case .rewriteConcise:
            let session = LanguageModelSession(model: generalModel,
                                               instructions: rewriteInstructions)
            return try await rewrite(
                session: session,
                body: body,
                label: label,
                instruction: "more concisely (roughly two-thirds the original length) by trimming repetition and filler while keeping every concrete fact and every [[wikilink]] verbatim. Do NOT add commentary or a concluding sentence."
            )
        case .rewriteExpanded:
            let session = LanguageModelSession(model: generalModel,
                                               instructions: rewriteInstructions)
            return try await rewrite(
                session: session,
                body: body,
                label: label,
                instruction: "with clearer, fuller sentences and smoother transitions between the existing ideas, keeping the author's voice and every [[wikilink]] verbatim. Do NOT introduce new facts, speculate, or append a concluding takeaway."
            )
        case .rewriteFormal:
            let session = LanguageModelSession(model: generalModel,
                                               instructions: rewriteInstructions)
            return try await rewrite(
                session: session,
                body: body,
                label: label,
                instruction: "in a more formal, polished register (complete sentences, less colloquial phrasing) while keeping the exact same facts and every [[wikilink]] verbatim. Do NOT add new claims or a concluding summary."
            )
        }
    }

    // ---- Individual operations ----

    private static func findLinks(session: LanguageModelSession,
                                  body: String,
                                  label: String,
                                  kind: String,
                                  graph: Graph,
                                  currentID: String) async throws -> [NodeProposal] {
        var excluded: Set<String> = [currentID]
        for edge in graph.edges where edge.sourceID == currentID {
            excluded.insert(edge.targetID)
        }
        let ranked = AtlasSemanticIndex.rankCandidates(for: "\(label)\n\(body)",
                                                       in: graph,
                                                       excluding: excluded,
                                                       limit: 80)
        let candidates = ranked.map(\.label)
        guard !candidates.isEmpty else { return [] }
        let candidateList = candidates.joined(separator: "\n- ")

        let prompt = """
        We are reading this \(kind) note titled "\(label)":

        \(body)

        Below are the most relevant EXISTING node labels in the atlas. Propose up
        to six wikilinks the body's content implies but doesn't already link.
        ONLY propose targets that appear verbatim in the list.

        Existing labels:
        - \(candidateList)
        """
        let content = try await generate(GenLinkBatch.self, prompt: prompt, on: session, reasoning: .light)
        let lookup = Dictionary(candidates.map { ($0.lowercased(), $0) },
                                uniquingKeysWith: { first, _ in first })
        return content.proposals.compactMap { p in
            guard let canonical = lookup[p.target.lowercased()] else { return nil }
            return NodeProposal(
                kind: .addLink(target: canonical, relationshipType: p.relationshipType),
                reason: p.reason
            )
        }
    }

    private static func suggestConnections(session: LanguageModelSession,
                                           body: String,
                                           label: String,
                                           kind: String,
                                           graph: Graph,
                                           currentID: String) async throws -> [NodeProposal] {
        var excluded: Set<String> = [currentID]
        for edge in graph.edges where edge.sourceID == currentID {
            excluded.insert(edge.targetID)
        }
        let ranked = AtlasSemanticIndex.rankCandidates(for: "\(label)\n\(body)",
                                                       in: graph,
                                                       excluding: excluded,
                                                       limit: 80)
        let candidates = ranked.map { node -> String in
            if let t = node.type { return "\(node.label) [\(t)]" }
            return node.label
        }
        guard !candidates.isEmpty else { return [] }
        let candidateList = candidates.joined(separator: "\n- ")

        let prompt = """
        Note "\(label)" (\(kind)):

        \(body)

        Propose up to six existing nodes that share a meaningful theme,
        influence, or affinity with this note — not just literal mentions.
        ONLY propose labels from the list below.

        Existing labels:
        - \(candidateList)
        """
        let content = try await generate(GenLinkBatch.self, prompt: prompt, on: session, reasoning: .moderate)
        let lookup: [String: String] = Dictionary(
            graph.nodes.values.map { ($0.label.lowercased(), $0.label) },
            uniquingKeysWith: { first, _ in first }
        )
        return content.proposals.compactMap { p in
            let bare = p.target.replacingOccurrences(of: #"\s*\[[^\]]+\]$"#,
                                                     with: "",
                                                     options: .regularExpression)
            guard let resolved = lookup[bare.lowercased()] ?? lookup[p.target.lowercased()] else {
                return nil
            }
            return NodeProposal(
                kind: .addLink(target: resolved, relationshipType: p.relationshipType),
                reason: p.reason
            )
        }
    }

    private static func suggestEra(session: LanguageModelSession,
                                   body: String,
                                   label: String,
                                   config: AtlasConfig) async throws -> [NodeProposal] {
        let allowed = config.eras.map(\.name)
        guard !allowed.isEmpty else { return [] }
        let prompt = """
        Note "\(label)":

        \(body)

        Pick exactly one `era` value from this atlas's ordered taxonomy:
        \(allowed.joined(separator: ", ")).

        Base your choice on the dates or period implied in the body.
        """
        let content = try await generate(GenEra.self, prompt: prompt, on: session, reasoning: .light)
        let resolvedEra = normalizeEra(content.era, in: config) ?? content.era
        return [NodeProposal(
            kind: .setFrontMatter(key: "era", value: resolvedEra),
            reason: content.reason
        )]
    }

    private static func findWorks(session: LanguageModelSession,
                                  body: String,
                                  label: String,
                                  graph: Graph) async throws -> [NodeProposal] {
        let existingLower = Set(graph.nodes.keys.map { $0.lowercased() }
                                + graph.nodes.values.map { $0.label.lowercased() })
        let prompt = """
        Note "\(label)":

        \(body)

        List up to six public *works* mentioned in the body — films,
        books, games, albums, etc. — that should each become a node of
        their own. For each, pick a Dataview-style relationshipType
        connecting this note to the work (e.g. directed, wrote, played,
        watched, influenced-by). Use the title exactly as it appears.
        """
        let content = try await generate(GenNewNodeBatch.self, prompt: prompt, on: session, reasoning: .light)
        return content.proposals.compactMap { p in
            if existingLower.contains(p.label.lowercased()) { return nil }
            return NodeProposal(
                kind: .createLinkedNode(
                    label: p.label,
                    type: "work",
                    era: nil,
                    relationshipType: p.relationshipType
                ),
                reason: p.reason
            )
        }
    }

    private static func extractConcepts(session: LanguageModelSession,
                                        body: String,
                                        label: String,
                                        graph: Graph) async throws -> [NodeProposal] {
        let existingLower = Set(graph.nodes.keys.map { $0.lowercased() }
                                + graph.nodes.values.map { $0.label.lowercased() })
        let prompt = """
        Note "\(label)":

        \(body)

        Identify up to six stable, reusable *concepts* this note expresses
        — abstract ideas, methods, recurring themes. Each should be a
        thing that could also describe other notes in the atlas.
        Skip anything that's a person, work, or institution.
        """
        let content = try await generate(GenNewNodeBatch.self, prompt: prompt, on: session, reasoning: .light)
        return content.proposals.compactMap { p in
            if existingLower.contains(p.label.lowercased()) { return nil }
            return NodeProposal(
                kind: .createLinkedNode(
                    label: p.label,
                    type: "concept",
                    era: nil,
                    relationshipType: p.relationshipType
                ),
                reason: p.reason
            )
        }
    }

    private static func rewrite(session: LanguageModelSession,
                                body: String,
                                label: String,
                                instruction: String) async throws -> [NodeProposal] {
        let prompt = """
        Original note "\(label)":
        \"\"\"
        \(body)
        \"\"\"

        Edit this note \(instruction)
        Return ONLY the edited note body — stop after the last edited point without adding any summary or conclusion.
        """
        let content = try await generate(GenRewrite.self,
                                         prompt: prompt,
                                         on: session,
                                         reasoning: .light,
                                         temperature: 0.15)
        return [NodeProposal(
            kind: .replaceBody(newBody: content.body.trimmingCharacters(in: .whitespacesAndNewlines)),
            reason: content.reason
        )]
    }

    // ---- Phase B: persistent-session genesis turn ----

    fileprivate static func extendGenesis(
        text: String,
        current: Constellation,
        config: AtlasConfig,
        existingSession: Any?
    ) async throws -> (result: (added: [Constellation.NewNode],
                                summary: String),
                       usedSession: Any) {
        let s: LanguageModelSession
        if let existing = existingSession as? LanguageModelSession {
            s = existing
        } else {
            s = LanguageModelSession(
                model: generalModel,
                instructions: genesisInstructions(for: config)
            )
        }

        let topLevel = current.nodes
            .filter { $0.parentLabel == nil }
            .prefix(60)
        let constellationBlock = topLevel.isEmpty
            ? "This is the first turn — no nodes in the constellation yet."
            : "Already in the constellation (do NOT propose duplicates of these labels):\n- " +
                topLevel
                    .map { "\($0.label) [\($0.type)]" }
                    .joined(separator: "\n- ")

        let prompt = """
        \(constellationBlock)

        Allowed node types: \(typePromptClause(for: config)).
        \(eraPromptClause(for: config))

        User says:
        \"\"\"
        \(text)
        \"\"\"

        Propose new nodes to add to the constellation. Be specific —
        each distinct entity or idea mentioned (or strongly implied)
        gets its own node. Each `body` is 2 to 4 sentences synthesizing
        what matters about the node in this atlas. Use the existing
        constellation labels in `linksToExisting` when a new node
        connects to one — leave it empty otherwise.
        """

        let content = try await generate(GenGenesisExtension.self,
                                         prompt: prompt,
                                         on: s,
                                         reasoning: .moderate,
                                         temperature: 0.45)

        let existingLower = Set(current.nodes.map { $0.label.lowercased() })
        let added: [Constellation.NewNode] = content.nodesToAdd
            .filter { !existingLower.contains($0.label.lowercased()) }
            .map { n in
                Constellation.NewNode(
                    label: n.label,
                    type: normalizeType(n.type, in: config),
                    era: normalizeEra(n.era, in: config),
                    body: n.body,
                    linksToNew: n.linksToNew,
                    linksToExisting: n.linksToExisting,
                    accepted: true
                )
            }
        return (
            result: (added: added, summary: content.summary),
            usedSession: s
        )
    }

    // ---- Phase D: lightweight reference enrichment ----

    fileprivate static func foldWikipediaSummaries(
        into nodes: inout [Constellation.NewNode]
    ) async {
        guard !nodes.isEmpty else { return }
        let labels = nodes.map { $0.label }
        let summaries = await WebEnrichment.shared.summaries(for: labels)
        guard !summaries.isEmpty else { return }
        for i in nodes.indices {
            guard let summary = summaries[nodes[i].label] else { continue }
            var body = nodes[i].body
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { body += "\n\n" }
            body += "*From Wikipedia:* \(summary.extract)"
            nodes[i].body = body
            nodes[i].enrichmentTitle = summary.title
            nodes[i].enrichmentURL = summary.pageURL
        }
    }

    // ---- Phase C: deepen orchestration ----

    fileprivate static func extractDeepened(
        node: Constellation.NewNode,
        context: Constellation,
        config: AtlasConfig
    ) async throws -> (refinedBody: String, children: [Constellation.NewNode]) {
        let session = LanguageModelSession(
            model: generalModel,
            instructions: genesisInstructions(for: config)
        )

        let otherLabels = context.nodes
            .filter { $0.id != node.id }
            .prefix(60)
            .map { "\($0.label) [\($0.type)]" }
            .joined(separator: "\n- ")
        let otherContext = otherLabels.isEmpty
            ? "There are no other nodes in this constellation yet — leave the children's `linksToExisting` empty."
            : "Other constellation nodes (children may cross-link to these via `linksToExisting` — use these exact labels):\n- \(otherLabels)"

        let prompt = """
        You are deepening an atlas node:

        Label: \(node.label)
        Type: \(node.type)
        Allowed node types: \(typePromptClause(for: config)).
        \(eraPromptClause(for: config))

        Current body:
        \"\"\"
        \(node.body)
        \"\"\"

        \(otherContext)

        Propose:
        (1) `refinedBody` — 3 to 5 paragraphs synthesizing why "\(node.label)" matters to this atlas. Build on the current body; don't restart. Preserve every existing [[wikilink]] verbatim.
        (2) `children` — up to 8 related nodes that fill out the context around "\(node.label)". Each child gets a substantive body, a type, an optional era, and a `relationshipType` capturing how the parent relates to the child.
        """

        let content = try await generate(GenDeepenedNode.self,
                                         prompt: prompt,
                                         on: session,
                                         reasoning: .moderate,
                                         temperature: 0.45)

        let children: [Constellation.NewNode] = content.children.map { gc in
            let trimmedRel = gc.relationshipType.trimmingCharacters(in: .whitespacesAndNewlines)
            return Constellation.NewNode(
                label: gc.label,
                type: normalizeType(gc.type, in: config),
                era: normalizeEra(gc.era, in: config),
                body: gc.body,
                linksToExisting: gc.linksToExisting,
                accepted: true,
                parentLabel: node.label,
                parentRelationshipType: trimmedRel.isEmpty ? nil : trimmedRel
            )
        }

        return (refinedBody: content.refinedBody, children: children)
    }

    // ---- Augment orchestration ----

    fileprivate static func augmentProposals(node: Node,
                                             newText: String,
                                             graph: Graph,
                                             config: AtlasConfig) async throws -> [NodeProposal] {
        let session = LanguageModelSession(
            model: generalModel,
            instructions: structuredInstructions(for: config)
        )
        let existingBody = trimmedBody(node.resolvedMarkdownContent() ?? "", budgetChars: dynamicBodyCharBudget())
        let clippedNewText = trimmedBody(newText, budgetChars: 4000)
        let kind = node.attributes["type"] ?? node.attributes["folder"] ?? "entry"
        let currentEra = node.attributes["era"] ?? ""
        let ranked = AtlasSemanticIndex.rankCandidates(
            for: "\(node.label)\n\(existingBody)\n\(clippedNewText)",
            in: graph,
            excluding: [node.id],
            limit: 60
        )
        let candidates = ranked.map { n -> String in
            if let t = n.type { return "\(n.label) [\(t)]" }
            return n.label
        }
        let candidateList = candidates.joined(separator: "\n- ")

        let prompt = """
        We are augmenting an existing \(kind) note titled "\(node.label)".
        Allowed node types: \(typePromptClause(for: config)).
        \(eraPromptClause(for: config))

        Current body:
        \"\"\"
        \(existingBody)
        \"\"\"

        The user has added new context for this note:
        \"\"\"
        \(clippedNewText)
        \"\"\"

        Propose:
          • `mergedBody` — the existing body with the new context folded in cohesively. Preserve every [[wikilink]] verbatim.
          • `newLinks` — wikilinks to existing graph nodes implied by the merged content. ONLY use labels from the existing-labels list.
          • `newLinkedNodes` — distinct entities mentioned in the user's added text that do NOT already appear in the existing-labels list.
          • `suggestedEra` — only if the new text implies a period the current era (\(currentEra.isEmpty ? "—" : currentEra)) doesn't cover. Otherwise omit.

        Most relevant existing graph labels:
        - \(candidateList)
        """
        let content = try await generate(GenAugmentResult.self,
                                         prompt: prompt,
                                         on: session,
                                         reasoning: .moderate)

        var out: [NodeProposal] = []

        let merged = content.mergedBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !merged.isEmpty && merged != existingBody {
            out.append(NodeProposal(
                kind: .replaceBody(newBody: merged),
                reason: content.bodyReason
            ))
        }

        let lookup: [String: String] = Dictionary(
            graph.nodes.values.map { ($0.label.lowercased(), $0.label) },
            uniquingKeysWith: { first, _ in first }
        )
        let existingLinkTargets: Set<String> = Set(graph.edges
            .filter { $0.sourceID == node.id }
            .map { $0.targetID.lowercased() })

        for link in content.newLinks {
            let bare = link.target.replacingOccurrences(of: #"\s*\[[^\]]+\]$"#,
                                                        with: "",
                                                        options: .regularExpression)
            guard let resolved = lookup[bare.lowercased()] ?? lookup[link.target.lowercased()],
                  resolved.lowercased() != node.label.lowercased(),
                  !existingLinkTargets.contains(resolved.lowercased()) else { continue }
            out.append(NodeProposal(
                kind: .addLink(target: resolved,
                               relationshipType: link.relationshipType),
                reason: "Implied by your added context."
            ))
        }

        let existingLower = Set(graph.nodes.values.map { $0.label.lowercased() })
        for proposed in content.newLinkedNodes {
            let label = proposed.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, !existingLower.contains(label.lowercased()) else { continue }
            out.append(NodeProposal(
                kind: .createLinkedNode(
                    label: label,
                    type: normalizeType(proposed.type, in: config),
                    era: nil,
                    relationshipType: proposed.relationshipType
                ),
                reason: "Mentioned in your added context."
            ))
        }

        if let era = normalizeEra(content.suggestedEra, in: config),
           era != currentEra {
            out.append(NodeProposal(
                kind: .setFrontMatter(key: "era", value: era),
                reason: content.eraReason ?? "Implied by your added context."
            ))
        }

        return out
    }

    // ---- Ontology normalizers ----

    private static func normalizeType(_ raw: String, in config: AtlasConfig) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let match = config.types.first(where: { $0.name.lowercased() == lower }) {
            return match.name
        }
        return config.types.first?.name ?? (lower.isEmpty ? "concept" : lower)
    }

    private static func normalizeEra(_ raw: String?, in config: AtlasConfig) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if config.eras.isEmpty { return nil }
        if let match = config.eras.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return match.name
        }
        return nil
    }
}
#endif
