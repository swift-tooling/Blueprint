import Search

public extension Blueprint {
    struct Statistics: Sendable, Codable, Hashable {
        public var files = 0
        public var lines = 0
        public var symbols = 0
        public var occurrences = 0
        public var local = 0
        public var external = 0
        public var edges: [String: Int] = [:]
    }

    /// The linked world: symbols, edges with their basis, and lookups over both.
    struct Index: Sendable {
        public let root: String
        public let modules: [Module]
        public let files: [FileFacts]
        public let symbols: [Symbol]
        public let edges: [Edge]
        public let statistics: Statistics

        let incoming: [[Int]]
        let outgoing: [[Int]]
        let byName: [String: [Int]]
        let byKey: [String: Int]
        let symbolByDeclaration: [[Int?]]
        let literals: [String: [Int]]
        /// requirement → implementations, implementation → requirements.
        let implementations: [Int: [Int]]
        let requirementsOf: [Int: [Int]]
        /// Symbol displays for ranked fuzzy lookup when nothing matches by identity.
        let searchCorpus: SearchCorpus<Int>

        public static func build(
            root: String,
            modules: [Module],
            files: [FileFacts]
        ) -> Index {
            var linker = Linker(files: files, modules: modules)
            linker.link()

            var incoming = Array(repeating: [Int](), count: linker.symbols.count)
            var outgoing = Array(repeating: [Int](), count: linker.symbols.count)
            var implementations: [Int: [Int]] = [:]
            var requirementsOf: [Int: [Int]] = [:]
            for edge in linker.edges {
                if let target = edge.target {
                    incoming[target].append(edge.id)
                }
                for candidate in edge.candidates {
                    incoming[candidate].append(edge.id)
                }
                if let source = edge.source {
                    outgoing[source].append(edge.id)
                }
                if edge.relation == .implements, let source = edge.source, let target = edge.target {
                    implementations[target, default: []].append(source)
                    requirementsOf[source, default: []].append(target)
                }
            }

            var byName: [String: [Int]] = [:]
            var byKey: [String: Int] = [:]
            var literals: [String: [Int]] = [:]
            for symbol in linker.symbols {
                byName[symbol.name, default: []].append(symbol.id)
                byKey[symbol.key] = symbol.id
                for attribute in files[symbol.file].declarations[symbol.declaration].attributes {
                    for literal in attribute.literals {
                        literals[literal, default: []].append(symbol.id)
                    }
                }
            }

            var statistics = linker.statistics
            statistics.files = files.count
            statistics.lines = files.reduce(0) { $0 + $1.lineCount }
            statistics.symbols = linker.symbols.count
            statistics.occurrences = files.reduce(0) { $0 + $1.occurrences.count }

            return Index(
                root: root,
                modules: modules,
                files: files,
                symbols: linker.symbols,
                edges: linker.edges,
                statistics: statistics,
                incoming: incoming,
                outgoing: outgoing,
                byName: byName,
                byKey: byKey,
                symbolByDeclaration: linker.symbolByDeclaration,
                literals: literals,
                implementations: implementations,
                requirementsOf: requirementsOf,
                searchCorpus: SearchCorpus(
                    documents: linker.symbols.map { SearchDocument(id: $0.id, text: $0.display) }
                )
            )
        }

        public func symbol(key: String) -> Symbol? {
            byKey[key].map { symbols[$0] }
        }

        public func incomingEdges(of symbol: Int) -> [Edge] {
            incoming[symbol].map { edges[$0] }
        }

        public func outgoingEdges(of symbol: Int) -> [Edge] {
            outgoing[symbol].map { edges[$0] }
        }

        public func requirements(implementedBy symbol: Int) -> [Int] {
            requirementsOf[symbol] ?? []
        }

        public func implementations(of requirement: Int) -> [Int] {
            implementations[requirement] ?? []
        }

        public func file(path: String) -> Int? {
            if let exact = files.firstIndex(where: { $0.path == path }) {
                return exact
            }
            let matches = files.indices.filter { files[$0].path.hasSuffix("/" + path) }
            return matches.count == 1 ? matches[0] : nil
        }
    }
}

// MARK: - Linker

