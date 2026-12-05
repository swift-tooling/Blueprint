/// What matters in a world, at a glance: the symbols most depended on, the
/// edges between modules, symbols only uncertain edges reach, and
/// declarations nothing refers to. A step toward rooms.
public extension Blueprint {
    struct Report: Sendable, Codable, Hashable {
        public struct Hub: Sendable, Codable, Hashable {
            public let symbol: SymbolSummary
            /// Distinct symbols reaching it through certain edges.
            public let users: Int
            /// Certain edges into it.
            public let edges: Int
        }

        public struct Crossing: Sendable, Codable, Hashable {
            public let from: String
            public let to: String
            /// Certain edges from a module into another.
            public let edges: Int
        }

        public struct Uncertain: Sendable, Codable, Hashable {
            public let symbol: SymbolSummary
            /// Candidate or unresolved edges that may reach it; no certain ones do.
            public let edges: Int
        }

        public let symbols: Int
        public let hubs: [Hub]
        public let crossings: [Crossing]
        public let uncertainOnly: [Uncertain]
        /// Not public, not an override, a requirement, a witness or an entry
        /// point, and no edge of any basis reaches it. Check before deleting:
        /// reflection, frameworks and code outside the world are not seen.
        public let unreferenced: [SymbolSummary]
        public let unreferencedTotal: Int
    }
}

public extension Blueprint.Index {
    func report(limit: Int = 15) -> Blueprint.Report {
        var users: [Int: Set<Int>] = [:]
        var certainEdges: [Int: Int] = [:]
        var uncertainEdges: [Int: Int] = [:]
        var reached: Set<Int> = []
        var crossings: [String: Int] = [:]

        for edge in edges where edge.relation != .implements {
            if let target = edge.target {
                reached.insert(target)
                if edge.basis.kind.isCertainSite {
                    certainEdges[target, default: 0] += 1
                    if let source = edge.source, source != target {
                        users[target, default: []].insert(source)
                        let from = symbols[source].module
                        let to = symbols[target].module
                        if from != to {
                            crossings[from + "\u{1F}" + to, default: 0] += 1
                        }
                    }
                }
            }
            for candidate in edge.candidates {
                reached.insert(candidate)
                uncertainEdges[candidate, default: 0] += 1
            }
        }

        let hubs = users
            .map { (id: $0.key, users: $0.value.count) }
            .sorted { ($0.users, certainEdges[$1.id] ?? 0, symbols[$1.id].key) > ($1.users, certainEdges[$0.id] ?? 0, symbols[$0.id].key) }
            .prefix(limit)
            .map { Blueprint.Report.Hub(symbol: summary($0.id), users: $0.users, edges: certainEdges[$0.id] ?? 0) }

        let crossingRows = crossings
            .map { key, count -> Blueprint.Report.Crossing in
                let parts = key.split(separator: "\u{1F}").map(String.init)
                return .init(from: parts[0], to: parts[1], edges: count)
            }
            .sorted { ($0.edges, $1.from, $1.to) > ($1.edges, $0.from, $0.to) }
            .prefix(limit)

        let uncertainOnly = uncertainEdges
            .filter { certainEdges[$0.key] == nil }
            .sorted { ($0.value, symbols[$1.key].key) > ($1.value, symbols[$0.key].key) }
            .prefix(limit)
            .map { Blueprint.Report.Uncertain(symbol: summary($0.key), edges: $0.value) }

        // Conformances added in extensions, by extended type name, and
        // whether each conformance names something in this world.
        var extendedWithConformance: Set<String> = []
        for file in files {
            for d in file.declarations where d.kind == .extension_ && !d.inherits.isEmpty {
                extendedWithConformance.insert(String(d.name.split(separator: ".").last ?? Substring(d.name)))
            }
        }
        // Whether a conformance reaches outside the world: named there, or
        // an in-world protocol refining one that is (`State: ServerProcess.State`),
        // whose requirements nobody here declares.
        var outside: [String: Bool] = [:]
        func isInWorld(_ name: String) -> Bool {
            let name = name.trimmingSpaces()
            if let known = outside[name] { return !known }
            outside[name] = false
            guard case let .found(id) = lookup(name) else {
                outside[name] = true
                return false
            }
            let symbol = symbols[id]
            let reaches = symbol.kind == .protocolType
                && files[symbol.file].declarations[symbol.declaration].inherits.contains { !isInWorld($0) }
            outside[name] = reaches
            return !reaches
        }
        let unreferenced = symbols.filter { symbol in
            !reached.contains(symbol.id)
                && isUnreferencedCandidate(symbol, extendedWithConformance: extendedWithConformance, isInWorld: isInWorld)
        }

        return Blueprint.Report(
            symbols: symbols.count,
            hubs: Array(hubs),
            crossings: Array(crossingRows),
            uncertainOnly: Array(uncertainOnly),
            unreferenced: unreferenced.prefix(limit * 2).map { summary($0.id) },
            unreferencedTotal: unreferenced.count
        )
    }

    /// Kinds and names that can be unused in a way the world shows.
    private func isUnreferencedCandidate(
        _ symbol: Blueprint.Symbol,
        extendedWithConformance: Set<String>,
        isInWorld: (String) -> Bool
    ) -> Bool {
        let d = files[symbol.file].declarations[symbol.declaration]
        let reportable: Set<Blueprint.DeclarationKind> = [.function, .structure, .classType, .enumeration, .actor, .typeAlias, .protocolType, .variable, .constant]
        guard reportable.contains(d.kind) else { return false }
        if [.public, .open, .package].contains(symbol.access ?? .internal) {
            return false
        }
        if symbol.isRequirement || d.isOverride || !requirements(implementedBy: symbol.id).isEmpty {
            return false
        }
        // Used by the runtime or a framework, not by code.
        let exempt: Set<String> = ["main", "objc", "IBAction", "IBOutlet", "NSManaged", "Test", "Suite", "dynamicMemberLookup", "resultBuilder"]
        if d.attributes.contains(where: { exempt.contains($0.name) }) {
            return false
        }
        let witnesses: Set<String> = ["body", "description", "debugDescription", "hash", "encode", "CodingKeys", "main", "run", "errorDescription", "id"]
        if witnesses.contains(symbol.name) {
            return false
        }
        // Stored properties feed synthesized conformances (Codable, Hashable).
        if d.kind == .variable || d.kind == .constant, !symbol.ownerPath.isEmpty {
            return false
        }
        // A member of a type conforming to something outside the world may
        // witness a requirement nobody here declares.
        if !symbol.ownerPath.isEmpty {
            let typeName = String(symbol.ownerPath.split(separator: ".").last ?? Substring(symbol.ownerPath))
            if extendedWithConformance.contains(typeName) {
                return false
            }
            // The enclosing type or extension, from the declaration's own
            // scopes (names repeat across packages of a monorepo).
            let facts = files[symbol.file]
            var scope: Int? = d.scope
            while let current = scope {
                if let owner = facts.scopes[current].owner, facts.declarations[owner].kind.isTypeLike || facts.declarations[owner].kind == .extension_ {
                    if facts.declarations[owner].inherits.contains(where: { !isInWorld($0) }) {
                        return false
                    }
                }
                scope = facts.scopes[current].parent
            }
        }
        return true
    }
}
