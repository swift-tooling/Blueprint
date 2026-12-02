import Blueprint
import TestFlows

/// One fixture per row of the proposal's construct table: what the walker and
/// the linker do with each Swift construct, and the basis they give it.
enum ConstructFlows {
    static let strings = """
    struct A { func f() {} }
    struct B { static func g() {} }
    struct C { static func h() {} }
    let plain = "A.f() is text, not a call"
    let mixed = "value \\(A().f()) end"
    let raw = #"raw \\#(B.g()) "quoted" A.f()"#
    let multi = \"\"\"
        A.f() inside text
        \\(C.h())
        \"\"\"
    /* outer /* nested A.f() */ still A.f() */
    """

    static let shadowing = """
    struct S {
        var value = 0
        func local() {
            let value = 1
            _ = value
        }
        func member() {
            _ = value
        }
        func parameter(value: Int) {
            _ = value
        }
    }
    """

    static let implicit = """
    enum Mode { case fast, slow }
    struct Config { var mode: Mode }
    func run(_ mode: Mode) {}
    func all(_ modes: [Mode]) {}
    func pick() -> Mode {
        return .fast
    }
    func pickIf(_ xs: [Int]) -> Mode {
        if xs.contains(where: { $0 > 0 }) {
            return .slow
        }
        return .fast
    }
    func go(m: Mode) {
        run(.fast)
        _ = m == .slow
        switch m {
        case .fast:
            break
        case .slow, .fast:
            break
        }
        all([.slow, .fast])
        _ = Config(mode: .slow)
        if case .slow = m {}
        let x = .fast
        var list: [Mode] = []
        list.append(.slow)
        let table: [String: Mode] = ["f": .fast]
        _ = m == .fast ? Mode.slow : .fast
    }
    func choose(_ b: Bool) -> Mode {
        return b ? .fast : .slow
    }
    func kinds() -> [Mode] {
        return [.slow]
    }
    extension UInt8 {
        static let dot: UInt8 = 0x2E
    }
    func isDot(_ c: UInt8) -> Bool {
        c == .dot
    }
    func both(_ r: Mode?) {
        switch r {
        case let .some(a), let .none:
            break
        }
    }
    """

    static let alias = """
    struct Real { func go() {} }
    typealias Nick = Real
    func use(_ n: Nick) {
        n.go()
    }
    """

    static let casePattern = """
    enum Result { case found(Int), missing }
    func value() -> Int { 0 }
    func read(_ r: Result) -> Int {
        switch r {
        case let .found(value):
            return value
        case .missing:
            return value()
        }
    }
    """

    static let chains = """
    struct Scope { var owner: Int? }
    struct Facts { var scopes: [Scope] }
    struct Store {
        var facts: Facts
        func owner(_ s: Int) -> Int? {
            let f = facts
            for scope in f.scopes {
                _ = scope.owner
            }
            return facts.scopes[s].owner
        }
    }
    """

    static let bindings = """
    struct Item { var name: String; static let empty = Item(name: "") }
    struct Box {
        var items: [Item]
        var spare: Item?
        init(items: [Item]) { self.items = items; self.spare = nil }
        func run(extra: Item?) {
            for (i, item) in items.enumerated() {
                _ = item.name
                _ = i
            }
            guard let spare else { return }
            _ = spare.name
            if let extra {
                _ = extra.name
            }
            let made = Box(items: [.empty])
            _ = made
        }
    }
    """