private enum Resolution {
    case local
    case external
    case resolved(Int, Blueprint.BasisKind)
    case dispatch(Int)
    case candidates([Int])
    case unresolved(String, [Int])
}

private struct Linker {
    typealias Declaration = Blueprint.Declaration

    let files: [Blueprint.FileFacts]
    let modules: [Blueprint.Module]
    let roles: [String: Blueprint.ModuleRole]
    let moduleNames: Set<String>

    var symbols: [Blueprint.Symbol] = []
    var edges: [Blueprint.Edge] = []
    var statistics = Blueprint.Statistics()
    var symbolByDeclaration: [[Int?]]

    /// Type-like symbols by full path ("Outer.Inner").
    var typesByPath: [String: [Int]] = [:]
    /// Members by owner path, then name.
    var membersByPath: [String: [String: [Int]]] = [:]
    var topLevel: [String: [String: [Int]]] = [:]
    var symbolsByName: [String: [Int]] = [:]
    /// Locals per file, per scope: name → declaration index.
    var locals: [[Int: [String: Int]]]
    /// Type path → protocols and superclasses (symbol ids), transitive.
    var supertypes: [String: [Int]] = [:]
    /// Extension declaration → the type it extends.
    var extensionTargets: [Int: [Int: Int]] = [:]

    init(
        files: [Blueprint.FileFacts],
        modules: [Blueprint.Module]
    ) {
        self.files = files
        self.modules = modules
        self.roles = Dictionary(modules.map { ($0.name, $0.role) }, uniquingKeysWith: { first, _ in first })
        self.moduleNames = Set(modules.map(\.name))
        self.symbolByDeclaration = files.map { Array(repeating: nil, count: $0.declarations.count) }
        self.locals = files.map { facts in
            var table: [Int: [String: Int]] = [:]
            for (index, d) in facts.declarations.enumerated() where d.isLocal {
                table[d.scope, default: [:]][d.name] = index
            }
            return table
        }
    }

    // MARK: passes

    mutating func link() {
        assignSymbols()
        resolveSupertypes()
        resolveOccurrences()
        linkImplementations()
    }

    mutating func assignSymbols() {
        var seenKeys: [String: Int] = [:]
        for (f, facts) in files.enumerated() {
            for (d, decl) in facts.declarations.enumerated() {
                guard !decl.isLocal, decl.kind != .extension_ else { continue }
                let ownerPath = decl.owner.joined(separator: ".")
                let qualified = ownerPath.isEmpty ? decl.name : ownerPath + "." + decl.name
                var key = "swift:\(facts.module)/\(qualified)\(decl.typedSignature)"
                if let seen = seenKeys[key] {
                    seenKeys[key] = seen + 1
                    key += "#\(seen + 1)"
                } else {
                    seenKeys[key] = 1
                }
                let id = symbols.count
                symbols.append(
                    Blueprint.Symbol(
                        id: id,
                        key: key,
                        kind: decl.kind,
                        name: decl.name,
                        display: qualified + decl.labelSignature,
                        module: facts.module,
                        role: roles[facts.module] ?? .source,
                        path: facts.path,
                        line: decl.line,
                        column: decl.column,
                        access: decl.access,
                        isRequirement: decl.isRequirement,
                        ownerPath: ownerPath,
                        file: f,
                        declaration: d
                    )
                )
                symbolByDeclaration[f][d] = id
                symbolsByName[decl.name, default: []].append(id)
                if decl.kind.isTypeLike {
                    typesByPath[qualified, default: []].append(id)
                }
                if ownerPath.isEmpty {
                    topLevel[facts.module, default: [:]][decl.name, default: []].append(id)
                } else {
                    membersByPath[ownerPath, default: [:]][decl.name, default: []].append(id)
                }
            }
        }
    }

