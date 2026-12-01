public extension Blueprint {
    struct OutlineReference: Sendable, Codable, Hashable {
        public let relation: String
        public let name: String
        /// Display of the target, or a summary such as `3 candidates`.
        public let target: String
        public let targetKey: String?
        public let basis: String
        public let basisKind: String
        public let line: Int
    }

    struct OutlineEntry: Sendable, Codable, Hashable {
        public let depth: Int
        public let kind: String
        public let name: String
        public let key: String?
        public let line: Int
        /// `conforms Shelving`, `: Int`, `-> Item`.
        public let detail: String?
        public let references: [OutlineReference]
    }

    struct Outline: Sendable, Codable, Hashable {
        public let path: String
        public let module: String
        public let imports: [String]
        public let entries: [OutlineEntry]
        /// Edge counts by basis for the whole file.
        public let bases: [String: Int]
    }
}

public extension Blueprint.Index {
    func outline(path: String) -> Blueprint.Outline? {
        guard let f = file(path: path) else { return nil }
        let facts = files[f]

        var referencesByContext: [Int: [Blueprint.OutlineReference]] = [:]
        var bases: [String: Int] = [:]
        for edge in edges where edge.file == f {
            bases[edge.basis.kind.rawValue, default: 0] += 1
            guard let context = edge.context else { continue }
            referencesByContext[context, default: []].append(reference(edge))
        }

        var entries: [Blueprint.OutlineEntry] = []
        for (index, d) in facts.declarations.enumerated() where !d.isLocal {
            let symbol = symbolByDeclaration[f][index]
            var detail: String?
            if !d.inherits.isEmpty {
                detail = ": " + d.inherits.joined(separator: ", ")
            } else if d.kind.isValue, let type = d.typeText ?? d.inferredType {
                detail = ": " + type
            } else if d.kind.isCallable, let type = d.typeText {
                detail = "-> " + type
            } else if d.kind == .typeAlias, let type = d.typeText {
                detail = "= " + type
            }
            let name: String
            if d.kind == .extension_ {
                name = d.name
            } else if let symbol {
                name = symbols[symbol].display
            } else {
                name = d.name
            }
            entries.append(
                Blueprint.OutlineEntry(
                    depth: depth(of: d, in: facts),
                    kind: d.kind.rawValue,
                    name: name,
                    key: symbol.map { symbols[$0].key },
                    line: d.line,
                    detail: detail,
                    references: (referencesByContext[index] ?? []).sorted { $0.line < $1.line }
                )
            )
        }
        return Blueprint.Outline(
            path: facts.path,
            module: facts.module,
            imports: facts.imports,
            entries: entries,
            bases: bases
        )
    }

    internal func reference(_ edge: Blueprint.Edge) -> Blueprint.OutlineReference {
        let target: String
        var targetKey: String?
        if let id = edge.target {
            target = symbols[id].display
            targetKey = symbols[id].key
        } else if edge.candidates.count == 1 {
            target = "? " + symbols[edge.candidates[0]].display
        } else {
            target = "? \(edge.candidates.count) candidates"
        }
        return Blueprint.OutlineReference(
            relation: edge.relation.rawValue,
            name: edge.name,
            target: target,
            targetKey: targetKey,
            basis: edge.basis.description,
            basisKind: edge.basis.kind.rawValue,
            line: edge.site.line
        )
    }

    private func depth(
        of declaration: Blueprint.Declaration,
        in facts: Blueprint.FileFacts
    ) -> Int {
        var depth = 0
        var current: Int? = declaration.scope
        while let s = current {
            if let owner = facts.scopes[s].owner, !facts.declarations[owner].isLocal {
                depth += 1
            }
            current = facts.scopes[s].parent
        }
        return depth
    }
}