    static let closures = """
    enum Kind { case a, b }
    struct Edge { var weight: Int; var kind: Kind }
    func label(kind: Kind) -> String { "" }
    struct Graph {
        var edges: [Edge]
        func run(flag: Bool) {
            _ = edges.map { $0.weight }
            _ = edges.filter { edge in edge.weight > 0 }
            _ = edges.sorted { a, b in a.weight < b.weight }
            _ = edges.first(where: { $0.kind == .a })
            _ = edges.reduce(0) { total, e in total + e.weight }
            _ = label(kind: flag ? .a : .b)
        }
    }
    extension Outer.Inner {}
    struct Outer { struct Inner {} }
    struct Tuples {
        func run(table: [Int: [Edge]], k: Int, kind: Kind) -> String {
            let layout: [(String, Kind)] = [("x", .a), ("y", .b)]
            _ = layout
            func add(role: Kind) {}
            add(role: .b)
            _ = (table[k] ?? []).sorted { $0.weight < $1.weight }
            let base: [Kind] = []
            _ = base + [.a]
            let picked = k > 0 ? Kind.a : kind
            _ = picked == .b
            switch ("s", kind) {
            case ("t", .b): return ""
            default: return ""
            }
        }
    }
    extension UInt8 { static let lessThan: UInt8 = 0x3C }
    struct Words {
        var required: Edge
        func hunks(n: Int) -> [Edge] { [] }
        func slices(edges: [Edge]) {
            let hunks = hunks(n: 1)
            for hunk in hunks {
                _ = hunk.weight
            }
            for e in edges[0..<1] {
                _ = e.kind
            }
        }
        static func make() -> Self {
            return .init(required: Edge(weight: 0, kind: .a))
        }
        func nodes(edges: [Edge]) -> [Edge] {
            edges.map { e -> Edge in
                return .init(weight: 1, kind: .b)
            }
        }
        var label: Kind {
            switch required.kind {
            case .a: .b
            case .b: .a
            }
        }
        func pairs() -> (edges: [Edge], done: Bool) { ([], true) }
        func newline(edges: [Edge]) {
            _ = edges.compactMap {
                item in
                item.weight
            }
            for pe in pairs().edges {
                _ = pe.kind
            }
        }
        func nilBranch(edges: [Edge], ok: Bool) {
            let chosen = ok ? edges[0] : nil
            _ = chosen?.kind
            _ = edges.map { written -> Int in
                written.weight
            }
        }
        func optionals(one: Edge?, many: [Edge]?) {
            _ = one.map { $0.weight }
            _ = many?.map { $0.kind }
        }
        func shadow(edges: [Edge]) {
            let edges = edges.filter { $0.weight > 0 }
            for edge in edges {
                _ = edge.kind
            }
        }
        func scan(_ s: String, edges: [Edge]) {
            let required = self.required
            _ = required.weight
            for ch in s.utf8 {
                _ = ch == .lessThan
            }
            _ = edges.enumerated().map { i, e in e.weight + i }
        }
    }
    """

    static let protocols = """
    struct Name: ExpressibleByStringLiteral {
        init(_ raw: String) {}
        init(stringLiteral value: String) {}
    }
    protocol Command {
        static func parts() -> [Int]
    }
    extension Command {
        static func parts() -> [Int] { [] }
        static func spec() -> [Int] {
            _ = Name("x")
            return parts()
        }
    }
    struct Runner {
        func value() -> Int { 0 }
        func run(raw: String, root: any Command.Type) {
            let value = value()
            _ = value
            _ = Name(raw)
            _ = root.parts()
        }
        func pick<V>(_ v: V) -> [Int] where V: Command {
            V.parts()
        }
    }
    struct Parser { init(_ body: (String) -> Int) {} }
    protocol Providing { associatedtype Payload }
    protocol Parsed: Providing {
        init(payload: Payload)
    }
    struct Box {
        var handler: Int?
        static var parser: Parser {
            .init { raw in 0 }
        }
        func go(flag: Bool) {
            if flag,
               let handler {
                _ = handler
            }
        }
    }
    struct Row { enum Kind { case head, body }; var kind: Kind; var text: String }
    struct Outer<T> { struct Inner { static func make() {} } }
    struct Table {
        var rows: [Row] = []
        mutating func add(flag: Bool, options: Row = .init(kind: .head, text: "")) {
            rows.append(.init(kind: .body, text: "x"))
            Outer<Int>.Inner.make()
            let k: Row.Kind = flag
                ? .head
                : .body
            _ = k
        }
    }
    protocol Grouped { func group() }
    protocol Resolving { func resolve() }
    struct Mixer {
        func mix<V: Grouped & Resolving>(_ v: V, raw: Any, build: () throws -> [Box]) throws {
            v.resolve()
            guard let r = raw as? any Resolving else { return }
            r.resolve()
            if let q = raw as? Resolving {
                q.resolve()
            }
            for b in try build() {
                _ = b.handler
            }
        }
    }
    """