    mutating func resolveSupertypes() {
        var direct: [String: [Int]] = [:]
        for (f, facts) in files.enumerated() {
            for (d, decl) in facts.declarations.enumerated() where !decl.isLocal {
                guard let memberPath = decl.memberPath else { continue }
                let path = memberPath.joined(separator: ".")
                if decl.kind == .extension_ {
                    if let target = resolveType(path, file: f, scope: decl.scope, context: nil) {
                        extensionTargets[f, default: [:]][d] = target
                    }
                }
                for inherited in decl.inherits {
                    if let target = resolveType(inherited, file: f, scope: decl.scope, context: nil) {
                        direct[path, default: []].append(target)
                    }
                }
            }
        }
        for path in direct.keys {
            var seen: Set<Int> = []
            var order: [Int] = []
            var queue = direct[path] ?? []
            while let next = queue.first {
                queue.removeFirst()
                guard seen.insert(next).inserted else { continue }
                order.append(next)
                queue += direct[fullPath(next)] ?? []
            }
            supertypes[path] = order
        }
    }

    mutating func resolveOccurrences() {
        for (f, facts) in files.enumerated() {
            for occurrence in facts.occurrences {
                let resolution = resolve(occurrence, file: f)
                record(resolution, for: occurrence, file: f)
            }
        }
    }

