import SwiftUI

/// Lightweight node-search popover. ⌘F opens it; typing filters node
/// labels with exact / prefix / substring / initials matching AND
/// falls back to 100% on-device semantic matching (`AtlasSemanticIndex`)
/// so conceptual queries surface relevant notes too.
struct NodeSearchView: View {
    @ObservedObject var store: GraphStore
    /// Called with the chosen node id (or `nil` to cancel).
    var onChoose: (String?) -> Void

    @State private var query: String = ""
    @State private var highlightedIndex: Int = 0
    @State private var matches: [Match] = []
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var fieldFocused: Bool

    private struct Match: Identifiable, Sendable {
        let id: String          // node id
        let label: String
        let type: String?
        let score: Int          // smaller = better
        let isSemantic: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find node or concept…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .onSubmit(chooseHighlighted)
                Button {
                    onChoose(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { idx, match in
                            row(match, highlighted: idx == highlightedIndex)
                                .id(match.id)
                                .onTapGesture { onChoose(match.id) }
                        }
                    }
                }
                .onChange(of: highlightedIndex) { _, newValue in
                    let bounded = max(0, min(newValue, matches.count - 1))
                    if bounded < matches.count {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(matches[bounded].id, anchor: .center)
                        }
                    }
                }
            }
            .frame(maxHeight: 260)
        }
        .frame(maxWidth: 320)
        .padding(.horizontal, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(.secondary.opacity(0.3), lineWidth: 0.5)
        )
        .onAppear {
            fieldFocused = true
            highlightedIndex = 0
            refreshMatches(for: query)
        }
        .onChange(of: query) { _, newValue in
            highlightedIndex = 0
            refreshMatches(for: newValue)
        }
        .onDisappear {
            searchTask?.cancel()
        }
        .onKeyPress(.upArrow) {
            if !matches.isEmpty {
                highlightedIndex = max(0, highlightedIndex - 1)
            }
            return .handled
        }
        .onKeyPress(.downArrow) {
            if !matches.isEmpty {
                highlightedIndex = min(matches.count - 1, highlightedIndex + 1)
            }
            return .handled
        }
    }

    private func row(_ match: Match, highlighted: Bool) -> some View {
        HStack(spacing: 8) {
            if let t = match.type {
                Circle()
                    .fill(typeColor(t))
                    .frame(width: 8, height: 8)
            } else {
                Circle().fill(.secondary).frame(width: 8, height: 8)
            }
            Text(match.label)
                .lineLimit(1)
            if match.isSemantic {
                Image(systemName: "sparkles")
                    .font(.caption2)
                    .foregroundStyle(.purple)
                    .help("Matched by on-device semantic similarity")
            }
            Spacer(minLength: 0)
            if let t = match.type {
                Text(t)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(highlighted ? Color.accentColor.opacity(0.25) : .clear)
        .contentShape(Rectangle())
    }

    private func chooseHighlighted() {
        guard highlightedIndex < matches.count else { return }
        onChoose(matches[highlightedIndex].id)
    }

    // MARK: - Matching (instant lexical + async on-device semantic)

    private func refreshMatches(for rawQuery: String) {
        searchTask?.cancel()
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let graph = store.graph

        if q.isEmpty {
            matches = graph.nodes.values.prefix(40)
                .map { Match(id: $0.id, label: $0.label, type: $0.type, score: 0, isSemantic: false) }
                .sorted { $0.label.lowercased() < $1.label.lowercased() }
            return
        }

        let lower = q.lowercased()
        var lexical: [Match] = []
        for node in graph.nodes.values {
            if let s = Self.score(query: lower, target: node.label.lowercased()) {
                lexical.append(Match(id: node.id, label: node.label, type: node.type, score: s, isSemantic: false))
            }
        }
        lexical.sort {
            if $0.score != $1.score { return $0.score < $1.score }
            return $0.label.lowercased() < $1.label.lowercased()
        }
        let immediate = Array(lexical.prefix(60))
        matches = immediate

        // For conceptual queries (≥ 3 chars) where direct label matches
        // are sparse, run on-device NLEmbedding semantic search off-main
        // and append conceptual matches smoothly.
        guard q.count >= 3, immediate.count < 12 else { return }
        let existingIDs = Set(immediate.map(\.id))
        searchTask = Task.detached(priority: .userInitiated) {
            let semanticHits = AtlasSemanticIndex.search(
                query: q,
                in: graph,
                excluding: existingIDs,
                limit: 10
            )
            guard !Task.isCancelled, !semanticHits.isEmpty else { return }
            let extra = semanticHits.enumerated().map { idx, hit in
                Match(id: hit.node.id,
                      label: hit.node.label,
                      type: hit.node.type,
                      score: 100 + idx,
                      isSemantic: true)
            }
            await MainActor.run {
                guard query.trimmingCharacters(in: .whitespacesAndNewlines) == q else { return }
                matches = immediate + extra
            }
        }
    }

    /// Priority: exact label > prefix > word-prefix > substring > initials.
    private static func score(query: String, target: String) -> Int? {
        if target == query { return 0 }
        if target.hasPrefix(query) { return 10 }
        let words = target.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" })
        if words.contains(where: { $0.hasPrefix(query) }) { return 25 }
        if target.contains(query) { return 50 }
        let initials = words.compactMap { $0.first.map(Character.init) }
        if initials.count >= 2 {
            let initialsString = String(initials).lowercased()
            if initialsString.hasPrefix(query) { return 30 }
            if initialsString.contains(query) { return 60 }
        }
        return nil
    }

    private func typeColor(_ type: String) -> Color {
        store.config.typeSpec(named: type)?.color ?? .secondary
    }
}