    static let dsl = """
    @resultBuilder enum Builder { static func buildBlock(_ c: Int...) -> [Int] { c } }
    struct Name: Hashable { var raw: String }
    struct Spec { var name: Name }
    enum Param { case positional(Spec), flag(Spec, Bool) }
    enum Component { case param(Param) }
    protocol Payload { associatedtype Value }
    extension Array where Element == String {
        func trimmed() -> [String] { self }
    }
    struct Holder {
        var values: [Name: String]
        func values(for n: Name) -> String { "" }
        func make(@Builder _ build: () -> [Int]) {}
        func component(_ p: Param) -> Component { .param(p) }
        func names(_ params: [Param], specs: [Spec], lines: [String]) {
            for p in params {
                switch p {
                case .positional(let spec):
                    _ = spec.name
                case let .flag(spec, on):
                    _ = spec.name
                    _ = on
                }
            }
            _ = specs.map(\\.name)
            _ = lines.trimmed()
            _ = values[Name(raw: "")]
        }
        func payload<P: Payload>(_ p: P.Type) -> P.Value? { nil }
    }
    """

    static let memberwise = """
    struct Plain { var name: String }
    struct Custom {
        var name: String
        init(name: String) { self.name = name }
    }
    func make() {
        _ = Plain(name: "a")
        _ = Custom(name: "b")
    }
    """

    static let nested = """
    struct Outer {
        struct Inner {
            static func make() {}
        }
    }
    func build() {
        Outer.Inner.make()
    }
    """

    static let conditional = """
    #if os(macOS)
    func mac() {}
    #else
    func other() {}
    #endif
    """

    static let generic = """
    protocol P { func p() }
    func use<T: P>(_ t: T) {
        t.p()
    }
    """

    static let labels = """
    struct L {
        func label() {}
        func call(label: Int) {}
        func test() {
            call(label: 1)
        }
    }
    """

    static let accessors = """
    protocol Q {
        var y: Int { get set }
    }
    struct V {
        var x: Int {
            get { 1 }
        }
    }
    """

    static let modifiers = """
    final class K {
        class func make() -> K { K() }
        private(set) var count = 0
        public static let shared = K()
    }
    """

    static let cases = """
    enum E {
        case a, b(Int)
        func f() -> Int {
            switch self {
            case .a: return 0
            case .b: return 1
            }
        }
    }
    """

    static let externalExtension = """
    extension String {
        func shout() -> String { self }
    }
    func use() {
        let s: String = ""
        _ = s.shout()
        _ = "x".shout()
    }
    """