    mutating func linkImplementations() {
        var seen: Set<[Int]> = []
        for type in symbols where type.kind.isNominalType && type.kind != .protocolType {
            let path = fullPath(type.id)
            for proto in supertypes[path] ?? [] where symbols[proto].kind == .protocolType {
                let protoPath = fullPath(proto)
                for (name, members) in membersByPath[protoPath] ?? [:] {
                    for requirement in members where symbols[requirement].isRequirement {
                        let required = declaration(of: requirement)
                        let own = (membersByPath[path]?[name] ?? []).filter {
                            declaration(of: $0).labelSignature == required.labelSignature
                        }
                        let defaults = members.filter {
                            !symbols[$0].isRequirement && declaration(of: $0).labelSignature == required.labelSignature
                        }
                        for implementation in own + defaults where seen.insert([implementation, requirement]).inserted {
                            let symbol = symbols[implementation]
                            appendEdge(
                                source: implementation,
                                target: requirement,
                                candidates: [],
                                relation: .implements,
                                basis: Blueprint.Basis(.qualified),
                                site: Blueprint.Site(path: symbol.path, line: symbol.line, column: symbol.column),
                                name: symbol.name,
                                file: symbol.file,
                                context: symbol.declaration
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: recording

    mutating func appendEdge(
        source: Int?,
        target: Int?,
        candidates: [Int],
        relation: Blueprint.Relation,
        basis: Blueprint.Basis,
        site: Blueprint.Site,
        name: String,
        file: Int,
        context: Int?
    ) {
        edges.append(
            Blueprint.Edge(
                id: edges.count,
                source: source,
                target: target,
                candidates: candidates,
                relation: relation,
                basis: basis,
                site: site,
                name: name,
                file: file,
                context: context
            )
        )
        statistics.edges[basis.kind.rawValue, default: 0] += 1
    }

    mutating func record(
        _ resolution: Resolution,
        for occurrence: Blueprint.Occurrence,
        file f: Int
    ) {
        let facts = files[f]
        let site = Blueprint.Site(path: facts.path, line: occurrence.line, column: occurrence.column)
        var source: Int?
        if let context = occurrence.context {
            if facts.declarations[context].kind == .extension_ {
                source = extensionTargets[f]?[context]
            } else {
                source = symbolByDeclaration[f][context]
            }
        }

        func relation(for target: Int?) -> Blueprint.Relation {
            switch occurrence.shape {
            case .attribute:
                return .annotates
            case .extended:
                return .extends
            case .inheritance:
                if let target, symbols[target].kind == .classType {
                    return .inherits
                }
                return .conforms
            default:
                return occurrence.callLabels != nil ? .calls : .references
            }
        }

        switch resolution {
        case .local:
            statistics.local += 1
        case .external:
            statistics.external += 1
        case let .resolved(target, kind):
            appendEdge(
                source: source, target: target, candidates: [], relation: relation(for: target),
                basis: Blueprint.Basis(kind), site: site, name: occurrence.name, file: f, context: occurrence.context
            )
        case let .dispatch(requirement):
            appendEdge(
                source: source, target: requirement, candidates: [], relation: relation(for: requirement),
                basis: Blueprint.Basis(.dispatch), site: site, name: occurrence.name, file: f, context: occurrence.context
            )
        case let .candidates(ids):
            appendEdge(
                source: source, target: nil, candidates: ids, relation: relation(for: nil),
                basis: Blueprint.Basis(.candidates), site: site, name: occurrence.name, file: f, context: occurrence.context
            )
        case let .unresolved(reason, ids):
            guard !ids.isEmpty else {
                statistics.external += 1
                return
            }
            appendEdge(
                source: source, target: nil, candidates: ids, relation: relation(for: nil),
                basis: Blueprint.Basis(.unresolved, reason: reason), site: site, name: occurrence.name,
                file: f, context: occurrence.context
            )
        }
    }

    // MARK: lookups

    func declaration(of symbol: Int) -> Declaration {
        let s = symbols[symbol]
        return files[s.file].declarations[s.declaration]
    }

    func fullPath(_ symbol: Int) -> String {
        let s = symbols[symbol]
        return s.ownerPath.isEmpty ? s.name : s.ownerPath + "." + s.name
    }

    func visibleModules(file f: Int) -> Set<String> {
        var visible = Set(files[f].imports)
        visible.insert(files[f].module)
        return visible
    }

    func members(
        of path: String,
        named name: String,
        file f: Int
    ) -> [Int] {
        guard let found = membersByPath[path]?[name] else { return [] }
        let visible = visibleModules(file: f)
        let filtered = found.filter { visible.contains(symbols[$0].module) }
        return filtered.isEmpty ? found : filtered
    }

    func inheritedMembers(
        of path: String,
        named name: String,
        file f: Int
    ) -> [Int] {
        let own = members(of: path, named: name, file: f)
        if !own.isEmpty {
            return own
        }
        for supertype in supertypes[path] ?? [] {
            let found = members(of: fullPath(supertype), named: name, file: f)
            if !found.isEmpty {
                return found
            }
        }
        return []
    }

    func allNamed(_ name: String) -> [Int] {
        symbolsByName[name] ?? []
    }

    // MARK: resolution

    func resolve(
        _ occurrence: Blueprint.Occurrence,
        file f: Int
    ) -> Resolution {
        let labels = occurrence.callLabels
        switch occurrence.shape {
        case .implicitMember:
            // `.name` can only be a static member, an enum case or an initializer.
            let candidates = memberCandidates(named: occurrence.name).filter {
                let d = declaration(of: $0)
                return d.isStatic || d.kind == .enumCase || d.kind == .initializer
            }
            return .unresolved("implicit member", candidates)
        case .member:
            guard let receiver = occurrence.receiver else {
                return .external
            }
            return resolveMember(
                occurrence.name,
                receiver: receiver,
                file: f,
                scope: occurrence.scope,
                context: occurrence.context,
                labels: labels,
                trailing: occurrence.trailingClosure
            )
        case .type, .inheritance, .extended, .attribute:
            if let target = resolveType(occurrence.name, file: f, scope: occurrence.scope, context: occurrence.context) {
                return .resolved(target, .lexical)
            }
            if isGenericParameter(occurrence.name, file: f, scope: occurrence.scope, context: occurrence.context) {
                return .local
            }
            return .external
        case .bare:
            return resolveBare(
                occurrence.name,
                file: f,
                scope: occurrence.scope,
                context: occurrence.context,
                labels: labels,
                trailing: occurrence.trailingClosure
            )
        }
    }

    func memberCandidates(named name: String) -> [Int] {
        allNamed(name).filter { !symbols[$0].ownerPath.isEmpty }
    }

    func isGenericParameter(
        _ name: String,
        file f: Int,
        scope: Int,
        context: Int?
    ) -> Bool {
        let facts = files[f]
        if let context, facts.declarations[context].genericParameters.contains(where: { $0.name == name }) {
            return true
        }
        var current: Int? = scope
        while let s = current {
            if let owner = facts.scopes[s].owner,
               facts.declarations[owner].genericParameters.contains(where: { $0.name == name }) {
                return true
            }
            current = facts.scopes[s].parent
        }
        return false
    }

    func genericConstraint(
        _ name: String,
        file f: Int,
        scope: Int,
        context: Int?
    ) -> String? {
        let facts = files[f]
        var owners: [Int] = []
        if let context {
            owners.append(context)
        }
        var current: Int? = scope
        while let s = current {
            if let owner = facts.scopes[s].owner {
                owners.append(owner)
            }
            current = facts.scopes[s].parent
        }
        for owner in owners {
            if let parameter = facts.declarations[owner].genericParameters.first(where: { $0.name == name }) {
                return parameter.constraint
            }
        }
        return nil
    }

    func resolveBare(
        _ name: String,
        file f: Int,
        scope: Int,
        context: Int?,
        labels: [String]?,
        trailing: Bool
    ) -> Resolution {
        let facts = files[f]
        if isGenericParameter(name, file: f, scope: scope, context: context) {
            return .local
        }
        var current: Int? = scope
        while let s = current {
            if locals[f][s]?[name] != nil {
                return .local
            }
            let sc = facts.scopes[s]
            if let owner = sc.owner {
                let d = facts.declarations[owner]
                if sc.kind == .function || sc.kind == .accessor || sc.kind == .closure,
                   d.parameters.contains(where: { $0.name == name }) {
                    return .local
                }
                if d.kind == .enumCase || d.kind.isCallable, d.parameters.contains(where: { $0.name == name }) {
                    return .local
                }
                if let path = d.memberPath?.joined(separator: ".") {
                    let found = inheritedMembers(of: path, named: name, file: f)
                    if !found.isEmpty {
                        return narrow(found, labels: labels, trailing: trailing, base: .lexical)
                    }
                    if let nested = typesByPath[path + "." + name], !nested.isEmpty {
                        return narrow(nested, labels: labels, trailing: trailing, base: .lexical)
                    }
                }
            }
            current = sc.parent
        }
        if let context, files[f].declarations[context].parameters.contains(where: { $0.name == name }) {
            return .local
        }
        var found = topLevel[facts.module]?[name] ?? []
        if found.isEmpty {
            for module in facts.imports where module != facts.module {
                found += topLevel[module]?[name] ?? []
            }
        }
        if found.isEmpty {
            return .external
        }
        return narrow(found, labels: labels, trailing: trailing, base: .lexical)
    }

    func resolveMember(
        _ name: String,
        receiver: Blueprint.Receiver,
        file f: Int,
        scope: Int,
        context: Int?,
        labels: [String]?,
        trailing: Bool
    ) -> Resolution {
        switch receiver {
        case .selfValue, .selfType:
            guard let path = enclosingTypePath(file: f, scope: scope, context: context) else {
                return .unresolved("self outside a type", memberCandidates(named: name))
            }
            return lookup(name, inPath: path, typeSymbol: typesByPath[path]?.first, file: f, labels: labels, trailing: trailing)
        case .superValue:
            return .unresolved("super", memberCandidates(named: name))
        case let .dollar(token):
            return .unresolved(token, memberCandidates(named: name))
        case let .constructed(typeName):
            if let type = resolveType(typeName, file: f, scope: scope, context: context) {
                return lookup(name, inPath: fullPath(type), typeSymbol: nil, file: f, labels: labels, trailing: trailing)
            }
            return externalMember(name, on: typeName, file: f, labels: labels, trailing: trailing)
        case .expression:
            return .unresolved("receiver", memberCandidates(named: name))
        case let .name(receiverName):
            if receiverName.first?.isUppercase == true {
                if let type = resolveType(receiverName, file: f, scope: scope, context: context) {
                    if typesByPath[fullPath(type) + "." + name] != nil {
                        let nested = typesByPath[fullPath(type) + "." + name] ?? []
                        return narrow(nested, labels: labels, trailing: trailing, base: .qualified)
                    }
                    return lookup(name, inPath: fullPath(type), typeSymbol: type, file: f, labels: labels, trailing: trailing)
                }
                if moduleNames.contains(receiverName) {
                    let found = topLevel[receiverName]?[name] ?? []
                    return found.isEmpty ? .external : narrow(found, labels: labels, trailing: trailing, base: .qualified)
                }
                return externalMember(name, on: receiverName, file: f, labels: labels, trailing: trailing)
            }
            guard let typeText = valueType(of: receiverName, file: f, scope: scope, context: context) else {
                return .unresolved("receiver type", memberCandidates(named: name))
            }
            guard let typeName = Self.normalizedTypeName(typeText) else {
                return .unresolved("receiver type", memberCandidates(named: name))
            }
            if isGenericParameter(typeName, file: f, scope: scope, context: context) {
                if let constraint = genericConstraint(typeName, file: f, scope: scope, context: context),
                   let constraintName = Self.normalizedTypeName(constraint),
                   let type = resolveType(constraintName, file: f, scope: scope, context: context) {
                    return lookup(name, inPath: fullPath(type), typeSymbol: type, file: f, labels: labels, trailing: trailing)
                }
                return .unresolved("generic receiver", memberCandidates(named: name))
            }
            if let type = resolveType(typeName, file: f, scope: scope, context: context) {
                return lookup(name, inPath: fullPath(type), typeSymbol: type, file: f, labels: labels, trailing: trailing)
            }
            return externalMember(name, on: typeName, file: f, labels: labels, trailing: trailing)
        }
    }

    func externalMember(
        _ name: String,
        on typeName: String,
        file f: Int,
        labels: [String]?,
        trailing: Bool
    ) -> Resolution {
        let found = members(of: typeName, named: name, file: f)
        if !found.isEmpty {
            return narrow(found, labels: labels, trailing: trailing, base: .qualified)
        }
        return .unresolved("external \(typeName)", [])
    }

    func lookup(
        _ name: String,
        inPath path: String,
        typeSymbol: Int?,
        file f: Int,
        labels: [String]?,
        trailing: Bool
    ) -> Resolution {
        let found = inheritedMembers(of: path, named: name, file: f)
        guard !found.isEmpty else {
            return .unresolved("no member \(name) on \(path)", memberCandidates(named: name))
        }
        let result = narrow(found, labels: labels, trailing: trailing, base: .qualified)
        let receiverIsProtocol = typeSymbol.map { symbols[$0].kind == .protocolType } ?? false
        if receiverIsProtocol, case let .resolved(target, _) = result, symbols[target].isRequirement {
            return .dispatch(target)
        }
        return result
    }

    func narrow(
        _ found: [Int],
        labels: [String]?,
        trailing: Bool,
        base: Blueprint.BasisKind
    ) -> Resolution {
        let unique = Array(Set(found)).sorted()
        if unique.count == 1 {
            return .resolved(unique[0], base)
        }
        if let labels {
            let matching = unique.filter { matches(symbol: $0, labels: labels, trailing: trailing) }
            if matching.count == 1 {
                return .resolved(matching[0], .labels)
            }
            if matching.count > 1 {
                let concrete = matching.filter { !symbols[$0].isRequirement }
                if concrete.count == 1 {
                    return .resolved(concrete[0], .labels)
                }
                return .candidates(matching)
            }
        }
        let types = unique.filter { symbols[$0].kind.isTypeLike }
        if types.count == 1, labels == nil {
            return .resolved(types[0], base)
        }
        return .candidates(unique)
    }

    func matches(
        symbol: Int,
        labels: [String],
        trailing: Bool
    ) -> Bool {
        let d = declaration(of: symbol)
        guard d.kind.isCallable else {
            return d.kind.isTypeLike || (d.kind.isValue && labels.isEmpty)
        }
        var index = 0
        var params = d.parameters
        if trailing, let last = params.last, index <= labels.count {
            if labels.count < params.filter({ !$0.hasDefault }).count {
                params.removeLast()
                _ = last
            }
        }
        for param in params {
            if index < labels.count, labels[index] == param.label {
                index += 1
            } else if param.hasDefault {
                continue
            } else {
                return false
            }
        }
        return index == labels.count
    }

    func enclosingTypePath(
        file f: Int,
        scope: Int,
        context: Int?
    ) -> String? {
        let facts = files[f]
        var current: Int? = scope
        while let s = current {
            if let owner = facts.scopes[s].owner, let path = facts.declarations[owner].memberPath {
                return path.joined(separator: ".")
            }
            current = facts.scopes[s].parent
        }
        if let context {
            let d = facts.declarations[context]
            if !d.owner.isEmpty {
                return d.owner.joined(separator: ".")
            }
        }
        return nil
    }

    /// The spelled type of a value named `name` where it is used.
    func valueType(
        of name: String,
        file f: Int,
        scope: Int,
        context: Int?
    ) -> String? {
        let facts = files[f]
        if let context, let parameter = facts.declarations[context].parameters.first(where: { $0.name == name }) {
            return parameter.type
        }
        var current: Int? = scope
        while let s = current {
            if let local = locals[f][s]?[name] {
                let d = facts.declarations[local]
                return d.typeText ?? d.inferredType
            }
            let sc = facts.scopes[s]
            if let owner = sc.owner {
                let d = facts.declarations[owner]
                if let parameter = d.parameters.first(where: { $0.name == name }) {
                    return parameter.type
                }
                if let path = d.memberPath?.joined(separator: ".") {
                    let found = inheritedMembers(of: path, named: name, file: f)
                    if let first = found.first {
                        let member = declaration(of: first)
                        return member.typeText ?? member.inferredType
                    }
                }
            }
            current = sc.parent
        }
        var found = topLevel[facts.module]?[name] ?? []
        for module in facts.imports where found.isEmpty {
            found = topLevel[module]?[name] ?? []
        }
        if let first = found.first {
            let d = declaration(of: first)
            return d.typeText ?? d.inferredType
        }
        return nil
    }

    /// Resolve a spelled type name to a type symbol, following one alias hop.
    func resolveType(
        _ text: String,
        file f: Int,
        scope: Int,
        context: Int?,
        depth: Int = 0
    ) -> Int? {
        guard depth < 4, let name = Self.normalizedTypeName(text) else { return nil }
        let parts = name.split(separator: ".").map(String.init)
        guard let first = parts.first else { return nil }
        let facts = files[f]

        var current: Int?
        var scopeCursor: Int? = scope
        while let s = scopeCursor, current == nil {
            if let owner = facts.scopes[s].owner, let path = facts.declarations[owner].memberPath?.joined(separator: ".") {
                if let nested = typesByPath[path + "." + first]?.first {
                    current = nested
                } else if path.split(separator: ".").last.map(String.init) == first, let own = typesByPath[path]?.first {
                    current = own
                }
            }
            scopeCursor = facts.scopes[s].parent
        }
        if current == nil {
            let visible = visibleModules(file: f)
            let candidates = (typesByPath[first] ?? []).filter { symbols[$0].ownerPath.isEmpty }
            current = candidates.first(where: { symbols[$0].module == facts.module })
                ?? candidates.first(where: { visible.contains(symbols[$0].module) })
        }
        var rest = parts.dropFirst()
        if current == nil, moduleNames.contains(first), let second = rest.first {
            current = (typesByPath[second] ?? []).first(where: { symbols[$0].module == first })
            rest = rest.dropFirst()
        }
        guard var resolved = current else { return nil }
        for part in rest {
            guard let nested = typesByPath[fullPath(resolved) + "." + part]?.first else { return nil }
            resolved = nested
        }
        if symbols[resolved].kind == .typeAlias, let target = declaration(of: resolved).typeText {
            return resolveType(target, file: symbols[resolved].file, scope: declaration(of: resolved).scope, context: nil, depth: depth + 1)
                ?? resolved
        }
        return resolved
    }

    /// `some Shelving` → `Shelving`; `Item?` → `Item`; `Box<Item>` → `Box`; `[Item]` → nil.
    static func normalizedTypeName(_ text: String) -> String? {
        var s = Substring(text.trimmingSpaces())
        for prefix in ["some ", "any ", "inout ", "borrowing ", "consuming ", "sending ", "@escaping ", "@Sendable "] {
            while s.hasPrefix(prefix) {
                s = s.dropFirst(prefix.count)
            }
        }
        while let last = s.last, last == "?" || last == "!" {
            s = s.dropLast()
        }
        if s.first == "(", s.last == ")" {
            let inner = s.dropFirst().dropLast()
            if !inner.contains(","), !inner.contains("->") {
                return normalizedTypeName(String(inner))
            }
            return nil
        }
        if s.first == "[" {
            return nil
        }
        if let angle = s.firstIndex(of: "<") {
            s = s[..<angle]
        }
        let name = String(s).trimmingSpaces()
        guard let first = name.unicodeScalars.first, first.properties.isAlphabetic || first == "_" else {
            return nil
        }
        return name
    }
}
