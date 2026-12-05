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
        /// Found and not read (policy or permissions), relative to the root.
        public var withheld: [Workspace.Withheld] = []
        /// Milliseconds per phase of building the index (`discover`,
        /// `extract`, `link`), where measured.
        public var phases: [String: Int] = [:]
    }

    /// The linked world: symbols, edges with their basis, and lookups over both.
    struct Index: Sendable {
        public let root: String
        public let modules: [Module]
        public let files: [FileFacts]
        public let symbols: [Symbol]
        public let edges: [Edge]
        public internal(set) var statistics: Statistics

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
            files: [FileFacts],
            withheld: [Workspace.Withheld] = [],
            profile: Profile = .swift
        ) -> Index {
            var linker = Linker(files: files, modules: modules, profile: profile)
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
            statistics.withheld = withheld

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
    /// What each occurrence of the file being resolved points at, so an
    /// argument can read its callee's parameters.
    var occurrenceTargets: [Int?] = []

    /// Type-like symbols by full path ("Outer.Inner").
    var typesByPath: [String: [Int]] = [:]
    /// Members by owner path, then name.
    var membersByPath: [String: [String: [Int]]] = [:]
    var topLevel: [String: [String: [Int]]] = [:]
    var symbolsByName: [String: [Int]] = [:]
    /// Locals per file, per scope: name → declaration indices in source order.
    var locals: [[Int: [String: [Int]]]]
    /// Where the occurrence being resolved sits: a local is visible from
    /// its declaration on (`case .a(let x):` … `case .b(let x):` in one scope).
    var currentSite = (line: Int.max, column: Int.max)
    /// Type path → protocols and superclasses (symbol ids), transitive.
    var supertypes: [String: [Int]] = [:]
    /// Extension declaration → the type it extends.
    var extensionTargets: [Int: [Int: Int]] = [:]
    /// The language's data: library member types for chains.
    let profile: Blueprint.Profile
    var literalExpressible: Set<Int> = []

    init(
        files: [Blueprint.FileFacts],
        modules: [Blueprint.Module],
        profile: Blueprint.Profile
    ) {
        self.profile = profile
        self.files = files
        self.modules = modules
        self.roles = Dictionary(modules.map { ($0.name, $0.role) }, uniquingKeysWith: { first, _ in first })
        self.moduleNames = Set(modules.map(\.name))
        self.symbolByDeclaration = files.map { Array(repeating: nil, count: $0.declarations.count) }
        self.locals = files.map { facts in
            var table: [Int: [String: [Int]]] = [:]
            for (index, d) in facts.declarations.enumerated() where d.isLocal {
                table[d.scope, default: [:]][d.name, default: []].append(index)
            }
            return table
        }
    }

    // MARK: passes

    mutating func link() {
        assignSymbols()
        resolveSupertypes()
        findLiteralExpressible()
        resolveOccurrences()
        linkImplementations()
    }

    /// Types conforming to an `ExpressibleBy…Literal` protocol, in their
    /// declaration or an extension.
    mutating func findLiteralExpressible() {
        for (f, facts) in files.enumerated() {
            for (d, decl) in facts.declarations.enumerated()
            where decl.inherits.contains(where: { $0.hasPrefix("ExpressibleBy") }) {
                if decl.kind == .extension_, let target = extensionTargets[f]?[d] {
                    literalExpressible.insert(target)
                } else if let symbol = symbolByDeclaration[f][d] {
                    literalExpressible.insert(symbol)
                }
            }
        }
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
            occurrenceTargets = Array(repeating: nil, count: facts.occurrences.count)
            for (o, occurrence) in facts.occurrences.enumerated() {
                currentSite = (occurrence.line, occurrence.column)
                let resolution = resolve(occurrence, file: f)
                switch resolution {
                case let .resolved(target, _), let .dispatch(target):
                    occurrenceTargets[o] = target
                default:
                    break
                }
                record(resolution, for: occurrence, file: f)
                if let sites = occurrence.labelSites, case let .resolved(target, _) = resolution {
                    recordMemberwiseLabels(sites, type: target, occurrence: occurrence, file: f)
                } else if let sites = occurrence.labelSites, occurrence.shape == .implicitMember, occurrence.name == "init",
                          let expectation = occurrence.expectation,
                          let type = expectedType(expectation, for: occurrence, file: f), let owner = resolve(type) {
                    // `.init(kind: …)` of a struct without a fitting declared init: memberwise.
                    recordMemberwiseLabels(sites, type: owner, occurrence: occurrence, file: f)
                }
                if let labels = occurrence.callLabels, case let .resolved(target, _) = resolution {
                    recordInitializerCall(type: target, labels: labels, occurrence: occurrence, file: f)
                }
            }
        }
    }

    /// `Shelf(…)` calls one of Shelf's declared initializers: an edge to it
    /// besides the one to the type, chosen by labels.
    mutating func recordInitializerCall(
        type: Int,
        labels: [String],
        occurrence: Blueprint.Occurrence,
        file f: Int
    ) {
        guard symbols[type].kind.isNominalType, symbols[type].kind != .protocolType,
              let inits = membersByPath[fullPath(type)]?["init"], !inits.isEmpty
        else { return }
        // Labels must fit even a lone init: one declared in an extension
        // leaves the memberwise initializer in place.
        let fitting = inits.filter { matches(symbol: $0, labels: labels, trailing: occurrence.trailingClosure) }
        guard fitting.count == 1 else { return }
        // `Name("x")` on a literal-expressible type is literal coercion
        // (`init(stringLiteral:)`), which the argument's kind decides.
        if labels == ["_"], occurrence.literalArgument == true, literalExpressible.contains(type) {
            return
        }
        let initializer = fitting[0]
        let kind: Blueprint.BasisKind = inits.count > 1 ? .labels : .lexical
        var source: Int?
        if let context = occurrence.context {
            source = files[f].declarations[context].kind == .extension_
                ? extensionTargets[f]?[context]
                : symbolByDeclaration[f][context]
        }
        appendEdge(
            source: source, target: initializer, candidates: [], relation: .calls,
            basis: Blueprint.Basis(kind),
            site: Blueprint.Site(path: files[f].path, line: occurrence.line, column: occurrence.column),
            name: occurrence.name, file: f, context: occurrence.context
        )
    }

    /// `Shelf(name: n)` with no initializer declared in `struct Shelf { }`
    /// calls the memberwise initializer: each label names a stored property.
    mutating func recordMemberwiseLabels(
        _ sites: [Blueprint.LabelSite],
        type: Int,
        occurrence: Blueprint.Occurrence,
        file f: Int
    ) {
        guard symbols[type].kind == .structure else { return }
        let path = fullPath(type)
        let members = membersByPath[path] ?? [:]
        let declaresInit = (members["init"] ?? []).contains { initializer in
            let d = declaration(of: initializer)
            guard let owner = files[symbols[initializer].file].scopes[d.scope].owner else { return false }
            return files[symbols[initializer].file].declarations[owner].kind == .structure
        }
        guard !declaresInit else { return }
        let facts = files[f]
        var source: Int?
        if let context = occurrence.context {
            source = facts.declarations[context].kind == .extension_
                ? extensionTargets[f]?[context]
                : symbolByDeclaration[f][context]
        }
        for site in sites {
            let stored = (members[site.name] ?? []).filter {
                let d = declaration(of: $0)
                return (d.kind == .variable || d.kind == .constant) && !d.isStatic
            }
            guard stored.count == 1 else { continue }
            appendEdge(
                source: source, target: stored[0], candidates: [], relation: .references,
                basis: Blueprint.Basis(.qualified),
                site: Blueprint.Site(path: facts.path, line: site.line, column: site.column),
                name: site.name, file: f, context: occurrence.context
            )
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
        case let .unresolved(reason, found):
            let ids = leads(found, for: occurrence)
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
            if let expectation = occurrence.expectation,
               let type = expectedType(expectation, for: occurrence, file: f),
               let path = memberPath(of: type) {
                let found = inheritedMembers(of: path, named: occurrence.name, file: f).filter(isImplicitMember)
                if !found.isEmpty {
                    let result = narrow(found, labels: labels, trailing: occurrence.trailingClosure, base: .inferred)
                    if case .resolved = result {
                        return result
                    }
                }
                // The type is known: an initializer is one of its own (or
                // synthesized: memberwise, `rawValue`), never another type's.
                if occurrence.name == "init", resolve(type) != nil {
                    return .unresolved("implicit member", found)
                }
            }
            return .unresolved("implicit member", memberCandidates(named: occurrence.name).filter(isImplicitMember))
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
            // The edge names what is spelled: a typealias, not what it stands for.
            // `extension Outer.Inner`: the last component, through its qualifier.
            var spelled = occurrence.name
            if case let .name(qualifier)? = occurrence.receiver {
                spelled = qualifier + "." + occurrence.name
            }
            if let target = resolveType(spelled, file: f, scope: occurrence.scope, context: occurrence.context, followingAlias: false) {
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
        trailing: Bool,
        before: (line: Int, column: Int)? = nil
    ) -> Resolution {
        let facts = files[f]
        if isGenericParameter(name, file: f, scope: scope, context: context) {
            return .local
        }
        var current: Int? = scope
        while let s = current {
            if let local = local(named: name, scope: s, file: f, before: before), !isShorthandOverOuter(local, named: name, file: f) {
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
                        // Inside a protocol or its extension, `f()` on self is
                        // dynamic: the requirement, not a default implementation.
                        if typesByPath[path]?.first.map({ symbols[$0].kind == .protocolType }) == true,
                           let requirement = requirement(in: found, labels: labels, trailing: trailing) {
                            return .dispatch(requirement)
                        }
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
            guard let type = dollarType(token, file: f, scope: scope, context: context) else {
                return .unresolved(token, memberCandidates(named: name))
            }
            return member(name, on: type, base: .inferred, file: f, labels: labels, trailing: trailing)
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
                // `P.Value` with `P: Proto`: the associated type or static on the protocol.
                if isGenericParameter(receiverName, file: f, scope: scope, context: context),
                   let constraint = genericConstraint(receiverName, file: f, scope: scope, context: context),
                   let constraintName = Self.normalizedTypeName(constraint),
                   let type = resolveType(constraintName, file: f, scope: scope, context: context) {
                    if let nested = typesByPath[fullPath(type) + "." + name], !nested.isEmpty {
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
            guard let value = valueType(of: receiverName, file: f, scope: scope, context: context) else {
                return .unresolved("receiver type", memberCandidates(named: name))
            }
            return member(name, on: value.type, base: value.inferred ? .inferred : .qualified,
                          file: f, labels: labels, trailing: trailing)
        case let .chain(steps):
            guard let type = chainType(steps, file: f, scope: scope, context: context) else {
                return .unresolved("receiver", memberCandidates(named: name))
            }
            return member(name, on: type, base: .inferred, file: f, labels: labels, trailing: trailing)
        }
    }

    /// `name` on a value of `type`. A written type that names nothing here is
    /// external; an inferred one that names nothing stays unresolved.
    func member(
        _ name: String,
        on type: TypeRef,
        base: Blueprint.BasisKind,
        file f: Int,
        labels: [String]?,
        trailing: Bool
    ) -> Resolution {
        // `A & B`: the part that declares the member.
        for part in compositionParts(of: type) where part.text != type.text {
            if let path = memberPath(of: part), !inheritedMembers(of: path, named: name, file: f).isEmpty {
                return member(name, on: part, base: base, file: f, labels: labels, trailing: trailing)
            }
        }
        if let owner = resolve(type) {
            return lookup(name, inPath: fullPath(owner), typeSymbol: owner, file: f, labels: labels, trailing: trailing, base: base)
        }
        // `[E]`, `[K: V]` and other library types this package extends.
        if let path = memberPath(of: type), !inheritedMembers(of: path, named: name, file: f).isEmpty {
            return lookup(name, inPath: path, typeSymbol: nil, file: f, labels: labels, trailing: trailing, base: base)
        }
        guard let typeName = Self.normalizedTypeName(type.text) else {
            return .unresolved("receiver type", memberCandidates(named: name))
        }
        if isGenericParameter(typeName, file: type.file, scope: type.scope, context: nil) {
            return .unresolved("generic receiver", memberCandidates(named: name))
        }
        if base == .inferred {
            let external = externalMember(name, on: typeName, file: f, labels: labels, trailing: trailing)
            if case .resolved = external {
                return external
            }
            return .unresolved("receiver type", memberCandidates(named: name))
        }
        return externalMember(name, on: typeName, file: f, labels: labels, trailing: trailing)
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
        trailing: Bool,
        base: Blueprint.BasisKind = .qualified
    ) -> Resolution {
        let found = inheritedMembers(of: path, named: name, file: f)
        guard !found.isEmpty else {
            return .unresolved("no member \(name) on \(path)", memberCandidates(named: name))
        }
        let receiverIsProtocol = typeSymbol.map { symbols[$0].kind == .protocolType } ?? false
        if receiverIsProtocol, let requirement = requirement(in: found, labels: labels, trailing: trailing) {
            return .dispatch(requirement)
        }
        let result = narrow(found, labels: labels, trailing: trailing, base: base)
        if receiverIsProtocol, case let .resolved(target, _) = result, symbols[target].isRequirement {
            return .dispatch(target)
        }
        return result
    }

    /// The one protocol requirement among `found` the labels fit, if any.
    func requirement(in found: [Int], labels: [String]?, trailing: Bool) -> Int? {
        let requirements = Array(Set(found.filter { symbols[$0].isRequirement }))
        let fitting = labels.map { l in requirements.filter { matches(symbol: $0, labels: l, trailing: trailing) } } ?? requirements
        return fitting.count == 1 ? fitting[0] : nil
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
            // An inferred receiver stays `inferred`: the labels only pick the overload.
            let chosen: Blueprint.BasisKind = base == .inferred ? .inferred : .labels
            if matching.count == 1 {
                return .resolved(matching[0], chosen)
            }
            if matching.count > 1 {
                let concrete = matching.filter { !symbols[$0].isRequirement }
                if concrete.count == 1 {
                    return .resolved(concrete[0], chosen)
                }
                return .candidates(matching)
            }
        }
        let types = unique.filter { symbols[$0].kind.isTypeLike }
        if types.count == 1, labels == nil {
            return .resolved(types[0], base)
        }
        // Not called: one property among functions of the same base name.
        if labels == nil {
            let values = unique.filter { symbols[$0].kind == .variable || symbols[$0].kind == .constant }
            if values.count == 1, unique.allSatisfy({ $0 == values[0] || symbols[$0].kind == .function }) {
                return .resolved(values[0], base)
            }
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

    /// A type as written, with the file and scope it was written in: the
    /// place its name resolves from.
    struct TypeRef {
        var text: String
        var file: Int
        var scope: Int

        func with(_ text: String) -> TypeRef {
            TypeRef(text: text, file: file, scope: scope)
        }
    }

    /// A value's type, and whether it was inferred along a chain rather than written.
    struct ValueType {
        var type: TypeRef
        var inferred: Bool
    }

    /// The type of a value named `name` where it is used: written, or
    /// inferred from the chain it was initialized from.
    func valueType(
        of name: String,
        file f: Int,
        scope: Int,
        context: Int?,
        depth: Int = 0,
        before: (line: Int, column: Int)? = nil
    ) -> ValueType? {
        let facts = files[f]
        func written(_ text: String?) -> ValueType? {
            text.map { ValueType(type: TypeRef(text: $0, file: f, scope: scope), inferred: false) }
        }
        func declared(_ d: Declaration, file df: Int) -> ValueType? {
            if let text = d.typeText ?? d.inferredType {
                return ValueType(type: TypeRef(text: text, file: df, scope: d.scope), inferred: false)
            }
            guard let steps = d.initializer,
                  // Typed as of its declaration: `let probes = probes.filter {…}`
                  // reads the outer `probes`.
                  let type = chainType(steps, file: df, scope: d.scope, context: nil, depth: depth + 1, before: (d.line, d.column))
            else { return nil }
            return ValueType(type: type, inferred: true)
        }
        if let context, let parameter = facts.declarations[context].parameters.first(where: { $0.name == name }) {
            return written(parameter.type)
        }
        var current: Int? = scope
        while let s = current {
            // `if let x {` over a property or parameter points back at the
            // outer `x`: look past it.
            if let local = local(named: name, scope: s, file: f, before: before), !isShorthandOverOuter(local, named: name, file: f) {
                return declared(facts.declarations[local], file: f)
            }
            let sc = facts.scopes[s]
            if let owner = sc.owner {
                let d = facts.declarations[owner]
                if let parameter = d.parameters.first(where: { $0.name == name }) {
                    return written(parameter.type)
                }
                if let path = d.memberPath?.joined(separator: ".") {
                    let found = inheritedMembers(of: path, named: name, file: f)
                    if let first = found.first {
                        return declared(declaration(of: first), file: symbols[first].file)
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
            return declared(declaration(of: first), file: symbols[first].file)
        }
        return nil
    }

    /// The latest local named `name` declared in `scope` before the current site.
    func local(named name: String, scope: Int, file f: Int, before: (line: Int, column: Int)? = nil) -> Int? {
        guard let declared = locals[f][scope]?[name] else { return nil }
        let limit = before.map { $0 < currentSite ? $0 : currentSite } ?? currentSite
        return declared.last { index in
            let d = files[f].declarations[index]
            let visible = d.visibleFrom.map { ($0.line, $0.column) } ?? (d.line, d.column)
            return visible <= limit && (before == nil || (d.line, d.column) < limit)
        }
    }

    /// `if let x {` where `x` is a property or parameter: the binding stands
    /// for the outer `x` (renaming it renames this), so lookups go past it.
    func isShorthandOverOuter(_ local: Int, named name: String, file f: Int) -> Bool {
        let d = files[f].declarations[local]
        return d.typeText == nil && d.initializer == [.name(name)]
    }

    // MARK: implicit members

    /// Above this many, an unresolved site's candidates are not a lead but
    /// noise: `.init(…)` or `x.count` with no known type would otherwise name
    /// every initializer or `count` in the world.
    static let candidateLimit = 12

    /// An unresolved site's candidates worth reading: labels that fit when
    /// called; none when too many remain.
    func leads(_ ids: [Int], for occurrence: Blueprint.Occurrence) -> [Int] {
        guard let labels = occurrence.callLabels else {
            return ids.count > Self.candidateLimit ? [] : ids
        }
        var candidates: [Int] = []
        for id in ids where matches(symbol: id, labels: labels, trailing: occurrence.trailingClosure) {
            candidates.append(id)
            if candidates.count > Self.candidateLimit {
                return []
            }
        }
        return candidates
    }

    func isImplicitMember(_ symbol: Int) -> Bool {
        let d = declaration(of: symbol)
        return d.isStatic || d.kind == .enumCase || d.kind == .initializer
    }

    /// The type an implicit member's context expects.
    func expectedType(
        _ expectation: Blueprint.Expectation,
        for occurrence: Blueprint.Occurrence,
        file f: Int
    ) -> TypeRef? {
        switch expectation {
        case let .value(steps), let .caseOf(steps):
            return chainType(steps, file: f, scope: occurrence.scope, context: occurrence.context)
        case .returned:
            return returnType(for: occurrence, file: f)
        case .switchValue:
            return returnType(for: occurrence, file: f)
        case .bodyValue:
            let scope = files[f].scopes[occurrence.scope]
            guard scope.kind == .function || scope.kind == .accessor || scope.forwardsResult == true
            else { return nil }
            return returnType(for: occurrence, file: f)
        case let .written(text):
            return TypeRef(text: text, file: f, scope: occurrence.scope)
        case let .argument(callee, position, label):
            guard callee < occurrenceTargets.count else { return nil }
            let call = files[f].occurrences[callee]
            if let target = occurrenceTargets[callee] {
                return parameterType(of: target, position: position, label: label, callLabels: call.callLabels ?? [])
            }
            // `.init(kind: .x)` of a struct's memberwise initializer: the property's type.
            if call.shape == .implicitMember, call.name == "init", let label,
               let outer = call.expectation, let type = expectedType(outer, for: call, file: f), let owner = resolve(type),
               symbols[owner].kind == .structure {
                return parameterType(of: owner, position: position, label: label, callLabels: call.callLabels ?? [])
            }
            // A local function: its parameters, though it is not a symbol.
            if call.receiver == nil, let local = localFunction(named: call.name, file: f, scope: call.scope) {
                return alignedParameter(in: files[f].declarations[local], file: f, position: position, label: label,
                                        callLabels: call.callLabels ?? [])
            }
            return collectionArgument(call, position: position, file: f)
        case let .element(outer):
            guard let collection = expectedType(outer, for: occurrence, file: f) else { return nil }
            if collection.text.hasSuffix("...") {
                return collection.with(String(collection.text.dropLast(3)))
            }
            return Self.elementType(of: collection.text).map(collection.with)
        case let .tupleElement(outer, position):
            if case let .tuple(chains) = outer {
                guard position < chains.count, let steps = chains[position] else { return nil }
                return chainType(steps, file: f, scope: occurrence.scope, context: occurrence.context)
            }
            guard let tuple = expectedType(outer, for: occurrence, file: f),
                  let element = Self.tupleElement(Self.unwrapped(tuple.text), position)
            else { return nil }
            return tuple.with(element)
        case .tuple:
            return nil
        case let .dictionaryValue(outer):
            guard let dictionary = expectedType(outer, for: occurrence, file: f),
                  let (_, value) = Self.dictionaryTypes(Self.unwrapped(dictionary.text))
            else { return nil }
            return dictionary.with(value)
        }
    }

    /// `items.append(.x)`, `set.contains(.x)`: the element type of a typed
    /// collection receiver.
    func collectionArgument(_ call: Blueprint.Occurrence, position: Int, file f: Int) -> TypeRef? {
        guard position == 0, ["append", "insert", "contains", "firstIndex", "lastIndex", "remove", "removeAll"].contains(call.name)
        else { return nil }
        let collection: TypeRef?
        switch call.receiver {
        case let .name(name)?:
            collection = valueType(of: name, file: f, scope: call.scope, context: call.context)?.type
        case let .chain(steps)?:
            collection = chainType(steps, file: f, scope: call.scope, context: call.context)
        default:
            collection = nil
        }
        guard let collection else { return nil }
        return Self.elementType(of: collection.text).map(collection.with)
    }

    /// The return type of the function a `return` sits in, unless a closure
    /// lies between them.
    func returnType(for occurrence: Blueprint.Occurrence, file f: Int) -> TypeRef? {
        returnType(inScope: occurrence.scope, file: f)
    }

    func returnType(inScope scope: Int, file f: Int) -> TypeRef? {
        let facts = files[f]
        var current: Int? = scope
        while let s = current {
            let sc = facts.scopes[s]
            if sc.kind == .closure {
                // `{ x -> Node in … }`: a written result type.
                if let result = sc.result {
                    return TypeRef(text: result, file: f, scope: s)
                }
                // `return xs.map { … }`: the function's result, one level in
                // (`T?` → `T`, `[T]` → `T`).
                guard sc.forwardsResult == true, let parent = sc.parent,
                      let outer = returnType(inScope: parent, file: f)
                else { return nil }
                let text = outer.text.trimmingSpaces()
                if text.hasSuffix("?") {
                    return outer.with(Self.unwrapped(text))
                }
                return Self.arrayElement(text).map(outer.with)
            }
            if let owner = sc.owner, sc.kind == .function || sc.kind == .accessor {
                let d = facts.declarations[owner]
                guard let text = d.typeText else { return nil }
                // `-> Self`: the enclosing type.
                if Self.unwrapped(text) == "Self", let path = enclosingTypePath(file: f, scope: d.scope, context: owner) {
                    return TypeRef(text: path, file: f, scope: d.scope)
                }
                return TypeRef(text: text, file: f, scope: d.scope)
            }
            current = sc.parent
        }
        return nil
    }

    /// The written type of the parameter an argument binds to.
    func parameterType(
        of callee: Int,
        position: Int,
        label: String?,
        callLabels: [String]
    ) -> TypeRef? {
        var target = callee
        var d = declaration(of: target)
        if d.kind.isNominalType {
            // `Type(…)`: a declared initializer, or the memberwise one.
            let path = fullPath(target)
            let inits = (membersByPath[path]?["init"] ?? []).filter { matches(symbol: $0, labels: callLabels, trailing: false) }
            if inits.count == 1 {
                target = inits[0]
                d = declaration(of: target)
            } else if inits.isEmpty, d.kind == .structure, let label {
                let stored = (membersByPath[path]?[label] ?? []).filter {
                    let m = declaration(of: $0)
                    return (m.kind == .variable || m.kind == .constant) && !m.isStatic
                }
                guard stored.count == 1, let text = declaration(of: stored[0]).typeText else { return nil }
                return TypeRef(text: text, file: symbols[stored[0]].file, scope: declaration(of: stored[0]).scope)
            } else {
                return nil
            }
        }
        guard d.kind.isCallable else { return nil }
        return alignedParameter(in: d, file: symbols[target].file, position: position, label: label, callLabels: callLabels)
    }

    /// Align a call's labels with a declaration's parameters, skipping
    /// defaulted ones, and return the type of the one at `position`.
    func alignedParameter(
        in d: Declaration,
        file f: Int,
        position: Int,
        label: String?,
        callLabels: [String]
    ) -> TypeRef? {
        var argument = 0
        for parameter in d.parameters {
            guard argument < callLabels.count else { return nil }
            if callLabels[argument] == parameter.label {
                if argument == position {
                    guard parameter.label == (label ?? "_") else { return nil }
                    let cleaned = parameter.type.replacingOccurrences(of: "inout ", with: "")
                    return TypeRef(text: cleaned, file: f, scope: d.body ?? d.scope)
                }
                argument += 1
            } else if !parameter.hasDefault {
                return nil
            }
        }
        return nil
    }

    /// A function declared inside a body, visible from `scope`.
    func localFunction(named name: String, file f: Int, scope: Int) -> Int? {
        var current: Int? = scope
        while let s = current {
            if let local = local(named: name, scope: s, file: f), files[f].declarations[local].kind == .function {
                return local
            }
            current = files[f].scopes[s].parent
        }
        return nil
    }

    /// `(steps: [Step], done: Bool)` → the type labeled `label`.
    static func tupleElement(labeled label: String, in text: String) -> String? {
        var position = 0
        while let element = tupleElementWithLabel(text, position) {
            if element.label == label {
                return element.type
            }
            position += 1
        }
        return nil
    }

    static func tupleElementWithLabel(_ text: String, _ position: Int) -> (label: String?, type: String)? {
        guard text.hasPrefix("("), text.hasSuffix(")") else { return nil }
        let inner = text.dropFirst().dropLast()
        var parts: [Substring] = []
        var depth = 0
        var start = inner.startIndex
        for index in inner.indices {
            switch inner[index] {
            case "(", "[", "<":
                depth += 1
            case ")", "]", ">":
                depth -= 1
            case "," where depth == 0:
                parts.append(inner[start..<index])
                start = inner.index(after: index)
            default:
                break
            }
        }
        parts.append(inner[start...])
        guard position < parts.count, parts.count > 1 else { return nil }
        let part = String(parts[position]).trimmingSpaces()
        if let colon = topLevelColon(in: Substring(part)) {
            return (String(part[..<colon]).trimmingSpaces(), String(part[part.index(after: colon)...]).trimmingSpaces())
        }
        return (nil, part)
    }

    /// `(String, ModuleRole)` → element `position`, without its label.
    static func tupleElement(_ text: String, _ position: Int) -> String? {
        guard text.hasPrefix("("), text.hasSuffix(")") else { return nil }
        let inner = text.dropFirst().dropLast()
        var parts: [Substring] = []
        var depth = 0
        var start = inner.startIndex
        for index in inner.indices {
            switch inner[index] {
            case "(", "[", "<":
                depth += 1
            case ")", "]", ">":
                depth -= 1
            case "," where depth == 0:
                parts.append(inner[start..<index])
                start = inner.index(after: index)
            default:
                break
            }
        }
        parts.append(inner[start...])
        guard position < parts.count, parts.count > 1 else { return nil }
        var part = String(parts[position]).trimmingSpaces()
        if let colon = topLevelColon(in: Substring(part)) {
            part = String(part[part.index(after: colon)...]).trimmingSpaces()
        }
        return part
    }

    // MARK: chain typing

    /// The type of a value chain such as `facts.scopes[s].owner`. Each step
    /// uses only written types: property annotations, function return types,
    /// collection element types. Nil as soon as one is missing.
    func chainType(
        _ steps: [Blueprint.ChainStep],
        file f: Int,
        scope: Int,
        context: Int?,
        depth: Int = 0,
        before: (line: Int, column: Int)? = nil
    ) -> TypeRef? {
        guard depth < 6, case let .name(head)? = steps.first else { return nil }
        var i = 1
        var current: TypeRef?
        if head == "self" || head == "Self" {
            current = enclosingTypePath(file: f, scope: scope, context: context).map { TypeRef(text: $0, file: f, scope: scope) }
        } else if head.hasPrefix("$") {
            current = dollarType(head, file: f, scope: scope, context: context, depth: depth + 1)
        } else if head.first?.isUppercase == true {
            guard let type = resolveType(head, file: f, scope: scope, context: context) else { return nil }
            current = typeRef(of: type)
            if case .call? = steps[safe: i] {
                i += 1
            }
        } else if case let .call(labels)? = steps[safe: i] {
            let (plain, trailing) = Blueprint.ChainStep.split(labels)
            let resolution = resolveBare(head, file: f, scope: scope, context: context, labels: plain, trailing: trailing, before: before)
            if case let .resolved(callee, _) = resolution {
                current = resultType(of: callee, called: true, depth: depth)
            } else if case let .candidates(ids) = resolution, let common = commonResult(of: ids, called: true, depth: depth) {
                current = common
            } else if let value = valueType(of: head, file: f, scope: scope, context: context, depth: depth + 1, before: before),
                      let result = Self.functionResult(value.type.text) {
                // `build()` with `build: () throws -> [X]`.
                current = value.type.with(result)
            } else {
                return nil
            }
            i += 1
        } else {
            current = valueType(of: head, file: f, scope: scope, context: context, depth: depth + 1, before: before)?.type
        }

        while i < steps.count, let type = current {
            switch steps[i] {
            case .name, .call:
                return nil
            case let .member(name):
                var labels: [String]?
                if case let .call(l)? = steps[safe: i + 1] {
                    labels = l
                }
                current = memberType(name, on: type, labels: labels, depth: depth)
                i += labels == nil ? 1 : 2
            case .subscript_:
                current = subscriptType(of: type)
                i += 1
            case .slice:
                // `xs[a..<b]`: a slice of the same elements.
                current = Self.arrayElement(Self.unwrapped(type.text)).map { type.with("[\($0)]") }
                i += 1
            case .element:
                current = Self.elementType(of: type.text).map(type.with)
                i += 1
            case .mapped:
                let text = type.text.trimmingSpaces()
                current = text.hasSuffix("?") ? type.with(Self.unwrapped(text)) : Self.elementType(of: text).map(type.with)
                i += 1
            case let .payload(name, position):
                current = payloadType(name, position: position, of: type)
                i += 1
            case .collected:
                current = type.with("[\(type.text)]")
                i += 1
            }
        }
        return current
    }

    /// `$0`, `$1` in a closure passed to a collection method: the element
    /// type its scope recorded for that position.
    func dollarType(_ token: String, file f: Int, scope: Int, context: Int?, depth: Int = 0) -> TypeRef? {
        guard let position = Int(token.dropFirst()) else { return nil }
        var current: Int? = scope
        while let s = current {
            let sc = files[f].scopes[s]
            if sc.kind == .closure {
                guard let parameters = sc.parameters, position < parameters.count, let steps = parameters[position] else {
                    return nil
                }
                return chainType(steps, file: f, scope: sc.parent ?? s, context: context, depth: depth + 1)
            }
            current = sc.parent
        }
        return nil
    }

    /// A type symbol as a reference that resolves from anywhere: its full path
    /// from its own declaration.
    func typeRef(of type: Int) -> TypeRef {
        let d = declaration(of: type)
        return TypeRef(text: fullPath(type), file: symbols[type].file, scope: d.scope)
    }

    /// The path members of `type` are filed under: its symbol's full path, or
    /// for a type declared elsewhere (`UInt8`) that this package extends, its
    /// name.
    func memberPath(of type: TypeRef) -> String? {
        if let owner = resolve(type) {
            return fullPath(owner)
        }
        let bare = Self.unwrapped(type.text)
        if Self.arrayElement(bare) != nil {
            return membersByPath["Array"] != nil ? "Array" : nil
        }
        if Self.dictionaryTypes(bare) != nil {
            return membersByPath["Dictionary"] != nil ? "Dictionary" : nil
        }
        guard let name = Self.normalizedTypeName(bare), membersByPath[name] != nil else { return nil }
        return name
    }

    /// `A & B` (written, or a generic parameter constrained so) → its parts.
    func compositionParts(of type: TypeRef) -> [TypeRef] {
        var text = Self.unwrapped(type.text)
        if let name = Self.normalizedTypeName(text), isGenericParameter(name, file: type.file, scope: type.scope, context: nil),
           let constraint = genericConstraint(name, file: type.file, scope: type.scope, context: nil) {
            text = constraint
        }
        for prefix in ["some ", "any "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        guard text.contains("&") else { return [] }
        return text.split(separator: "&").map { type.with(String($0).trimmingSpaces()) }
    }

    /// The type symbol a reference names, resolved where it was written.
    func resolve(_ type: TypeRef) -> Int? {
        guard let typeName = Self.normalizedTypeName(Self.unwrapped(type.text)) else { return nil }
        if isGenericParameter(typeName, file: type.file, scope: type.scope, context: nil) {
            guard let constraint = genericConstraint(typeName, file: type.file, scope: type.scope, context: nil),
                  let constraintName = Self.normalizedTypeName(constraint)
            else { return nil }
            return resolveType(constraintName, file: type.file, scope: type.scope, context: nil)
        }
        return resolveType(typeName, file: type.file, scope: type.scope, context: nil)
    }

    /// The type of `name` on a value of `type`; with `labels`, the result of calling it.
    func memberType(
        _ name: String,
        on type: TypeRef,
        labels: [String]?,
        depth: Int
    ) -> TypeRef? {
        let bare = Self.unwrapped(type.text)
        if let element = Self.arrayElement(bare) {
            switch name {
            case "first", "last", "randomElement", "min", "max", "popLast":
                return type.with(element + "?")
            case "removeFirst", "removeLast":
                return labels == nil ? nil : type.with(element)
            case "sorted", "filter", "reversed", "shuffled", "dropFirst", "dropLast", "prefix", "suffix":
                return labels == nil ? nil : type.with("[\(element)]")
            case "count":
                return type.with("Int")
            default:
                break
            }
        }
        if let (key, value) = Self.dictionaryTypes(bare) {
            switch name {
            case "keys":
                return type.with("[\(key)]")
            case "values":
                return type.with("[\(value)]")
            case "count":
                return type.with("Int")
            default:
                break
            }
        }
        // `(steps: [Step], done: Bool)`: a labeled tuple element.
        if labels == nil, bare.hasPrefix("("), let element = Self.tupleElement(labeled: name, in: bare) {
            return type.with(element)
        }
        // A library type: what the profile knows of it.
        func known() -> TypeRef? {
            guard labels == nil, let typeName = Self.normalizedTypeName(bare),
                  let text = profile.knownMembers[typeName]?[name]
            else { return nil }
            return type.with(text)
        }
        guard let path = memberPath(of: type) else {
            return localMemberType(name, on: type) ?? known()
        }
        if let nested = typesByPath[path + "." + name]?.first {
            return typeRef(of: nested)
        }
        let found = inheritedMembers(of: path, named: name, file: type.file)
        if found.isEmpty {
            return known()
        }
        let (plain, trailing) = labels.map(Blueprint.ChainStep.split) ?? ([], false)
        switch narrow(found, labels: labels == nil ? nil : plain, trailing: trailing, base: .inferred) {
        case let .resolved(member, _), let .dispatch(member):
            return resultType(of: member, called: labels != nil, depth: depth)
        case let .candidates(ids):
            return commonResult(of: ids, called: labels != nil, depth: depth)
        default:
            return nil
        }
    }

    /// Overloads the call cannot tell apart, when they all yield the same
    /// written type: `search(probes:in:)` for different generic sources.
    func commonResult(of ids: [Int], called: Bool, depth: Int) -> TypeRef? {
        let results = ids.compactMap { resultType(of: $0, called: called, depth: depth) }
        guard results.count == ids.count, let first = results.first,
              let name = Self.normalizedTypeName(Self.unwrapped(first.text)),
              results.allSatisfy({ Self.normalizedTypeName(Self.unwrapped($0.text)) == name && resolve($0) == resolve(first) })
        else { return nil }
        return first
    }

    /// A member of a type declared inside a body (`struct Found { var step:
    /// Step }` in a function): not a symbol, but typing passes through it.
    func localMemberType(_ name: String, on type: TypeRef) -> TypeRef? {
        guard let typeName = Self.normalizedTypeName(Self.unwrapped(type.text)), !typeName.contains(".") else { return nil }
        let facts = files[type.file]
        var current: Int? = type.scope
        while let s = current {
            if let declared = locals[type.file][s]?[typeName]?.last,
               facts.declarations[declared].kind.isNominalType,
               let body = facts.declarations[declared].body,
               let member = locals[type.file][body]?[name]?.last {
                let d = facts.declarations[member]
                guard let text = d.typeText ?? d.inferredType else { return nil }
                return TypeRef(text: text, file: type.file, scope: d.scope)
            }
            current = facts.scopes[s].parent
        }
        return nil
    }

    /// What using a symbol yields: a property's type, a function's return
    /// type, an initializer's type.
    func resultType(of symbol: Int, called: Bool, depth: Int) -> TypeRef? {
        let d = declaration(of: symbol)
        let s = symbols[symbol]
        let here = TypeRef(text: "", file: s.file, scope: d.scope)
        switch d.kind {
        case .initializer, .enumCase:
            guard let owner = typesByPath[s.ownerPath]?.first else { return nil }
            return typeRef(of: owner)
        case .function, .subscript_:
            guard called || d.kind == .subscript_ else { return nil }
            let text = d.typeText ?? "Void"
            // `-> Self`: the declaring type (an extension's target included).
            if Self.unwrapped(text) == "Self", !s.ownerPath.isEmpty, let owner = typesByPath[s.ownerPath]?.first {
                return typeRef(of: owner)
            }
            return here.with(text)
        case .variable, .constant:
            guard !called else { return nil }
            if let text = d.typeText ?? d.inferredType {
                if Self.unwrapped(text) == "Self", !s.ownerPath.isEmpty, let owner = typesByPath[s.ownerPath]?.first {
                    return typeRef(of: owner)
                }
                return here.with(text)
            }
            guard let steps = d.initializer else { return nil }
            return chainType(steps, file: s.file, scope: d.scope, context: nil, depth: depth + 1, before: (d.line, d.column))
        default:
            return d.kind.isNominalType ? typeRef(of: symbol) : nil
        }
    }

    /// The declared type of payload `position` of case `name` on `type`.
    func payloadType(_ name: String, position: Int, of type: TypeRef) -> TypeRef? {
        guard let path = memberPath(of: type) else { return nil }
        let cases = inheritedMembers(of: path, named: name, file: type.file).filter { declaration(of: $0).kind == .enumCase }
        guard cases.count == 1 else { return nil }
        let d = declaration(of: cases[0])
        guard position < d.parameters.count else { return nil }
        return TypeRef(text: d.parameters[position].type, file: symbols[cases[0]].file, scope: d.scope)
    }

    func subscriptType(of type: TypeRef) -> TypeRef? {
        let bare = Self.unwrapped(type.text)
        if let element = Self.arrayElement(bare) {
            return type.with(element)
        }
        if let (_, value) = Self.dictionaryTypes(bare) {
            return type.with(value + "?")
        }
        guard let path = memberPath(of: type) else { return nil }
        let found = inheritedMembers(of: path, named: "subscript", file: type.file)
        guard found.count == 1 else { return nil }
        return resultType(of: found[0], called: true, depth: 0)
    }

    /// `[E]`, `Array<E>`, `Set<E>`, `ArraySlice<E>` → `E`; `[K: V]` has no
    /// single element type here.
    static func elementType(of typeText: String) -> String? {
        let bare = unwrapped(typeText)
        if let element = arrayElement(bare) {
            return element
        }
        for prefix in ["Array<", "Set<", "ArraySlice<", "ContiguousArray<"] where bare.hasPrefix(prefix) && bare.hasSuffix(">") {
            return String(bare.dropFirst(prefix.count).dropLast())
        }
        return nil
    }

    /// `Item?`, `Item!`, `some Item` → the type itself.
    static func unwrapped(_ typeText: String) -> String {
        var s = Substring(typeText.trimmingSpaces())
        while let last = s.last, last == "?" || last == "!" {
            s = s.dropLast()
        }
        return String(s).trimmingSpaces()
    }

    /// `@escaping (A) async throws -> R` → `R`.
    static func functionResult(_ text: String) -> String? {
        var depth = 0
        var arrow: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let c = text[index]
            if c == "(" || c == "[" || c == "<" {
                depth += 1
            } else if c == ")" || c == "]" || (c == ">" && index > text.startIndex && text[text.index(before: index)] != "-") {
                depth -= 1
            } else if c == "-", depth == 0, text[index...].hasPrefix("->") {
                arrow = index
                break
            }
            index = text.index(after: index)
        }
        guard let arrow else { return nil }
        let result = String(text[text.index(arrow, offsetBy: 2)...]).trimmingSpaces()
        return result.isEmpty ? nil : result
    }

    /// `[E]` → `E`; nil for dictionaries and anything else.
    static func arrayElement(_ text: String) -> String? {
        guard text.hasPrefix("["), text.hasSuffix("]") else { return nil }
        let inner = text.dropFirst().dropLast()
        return topLevelColon(in: inner) == nil ? String(inner).trimmingSpaces() : nil
    }

    /// `[K: V]` → (K, V).
    static func dictionaryTypes(_ text: String) -> (String, String)? {
        guard text.hasPrefix("["), text.hasSuffix("]") else { return nil }
        let inner = text.dropFirst().dropLast()
        guard let colon = topLevelColon(in: inner) else { return nil }
        return (String(inner[..<colon]).trimmingSpaces(), String(inner[inner.index(after: colon)...]).trimmingSpaces())
    }

    static func topLevelColon(in text: Substring) -> Substring.Index? {
        var depth = 0
        for index in text.indices {
            switch text[index] {
            case "[", "(", "<":
                depth += 1
            case "]", ")", ">":
                depth -= 1
            case ":" where depth == 0:
                return index
            default:
                break
            }
        }
        return nil
    }

    /// Resolve a spelled type name to a type symbol, following alias hops
    /// unless `followingAlias` is false.
    func resolveType(
        _ text: String,
        file f: Int,
        scope: Int,
        context: Int?,
        followingAlias: Bool = true,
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
                } else if let inherited = (supertypes[path] ?? []).lazy.compactMap({ self.typesByPath[self.fullPath($0) + "." + first]?.first }).first {
                    // An associated type or nested type of a protocol or superclass.
                    current = inherited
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
        // `Value.Assoc` with `Value: Proto`: the associated type on the protocol.
        if current == nil, !rest.isEmpty, isGenericParameter(first, file: f, scope: scope, context: context),
           let constraint = genericConstraint(first, file: f, scope: scope, context: context),
           let constraintName = Self.normalizedTypeName(constraint) {
            current = resolveType(constraintName, file: f, scope: scope, context: context, depth: depth + 1)
        }
        if current == nil, moduleNames.contains(first), let second = rest.first {
            current = (typesByPath[second] ?? []).first(where: { symbols[$0].module == first })
            rest = rest.dropFirst()
        }
        guard var resolved = current else { return nil }
        for part in rest {
            guard let nested = typesByPath[fullPath(resolved) + "." + part]?.first else { return nil }
            resolved = nested
        }
        if followingAlias, symbols[resolved].kind == .typeAlias, let target = declaration(of: resolved).typeText {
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
        // `P.Type`, `(any P).Type`: members are looked up on P.
        for suffix in [".Type", ".Protocol", ".self"] where s.hasSuffix(suffix) {
            s = s.dropLast(suffix.count)
            while let last = s.last, last == "?" || last == "!" {
                s = s.dropLast()
            }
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
        // `Outer<T>.Inner<U>` → `Outer.Inner`.
        if s.contains("<") {
            var plain = ""
            var depth = 0
            for c in s {
                if c == "<" {
                    depth += 1
                } else if c == ">" {
                    depth -= 1
                } else if depth == 0 {
                    plain.append(c)
                }
            }
            s = Substring(plain)
        }
        let name = String(s).trimmingSpaces()
        guard let first = name.unicodeScalars.first, first.properties.isAlphabetic || first == "_" else {
            return nil
        }
        return name
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