    static let flows: [TestFlow] = [
        TestFlow("construct-strings", tags: ["construct", "scanner"]) {
            let index = FixtureWorld.single(strings)
            let calls = index.edges.filter { $0.name == "f" }
            try Expect.equal(calls.count, 1, "only the interpolated A().f() is code")
            try Expect.equal(FixtureWorld.at(index, strings, "let mixed", "f"), "calls A.f() qualified", "interpolation")
            try Expect.equal(FixtureWorld.at(index, strings, "let raw", "g"), "calls B.g() qualified", "raw interpolation")
            try Expect.equal(FixtureWorld.at(index, strings, "\\(C.h())", "h"), "calls C.h() qualified", "multiline interpolation")
            return []
        },

        TestFlow("construct-shadowing", tags: ["construct", "scope"]) {
            let index = FixtureWorld.single(shadowing)
            let lines = shadowing.split(separator: "\n", omittingEmptySubsequences: false)
            let uses = lines.indices.filter { lines[$0].contains("_ = value") }.map { $0 + 1 }
            try Expect.equal(FixtureWorld.site(index, "m.swift", uses[0], "value"), "none", "a local shadows the member")
            try Expect.equal(FixtureWorld.site(index, "m.swift", uses[1], "value"), "references S.value lexical", "member")
            try Expect.equal(FixtureWorld.site(index, "m.swift", uses[2], "value"), "none", "a parameter shadows the member")
            return []
        },

        TestFlow("construct-implicit-member", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(implicit)
            try Expect.equal(FixtureWorld.at(index, implicit, "run(.fast)", "fast"), "references Mode.fast inferred", "argument: the parameter's type")
            try Expect.equal(FixtureWorld.at(index, implicit, "m == .slow", "slow"), "references Mode.slow inferred", "compared with a typed value")
            try Expect.equal(FixtureWorld.at(index, implicit, "case .fast:", "fast"), "references Mode.fast inferred", "switch subject")
            try Expect.equal(FixtureWorld.at(index, implicit, "case .slow, .fast", "slow"), "references Mode.slow inferred", "case list")
            try Expect.equal(FixtureWorld.at(index, implicit, "return .fast", "fast"), "references Mode.fast inferred", "return type")
            try Expect.equal(FixtureWorld.at(index, implicit, "return .slow", "slow"), "references Mode.slow inferred", "return inside an if whose condition has a closure")
            try Expect.equal(FixtureWorld.at(index, implicit, "all([.slow", "slow"), "references Mode.slow inferred", "array literal argument")
            try Expect.equal(FixtureWorld.at(index, implicit, "Config(mode: .slow)", "slow"), "references Mode.slow inferred", "memberwise argument")
            try Expect.equal(FixtureWorld.at(index, implicit, "if case .slow = m", "slow"), "references Mode.slow inferred", "if case")
            try Expect.equal(FixtureWorld.at(index, implicit, "list.append(.slow)", "slow"), "references Mode.slow inferred", "array method argument")
            try Expect.equal(FixtureWorld.at(index, implicit, "[\"f\": .fast]", "fast"), "references Mode.fast inferred", "dictionary literal value")
            try Expect.equal(FixtureWorld.at(index, implicit, "return b ? .fast", "fast"), "references Mode.fast inferred", "ternary in return")
            try Expect.equal(FixtureWorld.at(index, implicit, "return [.slow]", "slow"), "references Mode.slow inferred", "array literal returned")
            try Expect.equal(FixtureWorld.at(index, implicit, "c == .dot", "dot"), "references UInt8.dot inferred", "static on an extended external type")
            try Expect.true(
                FixtureWorld.at(index, implicit, "let x = .fast", "fast").contains("unresolved(implicit member)"),
                "no context: listed, not resolved"
            )
            try Expect.equal(FixtureWorld.at(index, implicit, "run(.fast)", "run"), "calls run(_:) lexical", "free function")
            return []
        },

        TestFlow("construct-alias", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(alias)
            try Expect.equal(FixtureWorld.at(index, alias, "n.go()", "go"), "calls Real.go() qualified", "alias followed one hop")
            try Expect.equal(
                FixtureWorld.at(index, alias, "func use", "Nick"),
                "references Nick lexical",
                "the spelled alias is the target, as SourceKit counts it"
            )
            return []
        },

        TestFlow("construct-case-pattern", tags: ["construct", "scope"]) {
            let index = FixtureWorld.single(casePattern)
            try Expect.equal(FixtureWorld.at(index, casePattern, "return value", "value"), "none", "a payload binding is local")
            try Expect.true(FixtureWorld.at(index, casePattern, "case let .found", "found").contains("Result.found"), "the case is still seen")
            return []
        },

        TestFlow("construct-chains", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(chains)
            try Expect.equal(FixtureWorld.at(index, chains, "facts.scopes[s].owner", "owner"), "references Scope.owner inferred", "member, subscript, member")
            try Expect.equal(FixtureWorld.at(index, chains, "_ = scope.owner", "owner"), "references Scope.owner inferred", "for-in element of a local's chain")
            return []
        },

        TestFlow("construct-bindings", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(bindings)
            try Expect.equal(FixtureWorld.at(index, bindings, "_ = item.name", "name"), "references Item.name inferred", "enumerated element")
            try Expect.equal(FixtureWorld.at(index, bindings, "_ = spare.name", "name"), "references Item.name qualified", "guard let shorthand over a property")
            try Expect.equal(FixtureWorld.at(index, bindings, "_ = extra.name", "name"), "references Item.name qualified", "if let shorthand over a parameter")
            try Expect.equal(FixtureWorld.at(index, bindings, "guard let spare else", "spare"), "references Box.spare lexical", "the shorthand names the property")
            try Expect.equal(FixtureWorld.at(index, bindings, "Box(items: [.empty])", "empty"), "references Item.empty inferred", "argument of a declared init")
            let calls = index.edges.filter { $0.name == "Box" && $0.relation == .calls }.compactMap { $0.target.map { index.symbols[$0].display } }
            try Expect.equal(calls, ["Box", "Box.init(items:)"], "a constructor call reaches the type and its declared init")
            return []
        },

        TestFlow("construct-closures", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(closures)
            try Expect.equal(FixtureWorld.at(index, closures, "map { $0.weight }", "weight"), "references Edge.weight inferred", "$0 of map")
            try Expect.equal(FixtureWorld.at(index, closures, "edge in edge.weight", "weight"), "references Edge.weight inferred", "named parameter of filter")
            try Expect.equal(FixtureWorld.at(index, closures, "a, b in a.weight", "weight"), "references Edge.weight inferred", "both parameters of sorted")
            try Expect.equal(FixtureWorld.at(index, closures, "$0.kind == .a", "a"), "references Kind.a inferred", "implicit member compared with $0.kind")
            try Expect.equal(FixtureWorld.at(index, closures, "total, e in", "weight"), "references Edge.weight inferred", "second parameter of reduce")
            try Expect.equal(FixtureWorld.at(index, closures, "flag ? .a : .b", "a"), "references Kind.a inferred", "ternary as an argument")
            try Expect.equal(FixtureWorld.at(index, closures, "extension Outer.Inner", "Inner"), "extends Outer.Inner lexical", "qualified extension")
            try Expect.equal(FixtureWorld.at(index, closures, "_ = required.weight", "weight"), "references Edge.weight inferred", "a contextual keyword as a local name")
            try Expect.equal(FixtureWorld.at(index, closures, "_ = edge.kind", "kind"), "references Edge.kind inferred", "a local shadowing a parameter in its own initializer")
            try Expect.equal(FixtureWorld.at(index, closures, "_ = hunk.weight", "weight"), "references Edge.weight inferred", "a local named like the method it calls")
            try Expect.equal(FixtureWorld.at(index, closures, "_ = e.kind", "kind"), "references Edge.kind inferred", "a range subscript is a slice")
            try Expect.equal(FixtureWorld.at(index, closures, "one.map { $0.weight }", "weight"), "references Edge.weight inferred", "Optional.map passes the wrapped value")
            try Expect.equal(FixtureWorld.at(index, closures, "_ = chosen?.kind", "kind"), "references Edge.kind inferred", "a conditional with a nil branch")
            try Expect.equal(FixtureWorld.at(index, closures, "written.weight", "weight"), "references Edge.weight inferred", "a closure parameter before a written result type")
            try Expect.equal(FixtureWorld.at(index, closures, "return .init(required:", "required"), "references Words.required qualified", "return .init in a -> Self function")
            try Expect.equal(FixtureWorld.at(index, closures, "case .a: .b", "b"), "references Kind.b inferred", "a switch as a getter's value")
            try Expect.equal(FixtureWorld.at(index, closures, "            item.weight", "weight"), "references Edge.weight inferred", "a closure parameter on the next line")
            try Expect.equal(FixtureWorld.at(index, closures, "_ = pe.kind", "kind"), "references Edge.kind inferred", "a labeled tuple result")
            try Expect.equal(FixtureWorld.at(index, closures, "return .init(weight: 1", "weight"), "references Edge.weight qualified", "return .init in a closure with a written result")
            try Expect.equal(FixtureWorld.at(index, closures, "many?.map { $0.kind }", "kind"), "references Edge.kind inferred", "optional chaining then map over elements")
            try Expect.equal(FixtureWorld.at(index, closures, "ch == .lessThan", "lessThan"), "references UInt8.lessThan inferred", "String.utf8 elements, known to the profile")
            try Expect.equal(FixtureWorld.at(index, closures, "i, e in e.weight", "weight"), "references Edge.weight inferred", "enumerated closure element")
            try Expect.equal(FixtureWorld.at(index, closures, "[(\"x\", .a)", "a"), "references Kind.a inferred", "tuple element of a typed array")
            try Expect.equal(FixtureWorld.at(index, closures, "add(role: .b)", "b"), "references Kind.b inferred", "argument of a local function")
            try Expect.equal(FixtureWorld.at(index, closures, "(table[k] ?? [])", "weight"), "references Edge.weight inferred", "a grouped receiver")
            try Expect.equal(FixtureWorld.at(index, closures, "base + [.a]", "a"), "references Kind.a inferred", "array concatenation")
            try Expect.equal(FixtureWorld.at(index, closures, "picked == .b", "b"), "references Kind.b inferred", "a local from a conditional")
            try Expect.equal(FixtureWorld.at(index, closures, "case (\"t\", .b)", "b"), "references Kind.b inferred", "case of a tuple switch")
            return []
        },

        TestFlow("construct-protocol-semantics", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(protocols)
            try Expect.equal(FixtureWorld.at(index, protocols, "return parts()", "parts"), "calls Command.parts() dispatch", "self call in a protocol extension is dynamic")
            let inits = index.edges.filter { $0.name == "Name" && $0.relation == .calls }.compactMap { $0.target.map { index.symbols[$0].display } }
            try Expect.equal(inits, ["Name", "Name", "Name.init(_:)"], "a literal argument coerces (no init); a variable calls init(_:)")
            try Expect.equal(FixtureWorld.at(index, protocols, "let value = value()", "value"), "calls Runner.value() lexical", "a binding is not visible in its own initializer")
            try Expect.equal(FixtureWorld.at(index, protocols, "root.parts()", "parts"), "calls Command.parts() dispatch", "a metatype receiver")
            try Expect.equal(FixtureWorld.at(index, protocols, "V.parts()", "parts"), "calls Command.parts() dispatch", "a where-clause constraint")
            try Expect.equal(FixtureWorld.at(index, protocols, "init(payload: Payload)", "Payload"), "references Providing.Payload lexical", "an inherited associated type")
            try Expect.equal(FixtureWorld.at(index, protocols, ".init { raw in 0 }", "init"), "calls Parser.init(_:) inferred", ".init in a getter")
            try Expect.equal(FixtureWorld.at(index, protocols, "let handler {", "handler"), "references Box.handler lexical", "a condition list continued on a new line")
            try Expect.equal(FixtureWorld.at(index, protocols, "v.resolve()", "resolve"), "calls Resolving.resolve() dispatch", "a protocol composition constraint")
            try Expect.equal(FixtureWorld.at(index, protocols, "r.resolve()", "resolve"), "calls Resolving.resolve() dispatch", "a cast binding")
            try Expect.equal(FixtureWorld.at(index, protocols, "q.resolve()", "resolve"), "calls Resolving.resolve() dispatch", "a cast binding before a body")
            try Expect.equal(FixtureWorld.at(index, protocols, "_ = b.handler", "handler"), "references Box.handler inferred", "calling a function-typed parameter")
            try Expect.equal(FixtureWorld.at(index, protocols, "rows.append(.init(kind: .body", "text"), "references Row.text qualified", "memberwise labels of an implicit .init")
            try Expect.equal(FixtureWorld.at(index, protocols, "options: Row = .init(", "kind"), "references Row.kind qualified", "a parameter default")
            try Expect.equal(FixtureWorld.at(index, protocols, "Outer<Int>.Inner.make()", "make"), "calls Outer.Inner.make() qualified", "generic arguments in a qualified name")
            try Expect.equal(FixtureWorld.at(index, protocols, "            : .body", "body"), "references Row.Kind.body inferred", "a ternary over lines")
            try Expect.equal(FixtureWorld.at(index, protocols, "rows.append(.init(kind: .body", "body"), "references Row.Kind.body inferred", "an argument of a memberwise .init")
            return []
        },

        TestFlow("construct-dsl", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(dsl)
            try Expect.equal(FixtureWorld.at(index, dsl, "var values: [Name: String]", "Name"), "references Name lexical", "dictionary key type")
            try Expect.equal(FixtureWorld.at(index, dsl, "@Builder _ build", "Builder"), "annotates Builder lexical", "attribute on a parameter")
            try Expect.equal(FixtureWorld.at(index, dsl, "{ .param(p) }", "param"), "calls Component.param(_:) inferred", "single-expression body")
            try Expect.equal(FixtureWorld.at(index, dsl, "case .positional(let spec)", "positional"), "calls Param.positional(_:) inferred", "case with payload binding")
            try Expect.equal(FixtureWorld.line(dsl, "_ = spec.name") > 0, true, "fixture")
            let specNames = index.edges.filter { $0.name == "name" && $0.target.map { index.symbols[$0].display } == "Spec.name" }
            try Expect.equal(specNames.count, 3, "payload bindings (both forms) and a key path reach Spec.name")
            try Expect.equal(FixtureWorld.at(index, dsl, "lines.trimmed()", "trimmed"), "calls Array.trimmed() qualified", "Array extension on [String]")
            try Expect.equal(FixtureWorld.at(index, dsl, "_ = values[Name", "values"), "references Holder.values lexical", "subscripted name: the property")
            try Expect.equal(FixtureWorld.at(index, dsl, "-> P.Value?", "Value"), "references Payload.Value qualified", "associated type through a generic parameter")
            return []
        },

        TestFlow("construct-local-types", tags: ["construct", "scope"]) {
            let source = """
            struct Step { var edge: Int }
            struct Index {
                func expand(steps: [Step]) {
                    struct Found { var path: Int; var step: Step }
                    var order: [Found] = []
                    for found in order {
                        _ = found.step.edge
                    }
                }
            }
            """
            let index = FixtureWorld.single(source)
            try Expect.false(index.symbols.contains { $0.display == "Index.path" }, "a local type's member is not the enclosing type's")
            try Expect.false(index.symbols.contains { $0.name == "Found" }, "the local type is local")
            try Expect.equal(FixtureWorld.at(index, source, "found.step.edge", "edge"), "references Step.edge inferred", "typing passes through a local type's members")
            return []
        },

        TestFlow("construct-memberwise-labels", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(memberwise)
            try Expect.equal(FixtureWorld.at(index, memberwise, "Plain(name:", "name"), "references Plain.name qualified", "label names the stored property")
            try Expect.equal(FixtureWorld.at(index, memberwise, "Custom(name:", "name"), "none", "a declared init takes the labels")
            return []
        },

        TestFlow("construct-nested", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(nested)
            try Expect.equal(
                FixtureWorld.at(index, nested, "Outer.Inner.make()", "make"),
                "calls Outer.Inner.make() qualified",
                "dotted type path"
            )
            return []
        },

        TestFlow("construct-conditional", tags: ["construct", "scanner"]) {
            let index = FixtureWorld.single(conditional)
            let names = Set(index.symbols.map(\.name))
            try Expect.true(names.contains("mac") && names.contains("other"), "both branches are extracted")
            try Expect.equal(index.edges.filter { $0.name == "os" }.count, 0, "the condition is not code")
            return []
        },

        TestFlow("construct-generic", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(generic)
            try Expect.equal(FixtureWorld.at(index, generic, "t.p()", "p"), "calls P.p() dispatch", "constraint gives dispatch")
            return []
        },

        TestFlow("construct-argument-labels", tags: ["construct", "scanner"]) {
            let index = FixtureWorld.single(labels)
            try Expect.equal(FixtureWorld.at(index, labels, "call(label: 1)", "label"), "none", "an argument label is not a reference")
            try Expect.equal(FixtureWorld.at(index, labels, "call(label: 1)", "call"), "calls L.call(label:) lexical", "the call itself")
            return []
        },

        TestFlow("construct-accessors", tags: ["construct", "scanner"]) {
            let index = FixtureWorld.single(accessors)
            let names = Set(index.edges.map(\.name))
            try Expect.false(names.contains("get") || names.contains("set"), "accessor words are not names")
            let y = try FixtureWorld.symbol(index, "Q.y")
            try Expect.true(index.symbols[y].isRequirement, "protocol property is a requirement")
            return []
        },

        TestFlow("construct-modifiers", tags: ["construct", "declarations"]) {
            let index = FixtureWorld.single(modifiers)
            let make = try FixtureWorld.symbol(index, "K.make")
            try Expect.equal(index.symbols[make].kind, .function, "class func is a function")
            let count = try FixtureWorld.symbol(index, "K.count")
            try Expect.isNil(index.symbols[count].access, "private(set) leaves the getter's access alone")
            let shared = try FixtureWorld.symbol(index, "K.shared")
            try Expect.equal(index.symbols[shared].access, .public, "access modifier")
            return []
        },

        TestFlow("construct-enum-cases", tags: ["construct", "declarations"]) {
            let index = FixtureWorld.single(ConstructFlows.cases)
            let found = index.symbols.filter { $0.kind == .enumCase }.map(\.display).sorted()
            try Expect.equal(found, ["E.a", "E.b(_:)"], "enum cases are symbols; switch cases are patterns")
            return []
        },

        TestFlow("construct-external-extension", tags: ["construct", "resolution"]) {
            let index = FixtureWorld.single(externalExtension)
            try Expect.equal(
                FixtureWorld.at(index, externalExtension, "s.shout()", "shout"),
                "calls String.shout() qualified",
                "member of an external type through a spelled type"
            )
            try Expect.equal(
                FixtureWorld.at(index, externalExtension, "\"x\".shout()", "shout"),
                "calls ?String.shout() unresolved(receiver)",
                "a literal receiver is listed, not resolved"
            )
            return []
        },
    ]
}
