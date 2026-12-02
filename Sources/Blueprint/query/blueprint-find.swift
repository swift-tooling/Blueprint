import Search

public extension Blueprint {
    struct SymbolSummary: Sendable, Codable, Hashable {
        public let key: String
        public let kind: String
        public let display: String
        public let module: String
        public let path: String
        public let line: Int
        public let access: String?
        public let requirement: Bool
    }

    struct FindResult: Sendable, Codable, Hashable {
        public let query: String
        /// `exact`, `literal`, `similar` or `none`.
        public let match: String
        public let total: Int
        public let symbols: [SymbolSummary]
    }

    enum SymbolLookup: Sendable {
        case found(Int)
        /// Several symbols carry the name; one must be chosen.
        case ambiguous([Int])
        /// No symbol carries the name; these are close (ranked fuzzy search).
        case similar([Int])
        case missing
    }
}

public extension Blueprint.Index {
    func summary(_ id: Int) -> Blueprint.SymbolSummary {
        let s = symbols[id]
        return Blueprint.SymbolSummary(
            key: s.key,
            kind: s.kind.rawValue,
            display: s.display,
            module: s.module,
            path: s.path,
            line: s.line,
            access: s.access?.rawValue,
            requirement: s.isRequirement
        )
    }

    /// Symbols for a name (`place`), a qualified name (`Shelving.place`, `Shelf.Shelving.place`),
    /// a name with labels (`place(_:at:)`), a key (`swift:Shelf/…`) or a literal (`"stock_audit"`).
    func find(
        _ query: String,
        limit: Int = 20
    ) -> Blueprint.FindResult {
        let (ids, match) = matches(query)
        let ordered = ids.sorted(by: rank)
        return Blueprint.FindResult(
            query: query,
            match: ordered.isEmpty ? "none" : match,
            total: ordered.count,
            symbols: ordered.prefix(max(limit, 1)).map(summary)
        )
    }

    func lookup(_ query: String) -> Blueprint.SymbolLookup {
        let (ids, match) = matches(query)
        guard match != "similar" else {
            return ids.isEmpty ? .missing : .similar(ids)
        }
        if ids.count == 1 {
            return .found(ids[0])
        }
        if ids.isEmpty {
            return .missing
        }
        let exact = ids.filter { symbols[$0].display == query || symbols[$0].key == query }
        if exact.count == 1 {
            return .found(exact[0])
        }
        return .ambiguous(ids.sorted(by: rank))
    }

    private func rank(_ a: Int, _ b: Int) -> Bool {
        let x = symbols[a]
        let y = symbols[b]
        let xr = x.role == .source ? 0 : 1
        let yr = y.role == .source ? 0 : 1
        if xr != yr {
            return xr < yr
        }
        let xt = x.kind.isTypeLike ? 0 : 1
        let yt = y.kind.isTypeLike ? 0 : 1
        if xt != yt {
            return xt < yt
        }
        return x.key < y.key
    }

    private func matches(_ raw: String) -> ([Int], String) {
        let query = raw.trimmingSpaces()
        guard !query.isEmpty else { return ([], "none") }

        if query.count >= 2, query.hasPrefix("\""), query.hasSuffix("\"") {
            let literal = String(query.dropFirst().dropLast())
            if let exact = literals[literal] {
                return (exact, "literal")
            }
            let partial = literals.filter { $0.key.contains(literal) }.flatMap(\.value)
            return (Array(Set(partial)), "literal")
        }
        if let id = byKey[query] {
            return ([id], "exact")
        }

        var base = Substring(query)
        var labels: String?
        if let paren = query.firstIndex(of: "(") {
            base = query[..<paren]
            labels = String(query[paren...])
        }
        let components = base.split(separator: ".").map(String.init)
        guard let name = components.last else { return ([], "none") }
        var ids = byName[name] ?? []
        if components.count > 1 {
            let qualifier = components.dropLast().joined(separator: ".")
            ids = ids.filter { id in
                let s = symbols[id]
                let qualified = s.ownerPath.isEmpty ? s.module : s.module + "." + s.ownerPath
                return s.ownerPath == qualifier
                    || s.ownerPath.hasSuffix("." + qualifier)
                    || qualified == qualifier
                    || qualified.hasSuffix("." + qualifier)
            }
        }
        if let labels {
            ids = ids.filter { symbols[$0].display.hasSuffix(labels) || symbols[$0].key.hasSuffix(labels) }
        }
        if !ids.isEmpty {
            return (ids, "exact")
        }

        // Fuzzy search is for misspelt names; text that is not a name (`--wc`,
        // a selector, a sentence) matches nothing, and `contains` searches contents.
        let nameCharacters = base.unicodeScalars.allSatisfy {
            $0 == "_" || $0 == "." || $0.properties.isAlphabetic || ("0"..."9").contains($0)
        }
        guard nameCharacters, base.unicodeScalars.contains(where: { $0.properties.isAlphabetic }) else {
            return ([], "none")
        }

        // Nothing by identity: fall back to ranked fuzzy search over symbol names.
        let similar = TextSearch.search(
            String(base),
            in: searchCorpus,
            options: SearchOptions(maximumResults: 10)
        ).hits.map(\.documentID)
        return (similar, "similar")
    }
}
