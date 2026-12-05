public extension Blueprint {
    /// One pass over the tokens with a stack of open scopes. Declarations are found at
    /// statement heads (after attributes and modifiers) from the profile's introducer
    /// table; every other name becomes an occurrence with its shape, receiver and call labels.
    enum Extractor {
        public static func extract(
            bytes: [UInt8],
            path: String,
            module: String,
            profile: Profile = .swift
        ) -> FileFacts {
            var walker = Walker(
                bytes: bytes,
                tokens: Scanner.scan(bytes),
                profile: profile,
                facts: FileFacts(path: path, module: module)
            )
            walker.run()
            return walker.facts
        }
    }
}

private extension UInt8 {
    static let openBrace: UInt8 = 0x7B
    static let closeBrace: UInt8 = 0x7D
    static let openParen: UInt8 = 0x28
    static let closeParen: UInt8 = 0x29
    static let openBracket: UInt8 = 0x5B
    static let closeBracket: UInt8 = 0x5D
    static let comma: UInt8 = 0x2C
    static let colon: UInt8 = 0x3A
    static let semicolon: UInt8 = 0x3B
    static let at: UInt8 = 0x40
    static let dot: UInt8 = 0x2E
    static let lessThan: UInt8 = 0x3C
    static let greaterThan: UInt8 = 0x3E
}

private struct Header {
    var attributes: [Blueprint.Attribute] = []
    var access: Blueprint.Access?
    var isStatic = false
    var isOverride = false
}

private enum TypeStop {
    case brace
    case newline
    case whereWord
    case equals
    case comma
}

private struct PendingBody {
    var kind: Blueprint.ScopeKind
    var owner: Int?
    var level: Int
}

private struct Walker {
    typealias Token = Blueprint.Token

    let bytes: [UInt8]
    let tokens: [Token]
    let profile: Blueprint.Profile
    var facts: Blueprint.FileFacts

    var i = 0
    var scopeStack: [Int] = [0]
    var groupStack: [UInt8] = []
    /// Occurrence index by name token, so an argument can name its callee.
    var occurrenceAtToken: [Int: Int] = [:]
    var groupBase: [Int] = [0]
    var atHead = true
    var pendingBody: PendingBody?
    var statementContext: (declaration: Int, scope: Int)?
    var pendingAttributeOccurrences: [Int] = []

    init(
        bytes: [UInt8],
        tokens: [Token],
        profile: Blueprint.Profile,
        facts: Blueprint.FileFacts
    ) {
        self.bytes = bytes
        self.tokens = tokens
        self.profile = profile
        self.facts = facts
    }

    // MARK: token helpers

    var count: Int { tokens.count }
    var currentScope: Int { scopeStack[scopeStack.count - 1] }
    var atGroupBase: Bool { groupStack.count == groupBase[groupBase.count - 1] }

    func text(_ k: Int) -> String {
        let t = tokens[k]
        return String(decoding: bytes[Int(t.start)..<Int(t.end)], as: UTF8.self)
    }

    func isPunct(_ k: Int, _ c: UInt8) -> Bool {
        guard k >= 0, k < count else { return false }
        let t = tokens[k]
        return t.kind == .punctuation && t.end > t.start && bytes[Int(t.start)] == c
    }

    func isIdent(_ k: Int) -> Bool {
        k >= 0 && k < count && tokens[k].kind == .identifier
    }

    func isOp(_ k: Int, _ s: String) -> Bool {
        k >= 0 && k < count && tokens[k].kind == .op && text(k) == s
    }

    func isOpenAngle(_ k: Int) -> Bool {
        k >= 0 && k < count && tokens[k].kind == .op && text(k).hasPrefix("<")
    }

    func isNewline(_ k: Int) -> Bool {
        k >= 0 && k < count && tokens[k].kind == .newline
    }

    func skipNewlines(_ k: Int) -> Int {
        var n = k
        while isNewline(n) {
            n += 1
        }
        return n
    }

    /// Index of the token closing the group opened at `open`.
    func matchingClose(_ open: Int) -> Int {
        var depth = 0
        var k = open
        while k < count {
            if tokens[k].kind == .punctuation {
                switch bytes[Int(tokens[k].start)] {
                case .openParen, .openBracket, .openBrace:
                    depth += 1
                case .closeParen, .closeBracket, .closeBrace:
                    depth -= 1
                    if depth == 0 {
                        return k
                    }
                default:
                    break
                }
            }
            k += 1
        }
        return count - 1
    }

    /// Index after the `>` closing the angle group opened at `open`.
    func skipAngles(_ open: Int) -> Int {
        var depth = 0
        var k = open
        while k < count {
            if tokens[k].kind == .op {
                let s = text(k)
                if s != "->" {
                    for c in s.utf8 {
                        if c == .lessThan {
                            depth += 1
                        } else if c == .greaterThan {
                            depth -= 1
                        }
                    }
                }
                if depth <= 0 {
                    return k + 1
                }
            } else if tokens[k].kind == .punctuation, bytes[Int(tokens[k].start)] == .openBrace {
                return k
            }
            k += 1
        }
        return k
    }

    func joinTokens(from start: Int, to end: Int) -> String {
        var out = ""
        var k = start
        while k < end, k < count {
            let t = tokens[k]
            if t.kind != .newline {
                let s = text(k)
                out += s
                if t.kind == .identifier, profile.typeWords.contains(s) || (k > 0 && isPunct(k - 1, .at)) {
                    out += " "
                }
                if t.kind == .punctuation, s == "," {
                    out += " "
                }
            }
            k += 1
        }
        return out
    }

    // MARK: scopes and context

    func currentTypePath() -> [String] {
        var path: [String] = []
        for s in scopeStack {
            guard let o = facts.scopes[s].owner else { continue }
            let d = facts.declarations[o]
            if d.kind == .extension_ {
                path = d.name.split(separator: ".").map(String.init)
            } else if d.kind.isNominalType, !d.isLocal {
                path.append(d.name)
            }
        }
        return path
    }

    func currentOwnerKind() -> Blueprint.DeclarationKind? {
        guard let o = facts.scopes[currentScope].owner else { return nil }
        return facts.declarations[o].kind
    }

    /// Inside a body at any depth: a type declared in a function is local,
    /// and so are its members (`struct Found { var path }` inside `expand`).
    func isLocalContext() -> Bool {
        var scope: Int? = currentScope
        while let s = scope {
            switch facts.scopes[s].kind {
            case .function, .accessor, .closure, .control:
                return true
            case .file:
                return false
            case .type, .extension_:
                scope = facts.scopes[s].parent
            }
        }
        return false
    }

    func contextDeclaration() -> Int? {
        var s: Int? = currentScope
        while let cur = s {
            if let sc = statementContext, sc.scope == cur {
                return sc.declaration
            }
            if let o = facts.scopes[cur].owner, !facts.declarations[o].isLocal {
                return o
            }
            s = facts.scopes[cur].parent
        }
        return nil
    }

    mutating func endStatement() {
        if let sc = statementContext, sc.scope == currentScope {
            statementContext = nil
        }
    }

    // MARK: main loop

    mutating func run() {
        facts.scopes.append(Blueprint.Scope(kind: .file, parent: nil, owner: nil, line: 1))
        while i < count {
            switch tokens[i].kind {
            case .newline:
                if atGroupBase {
                    atHead = true
                    endStatement()
                }
                i += 1
            case .punctuation:
                handlePunctuation()
            case .directive:
                handleDirective()
            case .identifier:
                handleIdentifier()
            case .string, .number, .op:
                atHead = false
                i += 1
            }
        }
        facts.lineCount = Int(tokens.last?.line ?? 0)
    }

    mutating func handlePunctuation() {
        switch bytes[Int(tokens[i].start)] {
        case .openBrace:
            openBrace()
        case .closeBrace:
            closeBrace()
        case .openParen, .openBracket:
            groupStack.append(bytes[Int(tokens[i].start)])
            atHead = false
            i += 1
        case .closeParen, .closeBracket:
            if groupStack.count > groupBase[groupBase.count - 1] {
                groupStack.removeLast()
            }
            i += 1
        case .semicolon:
            if atGroupBase {
                atHead = true
                endStatement()
            }
            i += 1
        case .at:
            if atHead, atGroupBase, parseStatementHead() {
                return
            }
            skipInlineAttribute()
        default:
            atHead = false
            i += 1
        }
    }

    mutating func openBrace() {
        var kind = Blueprint.ScopeKind.closure
        var owner: Int?
        if let pending = pendingBody, pending.level == groupStack.count {
            kind = pending.kind
            owner = pending.owner
            pendingBody = nil
        } else if let pending = pendingBody, pending.level > groupStack.count {
            pendingBody = nil
        }
        // A closure inside the condition (`if xs.contains(where: { … }) {`)
        // leaves the pending body for the brace that follows.
        let index = facts.scopes.count
        facts.scopes.append(
            Blueprint.Scope(kind: kind, parent: currentScope, owner: owner, line: Int(tokens[i].line))
        )
        if let owner, facts.declarations[owner].body == nil {
            facts.declarations[owner].body = index
        }
        scopeStack.append(index)
        groupBase.append(groupStack.count)
        i += 1
        atHead = true
        if kind == .closure {
            facts.scopes[index].parameters = closureParameters(braceAt: i - 1)
            if closureIsReturned(braceAt: i - 1) {
                facts.scopes[index].forwardsResult = true
            }
            declareClosureParameters()
        }
    }

    /// `[a..<b]`, `[a...]`, `[..<b]`: a range operator directly inside.
    func isRangeSubscript(open: Int, close: Int) -> Bool {
        var depth = 0
        var k = open + 1
        while k < close {
            if isPunct(k, .openParen) || isPunct(k, .openBracket) {
                depth += 1
            } else if isPunct(k, .closeParen) || isPunct(k, .closeBracket) {
                depth -= 1
            } else if depth == 0, tokens[k].kind == .op, text(k) == "..<" || text(k) == "..." {
                return true
            }
            k += 1
        }
        return false
    }

    func isBackslash(_ k: Int) -> Bool {
        k >= 0 && k < count && tokens[k].kind == .punctuation && bytes[Int(tokens[k].start)] == 0x5C
    }

    /// `\` at `b` starting a rootless key path passed to an element method:
    /// the element's chain (`xs.map(\.name)` → xs, element).
    func keyPathRoot(at b: Int) -> [Blueprint.ChainStep]? {
        guard let (opener, position) = enclosingOpener(before: b), isPunct(opener, .openParen), position == 0 else { return nil }
        let method = opener - 1
        guard isIdent(method), isPunct(method - 1, .dot),
              Self.elementParameters[text(method)]?.first == true,
              let receiver = chain(endingAt: method - 2, minimum: 1)
        else { return nil }
        return receiver + [.element]
    }

    /// Collection methods whose closure parameters are elements, by position.
    static let elementParameters: [String: [Bool]] = [
        "map": [true], "compactMap": [true], "flatMap": [true], "filter": [true], "forEach": [true],
        "contains": [true], "first": [true], "firstIndex": [true], "last": [true], "lastIndex": [true],
        "allSatisfy": [true], "drop": [true], "prefix": [true], "removeAll": [true], "partition": [true],
        "sorted": [true, true], "sort": [true, true], "min": [true, true], "max": [true, true],
        "reduce": [false, true],
    ]

    /// `xs.map {`, `xs.first(where: {`: the chain each closure parameter
    /// takes its value from, when the receiver is a chain.
    /// `return a.b().map {` … `}` ending the statement: the trailing
    /// closure of a mapping call that is the whole returned value.
    func closureIsReturned(braceAt b: Int) -> Bool {
        let method = b - 1
        guard isIdent(method), ["map", "compactMap", "flatMap"].contains(text(method)), isPunct(method - 1, .dot)
        else { return false }
        // The statement ends with the closure.
        var after = matchingClose(b) + 1
        while after < count, isPostfixUnwrap(after) {
            after += 1
        }
        guard after >= count || isNewline(after) || isPunct(after, .closeBrace) || isPunct(after, .semicolon)
        else { return false }
        // Back to the statement's start: only a chain (names, dots, groups,
        // `?`/`!`) between `return` and the method.
        var k = method - 1
        while k >= 0 {
            if isPunct(k, .closeParen) || isPunct(k, .closeBracket) || isPunct(k, .closeBrace) {
                guard let open = matchingOpen(k) else { return false }
                k = open - 1
                continue
            }
            if isIdent(k), text(k) == "return" {
                return true
            }
            guard isIdent(k) || isPunct(k, .dot) || isPostfixUnwrap(k) || isNewline(k) else { return false }
            k -= 1
        }
        return false
    }

    func closureParameters(braceAt b: Int) -> [[Blueprint.ChainStep]?]? {
        var method = b - 1
        if isPunct(b - 1, .closeParen), let opener = matchingOpen(b - 1) {
            // A trailing closure after arguments: `xs.reduce(0) { acc, x in`.
            method = opener - 1
        } else if !(isIdent(method) && isPunct(method - 1, .dot)) {
            // Inside the call's parentheses: `first(where: {`, `map({`.
            guard isPunct(b - 1, .openParen) || isPunct(b - 1, .colon) || isPunct(b - 1, .comma),
                  let (opener, _) = enclosingOpener(before: b), isPunct(opener, .openParen)
            else { return nil }
            method = opener - 1
        }
        guard isIdent(method), isPunct(method - 1, .dot),
              let positions = Self.elementParameters[text(method)],
              let receiver = chain(endingAt: method - 2, minimum: 1)
        else { return nil }
        // `xs.enumerated().map { i, x in`: the element is the second name.
        if positions == [true], receiver.count >= 3,
           receiver[receiver.count - 2] == .member("enumerated"), receiver[receiver.count - 1] == .call([]) {
            return [nil, Array(receiver.dropLast(2)) + [.element]]
        }
        // `x.map {` on an optional passes the wrapped value; `x?.map {` chains.
        let chained = isPostfixUnwrap(method - 2)
        let step: Blueprint.ChainStep = !chained && ["map", "flatMap"].contains(text(method)) ? .mapped : .element
        let element = receiver + [step]
        return positions.map { $0 ? element : nil }
    }

    mutating func closeBrace() {
        if scopeStack.count > 1 {
            facts.scopes[currentScope].endLine = Int(tokens[i].line)
            let base = groupBase.removeLast()
            if groupStack.count > base {
                groupStack.removeLast(groupStack.count - base)
            }
            scopeStack.removeLast()
        }
        // Closing a closure inside a condition keeps the statement's pending body.
        if let pending = pendingBody, pending.level >= groupStack.count {
            pendingBody = nil
        }
        i += 1
        atHead = atGroupBase
        if atHead {
            endStatement()
        }
    }

    mutating func handleDirective() {
        if profile.lineDirectives.contains(text(i)) {
            while i < count, tokens[i].kind != .newline {
                i += 1
            }
            atHead = true
            return
        }
        atHead = false
        i += 1
    }

    mutating func handleIdentifier() {
        // `if a,\n let x {`: a condition continued on a new line binds a pattern.
        if text(i) == "let" || text(i) == "var" {
            var p = i - 1
            while p >= 0, isNewline(p) {
                p -= 1
            }
            if p >= 0, isPunct(p, .comma), statementIsCondition(before: p) {
                atHead = false
                declarePatternLocals()
                return
            }
        }
        if atHead, atGroupBase {
            atHead = false
            if parseStatementHead() {
                return
            }
        }
        atHead = false
        let name = text(i)
        if facts.scopes[currentScope].kind == .accessor, profile.accessorWords.contains(name), !isPunct(i - 1, .dot) {
            i += 1
            return
        }
        // After a dot a keyword is a member name: `.init(…)`, `.public`, `.default`.
        if profile.keywords.contains(name), isPunct(i - 1, .dot), name != "self", name != "Type", name != "Protocol" {
            recordOccurrence(at: i, hint: .bare)
            i += 1
            return
        }
        if isHardKeyword(name) {
            if profile.controlKeywords.contains(name) {
                pendingBody = PendingBody(kind: .control, owner: nil, level: groupStack.count)
                if name == "for" {
                    declareForPattern()
                    return
                }
            }
            if name == "let" || name == "var" {
                declarePatternLocals()
                return
            }
            i += 1
            return
        }
        if isArgumentLabel(i) {
            i += 1
            return
        }
        recordOccurrence(at: i, hint: .bare)
        i += 1
    }

    /// Whether the statement holding token `p` starts with `if`, `guard` or
    /// `while` (a condition list), scanning back over its lines.
    func statementIsCondition(before p: Int) -> Bool {
        var depth = 0
        var j = p
        let limit = max(0, p - 400)
        while j >= limit {
            if isPunct(j, .closeParen) || isPunct(j, .closeBracket) || isPunct(j, .closeBrace) {
                depth += 1
            } else if isPunct(j, .openParen) || isPunct(j, .openBracket) || isPunct(j, .openBrace) {
                if depth == 0 {
                    return false
                }
                depth -= 1
            } else if depth == 0, isIdent(j), ["if", "guard", "while"].contains(text(j)) {
                return true
            } else if depth == 0, isNewline(j), j > 0, !isPunct(j - 1, .comma) {
                // A line not ending in a comma starts the statement.
                var k = j + 1
                while k < count, isNewline(k) {
                    k += 1
                }
                return isIdent(k) && ["if", "guard", "while"].contains(text(k))
            }
            j -= 1
        }
        return false
    }

    func isArgumentLabel(_ k: Int) -> Bool {
        guard isPunct(k + 1, .colon), groupStack.last == .openParen else { return false }
        return isPunct(k - 1, .openParen) || isPunct(k - 1, .comma) || isNewline(k - 1)
    }

    // MARK: locals

    mutating func addLocal(_ name: String, at k: Int, typeText: String? = nil) {
        var d = Blueprint.Declaration(
            kind: .constant,
            name: name,
            owner: [],
            scope: currentScope,
            line: Int(tokens[k].line),
            column: Int(tokens[k].column)
        )
        d.isLocal = true
        d.typeText = typeText
        facts.declarations.append(d)
    }

    /// `.name(…)` at a case pattern's paren `open`: the subject's chain and
    /// the payload position, when the subject is known.
    func payloadInitializer(parenAt open: Int, position: Int) -> [Blueprint.ChainStep]? {
        let name = open - 1
        guard isIdent(name), isPunct(name - 1, .dot) else { return nil }
        switch expectation(forImplicitAt: name) {
        case let .caseOf(steps)?, let .value(steps)?:
            return steps + [.payload(text(name), position)]
        default:
            return nil
        }
    }

    /// `x as? T`, `x as! T`, `x as T` ending an initializer that starts at
    /// `start`: the written `T`.
    func castType(in start: Int) -> String? {
        var depth = 0
        var k = start
        var cast: Int?
        while k < count {
            if depth == 0, isPunct(k, .openBrace) {
                break
            }
            if isPunct(k, .openParen) || isPunct(k, .openBracket) || isPunct(k, .openBrace) {
                depth += 1
            } else if isPunct(k, .closeParen) || isPunct(k, .closeBracket) || isPunct(k, .closeBrace) {
                if depth == 0 {
                    break
                }
                depth -= 1
            } else if depth == 0 {
                if isNewline(k) || isPunct(k, .comma) || isPunct(k, .semicolon) || (isIdent(k) && text(k) == "else") {
                    break
                }
                if isIdent(k), text(k) == "as" {
                    cast = k
                }
            }
            k += 1
        }
        guard var t = cast.map({ $0 + 1 }) else { return nil }
        if isPostfixUnwrap(t) || isOp(t, "?") || isOp(t, "!") {
            t += 1
        }
        let text = joinTokens(from: t, to: k).trimmingSpaces()
        return text.isEmpty || text.contains("{") ? nil : text
    }

    /// A binding is visible from the end of its initializer: the first
    /// `,`, `{`, `else` or line end at depth 0 after `from`.
    mutating func markVisibleAfterInitializer(_ declaration: Int, from start: Int) {
        var depth = 0
        var k = start
        while k < count {
            if isPunct(k, .openParen) || isPunct(k, .openBracket) {
                depth += 1
            } else if isPunct(k, .closeParen) || isPunct(k, .closeBracket) {
                if depth == 0 {
                    break
                }
                depth -= 1
            } else if depth == 0, isNewline(k) || isPunct(k, .comma) || isPunct(k, .openBrace) || isPunct(k, .semicolon)
                || (isIdent(k) && text(k) == "else") {
                break
            }
            k += 1
        }
        let end = min(k, count - 1)
        facts.declarations[declaration].visibleFrom = Blueprint.LabelSite(name: "", line: Int(tokens[end].line), column: Int(tokens[end].column))
    }

    /// The latest local named `name` visible from the current scope.
    func visibleLocal(named name: String) -> Int? {
        var chain: Set<Int> = []
        var current: Int? = currentScope
        while let s = current {
            chain.insert(s)
            current = facts.scopes[s].parent
        }
        return facts.declarations.indices.last {
            facts.declarations[$0].isLocal && facts.declarations[$0].name == name && chain.contains(facts.declarations[$0].scope)
        }
    }

    mutating func declarePatternLocals() {
        let start = i + 1
        var n = start
        // `case let .some(x)`, `case let Kind.pair(a, b)`: skip to the payload.
        if isPunct(n, .dot) || (isIdent(n) && isPunct(n + 1, .dot)) {
            var k = n
            while isIdent(k) && isPunct(k + 1, .dot) {
                k += 2
            }
            if isPunct(k, .dot), isIdent(k + 1) {
                k += 2
            }
            while isPunct(k, .dot), isIdent(k + 1) {
                k += 2
            }
            if isPunct(k, .openParen) {
                n = k
            }
        }
        if isIdent(n), !isHardKeyword(text(n)) {
            var typeText: String?
            if isPunct(n + 1, .colon) {
                let end = findTypeEnd(from: n + 2, stops: [.brace, .newline, .equals, .comma])
                typeText = joinTokens(from: n + 2, to: end)
            }
            let name = text(n)
            // Inside parentheses `let a,` binds a payload, not an `if let a,` shorthand.
            let inParens = groupStack.last == .openParen
            let shorthand = typeText == nil && !inParens
                && (isPunct(n + 1, .comma) || isPunct(n + 1, .openBrace) || isNewline(n + 1) || (isIdent(n + 1) && text(n + 1) == "else"))
            // `if let x {`: the same value, unwrapped; copy what the shadowed local knows.
            let shadowed = shorthand ? visibleLocal(named: name) : nil
            if shorthand, shadowed == nil {
                // `if let reason {` names the outer `reason` too.
                recordOccurrence(at: n, hint: .bare)
            }
            addLocal(name, at: n, typeText: typeText ?? shadowed.flatMap { facts.declarations[$0].typeText })
            let declared = facts.declarations.count - 1
            if isOp(n + 1, "=") || (typeText != nil && isOp(findTypeEnd(from: n + 2, stops: [.brace, .newline, .equals, .comma]), "=")) {
                // `let value = try value(…)`: the name is not yet bound in its own initializer.
                markVisibleAfterInitializer(declared, from: n + 1)
            }
            if typeText == nil, isOp(n + 1, "="), let cast = castType(in: n + 2) {
                // `if let f = x as? T`: f is a T.
                facts.declarations[declared].typeText = cast
            } else if typeText == nil, isOp(n + 1, "="), let steps = chain(startingAt: n + 2, braceEnds: true) {
                facts.declarations[declared].initializer = steps
            } else if typeText == nil, inParens, let (open, position) = enclosingOpener(before: n),
                      let steps = payloadInitializer(parenAt: open, position: position) {
                // `case .some(let x)`
                facts.declarations[declared].initializer = steps
            } else if shorthand {
                facts.declarations[declared].initializer = shadowed.map { facts.declarations[$0].initializer } ?? [.name(name)]
            }
            i = n + 1
            return
        }
        if isPunct(n, .openParen) {
            let close = matchingClose(n)
            var k = n + 1
            var position = 0
            var depth = 0
            while k < close {
                if isPunct(k, .openParen) || isPunct(k, .openBracket) {
                    depth += 1
                } else if isPunct(k, .closeParen) || isPunct(k, .closeBracket) {
                    depth -= 1
                } else if depth == 0, isPunct(k, .comma) {
                    position += 1
                }
                if isIdent(k), text(k) != "_", !isHardKeyword(text(k)), !isPunct(k + 1, .colon) {
                    addLocal(text(k), at: k)
                    // `case let .pair(a, b)`: a and b take the payload's types.
                    if depth == 0, let steps = payloadInitializer(parenAt: n, position: position) {
                        facts.declarations[facts.declarations.count - 1].initializer = steps
                    }
                }
                k += 1
            }
        }
        // Walk the case name and payload again for their occurrences.
        i = n == start ? n : start
    }

    mutating func declareForPattern() {
        var k = i + 1
        var afterColon = false
        while k < count, !isNewline(k), !isPunct(k, .openBrace) {
            if isIdent(k) {
                let w = text(k)
                if w == "in" {
                    // `for x in a.b {`: x is one element of the chain's value.
                    let declared = facts.declarations.count - 1
                    if declared >= 0, facts.declarations[declared].isLocal, isIdent(i + 1), declared == lastForLocal(from: i + 1, to: k),
                       let steps = chain(startingAt: k + 1, braceEnds: true) {
                        facts.declarations[declared].initializer = steps + [.element]
                    }
                    // `for (i, x) in a.enumerated() {`: i is the offset, x an element of a.
                    if isPunct(i + 1, .openParen), isIdent(i + 2), isPunct(i + 3, .comma), isIdent(i + 4),
                       isPunct(i + 5, .closeParen), k == i + 6,
                       let steps = chain(startingAt: k + 1, braceEnds: true), steps.count >= 3,
                       steps[steps.count - 2] == .member("enumerated"), steps[steps.count - 1] == .call([]) {
                        let element = facts.declarations.count - 1
                        if element >= 1, facts.declarations[element].name == text(i + 4), facts.declarations[element - 1].name == text(i + 2) {
                            facts.declarations[element].initializer = Array(steps.dropLast(2)) + [.element]
                            facts.declarations[element - 1].typeText = "Int"
                        }
                    }
                    break
                }
                if !afterColon, !isHardKeyword(w) {
                    addLocal(w, at: k)
                }
            } else if isPunct(k, .colon) {
                afterColon = true
            } else if isPunct(k, .comma) {
                afterColon = false
            }
            k += 1
        }
        i += 1
    }

    /// The declaration index of the single name bound by `for x in`, or nil for patterns.
    func lastForLocal(from start: Int, to inIndex: Int) -> Int? {
        var names = 0
        for k in start..<inIndex where isIdent(k) && !isHardKeyword(text(k)) {
            names += 1
        }
        guard names == 1, isIdent(start), inIndex == start + 1 else { return nil }
        return facts.declarations.count - 1
    }

    mutating func declareClosureParameters() {
        var k = i
        var depth = 0
        var inIndex: Int?
        // `compactMap {\n component in`: parameters may start on the next line.
        while k < count, isNewline(k) {
            k += 1
        }
        let first = k
        while k < count {
            let t = tokens[k]
            if t.kind == .newline, depth == 0 {
                break
            }
            if t.kind == .punctuation {
                let c = bytes[Int(t.start)]
                if c == .openBrace || c == .closeBrace {
                    break
                }
                if c == .openParen || c == .openBracket {
                    depth += 1
                } else if c == .closeParen || c == .closeBracket {
                    depth -= 1
                }
            }
            if t.kind == .identifier, depth == 0, text(k) == "in" {
                inIndex = k
                break
            }
            k += 1
        }
        guard let end = inIndex else { return }
        // `{ x -> Node in`: the closure's written result type.
        var arrow = end - 1
        while arrow > first, !isOp(arrow, "->") {
            arrow -= 1
        }
        if arrow > first, isOp(arrow, "->") {
            let result = joinTokens(from: arrow + 1, to: end).trimmingSpaces()
            if !result.isEmpty {
                facts.scopes[currentScope].result = result
            }
        }
        var j = first
        if isPunct(j, .openBracket) {
            j = matchingClose(j) + 1
        }
        let chains = facts.scopes[currentScope].parameters
        var position = 0
        while j < end {
            if isIdent(j) {
                let w = text(j)
                let next = j + 1
                // `x in`, `x, y in`, `(x: T)`, and `x -> R in` (a written result type).
                let followed = isPunct(next, .comma) || isPunct(next, .closeParen) || isPunct(next, .colon) || next == end
                    || isOp(next, "->")
                let typed = isPunct(j - 1, .colon) || isOp(j - 1, "->")
                if followed, !typed, !isHardKeyword(w) {
                    addLocal(w, at: j)
                    if !isPunct(next, .colon), let chains, position < chains.count, let steps = chains[position] {
                        facts.declarations[facts.declarations.count - 1].initializer = steps
                    }
                    position += 1
                }
            }
            j += 1
        }
    }

    // MARK: occurrences

    @discardableResult
    mutating func recordOccurrence(
        at k: Int,
        hint: Blueprint.OccurrenceShape
    ) -> Int? {
        let name = text(k)
        if name.hasPrefix("$") {
            return nil
        }
        var shape = hint
        var receiver: Blueprint.Receiver?
        if isPunct(k - 1, .dot) {
            var r = k - 2
            while r >= 0, tokens[r].kind == .newline {
                r -= 1
            }
            // `a?.b`, `a!.b`: postfix only when the mark touches both sides;
            // `c ? .x : .y` is a conditional.
            while r >= 1, tokens[r].kind == .op, text(r).allSatisfy({ $0 == "?" || $0 == "!" }),
                  tokens[r - 1].end == tokens[r].start, tokens[r].end == tokens[r + 1].start {
                r -= 1
            }
            if r < 0 {
                shape = .implicitMember
            } else {
                switch tokens[r].kind {
                case .identifier:
                    let rt = text(r)
                    switch rt {
                    case "self":
                        receiver = .selfValue
                    case "Self":
                        receiver = .selfType
                    case "super":
                        receiver = .superValue
                    default:
                        if rt.hasPrefix("$") {
                            receiver = .dollar(rt)
                        } else if isHardKeyword(rt) {
                            shape = .implicitMember
                        } else {
                            receiver = dottedReceiver(endingAt: r)
                        }
                    }
                    if receiver != nil {
                        shape = .member
                    }
                case .punctuation:
                    let c = bytes[Int(tokens[r].start)]
                    if isBackslash(r) {
                        // `\.name` in `xs.map(\.name)`: a member of the element.
                        shape = .member
                        receiver = keyPathRoot(at: r).map { .chain($0) } ?? .expression
                    } else if c == .closeParen {
                        shape = .member
                        receiver = constructedReceiver(closingAt: r)
                    } else if c == .closeBracket || c == .closeBrace {
                        shape = .member
                        receiver = .expression
                    } else {
                        shape = .implicitMember
                    }
                case .string, .number, .directive:
                    shape = .member
                    receiver = .expression
                case .op:
                    let s = text(r)
                    if s.hasSuffix(">"), s != "->" {
                        shape = .member
                        receiver = .expression
                    } else {
                        shape = .implicitMember
                    }
                case .newline:
                    shape = .implicitMember
                }
                if receiver == .expression, let steps = chain(endingAt: r) {
                    // `Outer<Int>.Inner`: a written type path, once generics are skipped.
                    let names = steps.compactMap { step -> String? in
                        switch step {
                        case let .name(n), let .member(n): return n.first?.isUppercase == true ? n : nil
                        default: return nil
                        }
                    }
                    receiver = names.count == steps.count ? .name(names.joined(separator: ".")) : .chain(steps)
                }
            }
        }

        var labels: [String]?
        var labelSites: [Blueprint.LabelSite] = []
        var trailing = false
        var literalArgument = false
        if isPunct(k + 1, .openParen) {
            let (callLabels, sites, close) = parseCallLabels(k + 1)
            labels = callLabels
            labelSites = sites
            literalArgument = isSingleLiteralArgument(k + 1)
            if isPunct(close + 1, .openBrace), pendingBody == nil {
                trailing = true
            }
        } else if isPunct(k + 1, .openBrace), pendingBody == nil, hint == .bare {
            labels = []
            trailing = true
        }

        facts.occurrences.append(
            Blueprint.Occurrence(
                name: name,
                shape: shape,
                receiver: receiver,
                callLabels: labels,
                trailingClosure: trailing,
                scope: currentScope,
                context: contextDeclaration(),
                line: Int(tokens[k].line),
                column: Int(tokens[k].column)
            )
        )
        let index = facts.occurrences.count - 1
        if !labelSites.isEmpty {
            facts.occurrences[index].labelSites = labelSites
        }
        if shape == .implicitMember {
            facts.occurrences[index].expectation = expectation(forImplicitAt: k)
        }
        if literalArgument {
            facts.occurrences[index].literalArgument = true
        }
        occurrenceAtToken[k] = index
        return index
    }

    // MARK: implicit members

    /// Where the implicit member named at token `k` (after its dot) takes its
    /// type from, read from the tokens around it.
    func expectation(forImplicitAt k: Int) -> Blueprint.Expectation? {
        var p = k - 2
        while p >= 0, isNewline(p) {
            p -= 1
        }
        guard p >= 0 else { return nil }
        if isIdent(p), text(p) == "case" {
            return caseExpectation(caseAt: p, member: k)
        }
        if isIdent(p), text(p) == "let" || text(p) == "var" {
            // `case let .a(x)`, `case let .a(x), let .b(x)`
            if isIdent(p - 1), text(p - 1) == "case" {
                return caseExpectation(caseAt: p - 1, member: k)
            }
            if isPunct(p - 1, .comma), let caseAt = caseKeyword(before: p - 1) {
                return caseExpectation(caseAt: caseAt, member: k)
            }
            return nil
        }
        return expectation(forValueAt: k - 1, before: p)
    }

    /// The expectation for a value starting at token `start` (an implicit
    /// member's dot, or a literal's `[`), whose previous token is `p`.
    func expectation(forValueAt start: Int, before p: Int) -> Blueprint.Expectation? {
        if tokens[p].kind == .op {
            switch text(p) {
            case "==", "!=", "=", "??", "~=", "+=", "+":
                if text(p) == "=", let type = annotation(before: p) {
                    return .written(type)
                }
                var l = p - 1
                while l >= 0, isNewline(l) {
                    l -= 1
                }
                return chain(endingAt: l, minimum: 1).map { .value($0) }
            case "?":
                return ternary(before: p)
            default:
                return nil
            }
        }
        if isIdent(p), text(p) == "return" {
            return .returned
        }
        guard let (opener, _) = enclosingOpener(before: start) else { return nil }
        let c = bytes[Int(tokens[opener].start)]
        if c == .openBrace {
            // `func f() -> T { .x(…) }`, `var v: T { .x }`: the body's first
            // expression is its value (single-expression body).
            if p == opener {
                return .bodyValue
            }
            // `case .a, .b:` continues a case list.
            if isPunct(p, .comma), let caseAt = caseKeyword(before: p) {
                return caseExpectation(caseAt: caseAt, member: start + 1)
            }
            // `case .a: .x` where the switch is a body's value (`var k: T { switch … }`).
            if isPunct(p, .colon), caseKeyword(before: p) != nil, switchIsBodyValue(opener: opener) {
                return .switchValue
            }
            // `cond ? .a : .b` at statement level.
            if isPunct(p, .colon) {
                return ternary(before: p)
            }
            return nil
        }
        if c == .openBracket {
            // A literal, not a subscript: nothing subscriptable right before it.
            let subscripted = (isIdent(opener - 1) && !isHardKeyword(text(opener - 1)))
                || isPunct(opener - 1, .closeParen) || isPunct(opener - 1, .closeBracket)
            guard opener > 0, !subscripted else {
                return nil
            }
            var q = opener - 1
            while q >= 0, isNewline(q) {
                q -= 1
            }
            guard q >= 0, let outer = expectation(forValueAt: opener, before: q) else { return nil }
            if isPunct(p, .colon) {
                return .dictionaryValue(outer)
            }
            return isPunct(p, .openBracket) || isPunct(p, .comma) ? .element(outer) : nil
        }
        if isPunct(p, .colon), !(isIdent(p - 1) && (isPunct(p - 2, .openParen) || isPunct(p - 2, .comma) || isNewline(p - 2))) {
            return ternary(before: p)
        }
        if c == .openParen, opener > 0, isPunct(p, .openParen) || isPunct(p, .comma) {
            let callable = (isIdent(opener - 1) && !isHardKeyword(text(opener - 1)))
                || isPunct(opener - 1, .closeParen) || isPunct(opener - 1, .closeBracket) || isOp(opener - 1, ">")
            if !callable, let (_, position) = enclosingOpener(before: start) {
                // A tuple: `("Sources", .source)`, `case ("calls", .incoming)`.
                var q = opener - 1
                while q >= 0, isNewline(q) {
                    q -= 1
                }
                guard q >= 0 else { return nil }
                let outer = isIdent(q) && text(q) == "case"
                    ? caseExpectation(caseAt: q, member: opener)
                    : expectation(forValueAt: opener, before: q)
                return outer.map { .tupleElement($0, position) }
            }
        }
        return argument(at: start)
    }

    /// `c ? a.b : x.y`: the chain of the branch after `:` (both branches
    /// have one type), when the statement from `start` is a conditional.
    func ternaryBranch(after start: Int) -> [Blueprint.ChainStep]? {
        var depth = 0
        var question: Int?
        var j = start
        while j < count {
            if isPunct(j, .openParen) || isPunct(j, .openBracket) || isPunct(j, .openBrace) {
                depth += 1
            } else if isPunct(j, .closeParen) || isPunct(j, .closeBracket) || isPunct(j, .closeBrace) {
                if depth == 0 {
                    return nil
                }
                depth -= 1
            } else if depth == 0 {
                if isNewline(j) || isPunct(j, .semicolon) {
                    return nil
                }
                if isOp(j, "?"), !isPostfixUnwrap(j) {
                    question = j
                } else if let question, isPunct(j, .colon) {
                    // Both branches have one type; `nil` on one side says
                    // nothing, so read the other.
                    if isIdent(j + 1), text(j + 1) == "nil" {
                        return chain(startingAt: question + 1, braceEnds: false, until: j)
                    }
                    return chain(startingAt: j + 1, braceEnds: false)
                }
            }
            j += 1
        }
        return nil
    }

    /// `let name: Type =`: the annotation before the `=` at `eq`, if any.
    func annotation(before eq: Int) -> String? {
        var depth = 0
        var j = eq - 1
        let limit = max(0, eq - 80)
        while j >= limit {
            if tokens[j].kind == .punctuation {
                switch bytes[Int(tokens[j].start)] {
                case .closeParen, .closeBracket:
                    depth += 1
                case .openParen, .openBracket:
                    if depth == 0 {
                        return nil
                    }
                    depth -= 1
                case .colon where depth == 0:
                    guard isIdent(j - 1), isIdent(j - 2), ["let", "var"].contains(text(j - 2)) else { return nil }
                    return joinTokens(from: j + 1, to: eq).trimmingSpaces()
                case .openBrace, .closeBrace:
                    return nil
                case .comma where depth == 0:
                    return nil
                default:
                    break
                }
            } else if isNewline(j), depth == 0 {
                return nil
            }
            j -= 1
        }
        return nil
    }

    /// `x ? .a : .b`: the whole conditional's context, found by walking back
    /// to the start of the expression.
    func ternary(before p: Int) -> Blueprint.Expectation? {
        var depth = 0
        var j = p - 1
        var sawQuestion = isOp(p, "?")
        let limit = max(0, p - 200)
        while j >= limit {
            if tokens[j].kind == .punctuation {
                switch bytes[Int(tokens[j].start)] {
                case .closeParen, .closeBracket, .closeBrace:
                    depth += 1
                case .openParen, .openBracket, .openBrace:
                    if depth == 0 {
                        // `f(c ? .a : .b)`: the conditional is the argument.
                        return sawQuestion && isPunct(j, .openParen) ? argument(at: j + 1) : nil
                    }
                    depth -= 1
                case .comma where depth == 0:
                    return sawQuestion ? argument(at: j + 1) : nil
                case .colon where depth == 0:
                    // `kind: c ? .a : .b`
                    if sawQuestion, isIdent(j - 1), isPunct(j - 2, .openParen) || isPunct(j - 2, .comma) || isNewline(j - 2) {
                        return argument(at: j + 1)
                    }
                default:
                    break
                }
            } else if depth == 0 {
                if isOp(j, "?") {
                    sawQuestion = true
                } else if isNewline(j) {
                    // `cond\n ? .a\n : .b`: a line starting with `?` or `:` continues.
                    var n = j + 1
                    while n < count, isNewline(n) {
                        n += 1
                    }
                    if !(isOp(n, "?") || isPunct(n, .colon)) {
                        return nil
                    }
                } else if sawQuestion, isIdent(j), text(j) == "return" {
                    return .returned
                } else if sawQuestion, tokens[j].kind == .op, text(j) == "=" {
                    var l = j - 1
                    while l >= 0, isNewline(l) {
                        l -= 1
                    }
                    return chain(endingAt: l, minimum: 1).map { .value($0) }
                }
            }
            j -= 1
        }
        return nil
    }

    /// The argument that starts at token `start` (the member's dot, or a `[`),
    /// when its innermost group is a call's parentheses.
    func argument(at start: Int) -> Blueprint.Expectation? {
        guard let (opener, commas) = enclosingOpener(before: start), isPunct(opener, .openParen), opener > 0,
              let callee = occurrenceAtToken[opener - 1]
        else { return nil }
        var p = start - 1
        while p >= 0, isNewline(p) {
            p -= 1
        }
        var label: String?
        if isPunct(p, .colon) {
            guard isIdent(p - 1), isPunct(p - 2, .openParen) || isPunct(p - 2, .comma) || isNewline(p - 2) else { return nil }
            label = text(p - 1)
        } else if !(isPunct(p, .openParen) || isPunct(p, .comma)) {
            return nil
        }
        return .argument(callee: callee, position: commas, label: label)
    }

    /// The innermost unclosed `(`, `[` or `{` before token `k`, and how many
    /// commas sit directly inside it before `k`. Bounded.
    func enclosingOpener(before k: Int) -> (Int, Int)? {
        var depth = 0
        var commas = 0
        var j = k - 1
        let limit = max(0, k - 4000)
        while j >= limit {
            if tokens[j].kind == .punctuation {
                switch bytes[Int(tokens[j].start)] {
                case .closeParen, .closeBracket, .closeBrace:
                    depth += 1
                case .openParen, .openBracket, .openBrace:
                    if depth == 0 {
                        return (j, commas)
                    }
                    depth -= 1
                case .comma where depth == 0:
                    commas += 1
                default:
                    break
                }
            }
            j -= 1
        }
        return nil
    }

    /// The `case` keyword a case list continues from, scanning back over
    /// `.a, .b(…),` within the statement.
    func caseKeyword(before p: Int) -> Int? {
        var depth = 0
        var j = p
        let limit = max(0, p - 400)
        while j >= limit {
            if tokens[j].kind == .punctuation {
                switch bytes[Int(tokens[j].start)] {
                case .closeParen, .closeBracket:
                    depth += 1
                case .openParen, .openBracket:
                    depth -= 1
                case .openBrace, .closeBrace:
                    return nil
                default:
                    break
                }
            }
            if depth == 0, isIdent(j) {
                let w = text(j)
                if w == "case" {
                    return j
                }
                if isHardKeyword(w), w != "let", w != "var" {
                    return nil
                }
            }
            if depth == 0, isNewline(j), j > 0, !isPunct(j - 1, .comma) {
                return nil
            }
            j -= 1
        }
        return nil
    }

    /// The switch whose body opens at `opener` is the whole value of a
    /// function or getter body, or follows `return`.
    func switchIsBodyValue(opener: Int) -> Bool {
        var s = opener - 1
        let limit = max(0, opener - 200)
        while s >= limit, !(isIdent(s) && text(s) == "switch") {
            if isPunct(s, .openBrace) || isPunct(s, .closeBrace) {
                return false
            }
            s -= 1
        }
        guard s >= limit else { return false }
        var b = s - 1
        while b >= 0, isNewline(b) {
            b -= 1
        }
        return b >= 0 && (isPunct(b, .openBrace) || (isIdent(b) && text(b) == "return"))
    }

    /// `case .x` in `switch subject { }`, or `if case .x = value`.
    func caseExpectation(caseAt c: Int, member k: Int) -> Blueprint.Expectation? {
        var before = c - 1
        while before >= 0, isNewline(before) {
            before -= 1
        }
        if before >= 0, (isIdent(before) && ["if", "guard", "while", "for"].contains(text(before))) || isPunct(before, .comma) {
            // `if case .x = value`: the value after `=` at this depth.
            var j = k + 1
            var depth = 0
            while j < count, !isNewline(j) || depth > 0 {
                if isPunct(j, .openParen) || isPunct(j, .openBracket) {
                    depth += 1
                } else if isPunct(j, .closeParen) || isPunct(j, .closeBracket) {
                    depth -= 1
                } else if depth == 0, isPunct(j, .openBrace) {
                    return nil
                } else if depth == 0, isOp(j, "=") {
                    return chain(startingAt: j + 1, braceEnds: true).map { .value($0) }
                }
                j += 1
            }
            return nil
        }
        // The switch body's brace, then `switch subject` before it.
        guard let (opener, _) = enclosingOpener(before: c), isPunct(opener, .openBrace) else { return nil }
        var s = opener - 1
        let limit = max(0, opener - 200)
        while s >= limit, !(isIdent(s) && text(s) == "switch") {
            if isPunct(s, .closeBrace) || isPunct(s, .openBrace) {
                return nil
            }
            s -= 1
        }
        guard s >= limit else { return nil }
        if isPunct(s + 1, .openParen) {
            // `switch (a, b) {`: one chain per element.
            let close = matchingClose(s + 1)
            var chains: [[Blueprint.ChainStep]?] = []
            var elementStart = s + 2
            var depth = 0
            for j in (s + 2)...close {
                if isPunct(j, .openParen) || isPunct(j, .openBracket) {
                    depth += 1
                } else if j < close, isPunct(j, .closeParen) || isPunct(j, .closeBracket) {
                    depth -= 1
                } else if depth == 0, isPunct(j, .comma) || j == close {
                    chains.append(chain(startingAt: elementStart, braceEnds: false))
                    elementStart = j + 1
                }
            }
            return .tuple(chains)
        }
        return chain(startingAt: s + 1, braceEnds: true).map { .caseOf($0) }
    }

    // MARK: chains

    /// A keyword wherever it appears; contextual ones (`required`, `lazy`,
    /// `optional`, …) are ordinary names outside a declaration's head.
    func isHardKeyword(_ word: String) -> Bool {
        profile.keywords.contains(word) && !profile.contextualKeywords.contains(word)
    }

    /// `?` or `!` written against the value before it: `a?`, `b!`.
    func isPostfixUnwrap(_ k: Int) -> Bool {
        k >= 1 && k < count && tokens[k].kind == .op && text(k).allSatisfy { $0 == "?" || $0 == "!" }
            && tokens[k - 1].end == tokens[k].start
    }

    /// The `<` matching the `>` (or `>>`) ending at token `close`, scanning back.
    func matchingAngle(closingAt close: Int) -> Int? {
        var depth = 0
        var k = close
        let limit = max(0, close - 60)
        while k >= limit {
            if tokens[k].kind == .op {
                let t = text(k)
                if t.allSatisfy({ $0 == ">" }) {
                    depth += t.count
                } else if t == "<" {
                    depth -= 1
                    if depth == 0 {
                        return k
                    }
                } else {
                    return nil
                }
            } else if isNewline(k) || isPunct(k, .openBrace) || isPunct(k, .closeBrace) || isPunct(k, .semicolon) {
                return nil
            }
            k -= 1
        }
        return nil
    }

    /// Index of the opener matching the closer at `close`, or nil.
    func matchingOpen(_ close: Int) -> Int? {
        var depth = 0
        var k = close
        while k >= 0 {
            if tokens[k].kind == .punctuation {
                switch bytes[Int(tokens[k].start)] {
                case .closeParen, .closeBracket, .closeBrace:
                    depth += 1
                case .openParen, .openBracket, .openBrace:
                    depth -= 1
                    if depth == 0 {
                        return k
                    }
                default:
                    break
                }
            }
            k -= 1
        }
        return nil
    }

    /// The value chain ending at token `end`, read backwards:
    /// `facts.scopes[s].owner` → name, member, subscript, member.
    /// Nil when it starts at anything but a name (a literal, a closure, a group).
    func chain(endingAt end: Int, minimum: Int = 2) -> [Blueprint.ChainStep]? {
        var reversed: [Blueprint.ChainStep] = []
        var k = end
        while k >= 0 {
            while isPostfixUnwrap(k) {
                k -= 1
            }
            guard k >= 0 else { return nil }
            if isPunct(k, .closeParen), let open = matchingOpen(k),
               open == 0 || !(isIdent(open - 1) || isPunct(open - 1, .closeParen) || isPunct(open - 1, .closeBracket) || isPostfixUnwrap(open - 1)) {
                // A group: `(dict[k] ?? []).sorted`. Its value is the chain before `??`.
                var q = k - 1
                var depth = 0
                while q > open {
                    if isPunct(q, .closeParen) || isPunct(q, .closeBracket) {
                        depth += 1
                    } else if isPunct(q, .openParen) || isPunct(q, .openBracket) {
                        depth -= 1
                    } else if depth == 0, isOp(q, "??") {
                        break
                    }
                    q -= 1
                }
                let innerEnd = q > open ? q - 1 : k - 1
                // The inner value must be a bare chain: no operator before `??`.
                var level = 0
                for j in (open + 1)...max(open + 1, innerEnd) {
                    if isPunct(j, .openParen) || isPunct(j, .openBracket) {
                        level += 1
                    } else if isPunct(j, .closeParen) || isPunct(j, .closeBracket) {
                        level -= 1
                    } else if level == 0, tokens[j].kind == .op, !isPostfixUnwrap(j) {
                        return nil
                    }
                }
                guard let inner = chain(endingAt: innerEnd, minimum: 1),
                      case let .name(head)? = inner.first, isIdent(open + 1), text(open + 1) == head
                else { return nil }
                return inner + reversed.reversed()
            }
            if isPunct(k, .closeParen) || isPunct(k, .closeBracket) {
                guard let open = matchingOpen(k), open > 0 else { return nil }
                let before = open - 1
                guard isIdent(before) || isPunct(before, .closeParen) || isPunct(before, .closeBracket) || isPostfixUnwrap(before) else {
                    return nil
                }
                if isPunct(k, .closeParen) {
                    reversed.append(.call(parseCallLabels(open).0))
                } else {
                    reversed.append(isRangeSubscript(open: open, close: k) ? .slice : .subscript_)
                }
                k = before
                continue
            }
            // `xs.filter { … }.count`: a trailing closure after a member or call.
            if isPunct(k, .closeBrace), let open = matchingOpen(k), open > 0,
               (isIdent(open - 1) && isPunct(open - 2, .dot)) || isPunct(open - 1, .closeParen) {
                // `xs.map { T(…) }`: an array of T, whatever xs holds.
                if isIdent(open - 1), Self.collecting.contains(text(open - 1)),
                   let body = typeCallBody(open: open, close: k) {
                    return body + [.collected] + reversed.reversed()
                }
                if isIdent(open - 1) {
                    reversed.append(.call([Blueprint.ChainStep.trailingClosure]))
                    k = open - 1
                } else if let parenOpen = matchingOpen(open - 1), parenOpen > 0 {
                    reversed.append(.call(parseCallLabels(parenOpen).0 + [Blueprint.ChainStep.trailingClosure]))
                    k = parenOpen - 1
                } else {
                    return nil
                }
                continue
            }
            // `Outer<T>.Inner(…)`: generic arguments after a type name.
            if tokens[k].kind == .op, text(k).hasSuffix(">"), let open = matchingAngle(closingAt: k), open > 0, isIdent(open - 1) {
                k = open - 1
                continue
            }
            guard isIdent(k) else { return nil }
            let word = text(k)
            var d = k - 1
            while d >= 0, isNewline(d) {
                d -= 1
            }
            if d >= 1, isPunct(d, .dot), isBackslash(d - 1) {
                // `\.a.b`: the key path's root is an element of the call's receiver.
                guard let root = keyPathRoot(at: d - 1) else { return nil }
                reversed.append(.member(word))
                return root + reversed.reversed()
            }
            if d >= 0, isPunct(d, .dot) {
                reversed.append(.member(word))
                k = d - 1
                while k >= 0, isNewline(k) {
                    k -= 1
                }
                continue
            }
            if word != "self", word != "Self", isHardKeyword(word) {
                return nil
            }
            reversed.append(.name(word))
            return reversed.count >= minimum ? reversed.reversed() : nil
        }
        return nil
    }

    /// The value chain starting at token `start` and running to the end of
    /// the expression, or nil when the expression is anything but a chain.
    /// `braceEnds`: an opening brace ends it (`if let x = a.b {`) instead of
    /// starting a trailing closure.
    func chain(startingAt start: Int, braceEnds: Bool, until stop: Int? = nil) -> [Blueprint.ChainStep]? {
        var k = start
        while isIdent(k), text(k) == "try" || text(k) == "await" {
            k += 1
            if isPostfixUnwrap(k) {
                k += 1
            }
        }
        guard isIdent(k) else { return nil }
        let head = text(k)
        if head != "self", head != "Self", isHardKeyword(head) {
            return nil
        }
        var steps: [Blueprint.ChainStep] = [.name(head)]
        k += 1
        while k < count {
            if isPostfixUnwrap(k) {
                k += 1
                continue
            }
            if isPunct(k, .openParen) {
                let (labels, _, close) = parseCallLabels(k)
                steps.append(.call(labels))
                k = close + 1
                continue
            }
            if isPunct(k, .openBracket) {
                let close = matchingClose(k)
                steps.append(isRangeSubscript(open: k, close: close) ? .slice : .subscript_)
                k = close + 1
                continue
            }
            // `xs.filter { … }`: a trailing closure is the call's last argument.
            // (`{}` marks the trailing closure so overloads narrow correctly.)
            if !braceEnds, isPunct(k, .openBrace), case let .member(name)? = steps.last,
               Self.collecting.contains(name), let body = typeCallBody(open: k, close: matchingClose(k)) {
                steps = body + [.collected]
                k = matchingClose(k) + 1
                continue
            }
            if !braceEnds, isPunct(k, .openBrace), case .member? = steps.last {
                steps.append(.call([Blueprint.ChainStep.trailingClosure]))
                k = matchingClose(k) + 1
                continue
            }
            if !braceEnds, isPunct(k, .openBrace), case let .call(labels)? = steps.last {
                steps[steps.count - 1] = .call(labels + [Blueprint.ChainStep.trailingClosure])
                k = matchingClose(k) + 1
                continue
            }
            var n = k
            while n < count, isNewline(n) {
                n += 1
            }
            if isPunct(n, .dot), isIdent(n + 1) {
                steps.append(.member(text(n + 1)))
                k = n + 2
                continue
            }
            break
        }
        guard k >= count
            || k == stop
            || isNewline(k)
            || isPunct(k, .semicolon) || isPunct(k, .comma)
            || isPunct(k, .closeParen) || isPunct(k, .closeBrace) || isPunct(k, .closeBracket)
            || (braceEnds && isPunct(k, .openBrace))
            || (isIdent(k) && (text(k) == "else" || text(k) == "where"))
        else {
            return nil
        }
        return steps
    }

    /// Methods whose trailing closure's value becomes the elements.
    static let collecting: Set<String> = ["map", "compactMap"]

    /// `{ T(…) }`, `{ a, b in A.B(…) }`: a closure whose whole body is one
    /// call of a type-shaped name (every part capitalized, so not
    /// `Foo.make(…)`); its value's steps. `T.init(…)` counts as `T(…)`.
    func typeCallBody(open: Int, close: Int) -> [Blueprint.ChainStep]? {
        var k = open + 1
        // A parameter header: `a, b in`.
        var h = k
        while h < close, (isIdent(h) && text(h) != "in") || isPunct(h, .comma) || isNewline(h) {
            h += 1
        }
        if h < close, isIdent(h), text(h) == "in" {
            k = h + 1
        }
        while k < close, isNewline(k) {
            k += 1
        }
        guard k < close, isIdent(k), text(k).first?.isUppercase == true else { return nil }
        var steps: [Blueprint.ChainStep] = [.name(text(k))]
        k += 1
        while isPunct(k, .dot), isIdent(k + 1) {
            let part = text(k + 1)
            if part != "init" {
                guard part.first?.isUppercase == true else { return nil }
                steps.append(.member(part))
            }
            k += 2
        }
        guard isPunct(k, .openParen) else { return nil }
        let (labels, _, closeParen) = parseCallLabels(k)
        k = closeParen + 1
        while k < close, isNewline(k) {
            k += 1
        }
        guard k == close else { return nil }
        return steps + [.call(labels)]
    }

    func dottedReceiver(endingAt r: Int) -> Blueprint.Receiver {
        var parts = [text(r)]
        var k = r
        while k >= 2, isPunct(k - 1, .dot), isIdent(k - 2) {
            parts.insert(text(k - 2), at: 0)
            k -= 2
        }
        if isPunct(k - 1, .dot) {
            return .expression
        }
        if parts.count == 1 {
            return .name(parts[0])
        }
        if parts.allSatisfy({ $0.first?.isUppercase == true }) {
            return .name(parts.joined(separator: "."))
        }
        return .expression
    }

    /// `Type(…)` before a dot: the receiver is a new `Type`. Anything else is an expression.
    func constructedReceiver(closingAt close: Int) -> Blueprint.Receiver {
        var depth = 0
        var k = close
        while k >= 0 {
            if tokens[k].kind == .punctuation {
                let c = bytes[Int(tokens[k].start)]
                if c == .closeParen || c == .closeBracket || c == .closeBrace {
                    depth += 1
                } else if c == .openParen || c == .openBracket || c == .openBrace {
                    depth -= 1
                    if depth == 0 {
                        break
                    }
                }
            }
            k -= 1
        }
        guard k > 0, isPunct(k, .openParen), isIdent(k - 1) else {
            return .expression
        }
        let callee = k - 1
        guard text(callee).first?.isUppercase == true else {
            return .expression
        }
        if case let .name(path) = dottedReceiver(endingAt: callee) {
            return .constructed(path)
        }
        return .expression
    }

    /// `(…)` at `open` holds exactly one unlabeled literal: `("x")`, `(3)`.
    func isSingleLiteralArgument(_ open: Int) -> Bool {
        var k = open + 1
        while isNewline(k) {
            k += 1
        }
        guard k < count, tokens[k].kind == .string || tokens[k].kind == .number
            || (isIdent(k) && ["true", "false", "nil"].contains(text(k)))
        else { return false }
        k += 1
        while isNewline(k) {
            k += 1
        }
        return isPunct(k, .closeParen)
    }

    func parseCallLabels(_ open: Int) -> ([String], [Blueprint.LabelSite], Int) {
        var labels: [String] = []
        var sites: [Blueprint.LabelSite] = []
        var depth = 0
        var k = open + 1
        var argumentStart = true
        while k < count {
            let t = tokens[k]
            if t.kind == .punctuation {
                let c = bytes[Int(t.start)]
                if c == .openParen || c == .openBracket || c == .openBrace {
                    depth += 1
                } else if c == .closeParen || c == .closeBracket || c == .closeBrace {
                    if depth == 0 {
                        break
                    }
                    depth -= 1
                } else if c == .comma, depth == 0 {
                    argumentStart = true
                    k += 1
                    continue
                }
            }
            if t.kind == .newline {
                k += 1
                continue
            }
            if argumentStart, depth == 0 || (t.kind == .punctuation && depth == 1) {
                argumentStart = false
                if t.kind == .identifier, isPunct(k + 1, .colon) {
                    labels.append(text(k))
                    sites.append(.init(name: text(k), line: Int(t.line), column: Int(t.column)))
                } else {
                    labels.append("_")
                }
            }
            k += 1
        }
        return (labels, sites, k)
    }

    // MARK: attributes

    mutating func parseAttribute(at k: Int) -> (Blueprint.Attribute, Int) {
        guard isIdent(k + 1) else {
            return (Blueprint.Attribute(name: "", literals: []), k + 1)
        }
        var name = text(k + 1)
        var n = k + 2
        while isPunct(n, .dot), isIdent(n + 1) {
            name += "." + text(n + 1)
            n += 2
        }
        if let index = recordOccurrence(at: n - 1, hint: .attribute) {
            facts.occurrences[index].shape = .attribute
            facts.occurrences[index].callLabels = nil
            pendingAttributeOccurrences.append(index)
        }
        var literals: [String] = []
        if isPunct(n, .openParen), tokens[n].line == tokens[k + 1].line {
            let close = matchingClose(n)
            var j = n + 1
            while j < close {
                if tokens[j].kind == .string, tokens[j].flags & Blueprint.Token.simpleString != 0 {
                    literals.append(text(j))
                }
                j += 1
            }
            n = close + 1
        }
        return (Blueprint.Attribute(name: name, literals: literals), n)
    }

    mutating func skipInlineAttribute() {
        var n = i + 1
        if isIdent(n) {
            n += 1
            if isPunct(n, .openParen), tokens[n].line == tokens[i].line {
                n = matchingClose(n) + 1
            }
        }
        atHead = false
        i = n
    }

    // MARK: declarations

    mutating func addDeclaration(
        _ kind: Blueprint.DeclarationKind,
        name: String,
        nameToken k: Int,
        header: Header
    ) -> Int {
        var d = Blueprint.Declaration(
            kind: kind,
            name: name,
            owner: kind == .extension_ ? [] : currentTypePath(),
            scope: currentScope,
            line: Int(tokens[k].line),
            column: Int(tokens[k].column)
        )
        d.access = header.access
        d.isStatic = header.isStatic
        d.isOverride = header.isOverride
        d.attributes = header.attributes.filter { !$0.name.isEmpty }
        d.isLocal = isLocalContext()
        d.isRequirement = currentOwnerKind() == .protocolType
        facts.declarations.append(d)
        let index = facts.declarations.count - 1
        if !d.isLocal {
            statementContext = (index, currentScope)
        }
        for o in pendingAttributeOccurrences {
            facts.occurrences[o].context = d.isLocal ? contextDeclaration() : index
        }
        pendingAttributeOccurrences = []
        return index
    }

    mutating func parseStatementHead() -> Bool {
        var k = i
        var header = Header()
        var sawPrefix = false
        while k < count {
            if isPunct(k, .at) {
                let (attribute, next) = parseAttribute(at: k)
                header.attributes.append(attribute)
                k = skipNewlines(next)
                sawPrefix = true
                continue
            }
            guard isIdent(k) else { break }
            let w = text(k)
            if w == "class", isIdent(k + 1) {
                let next = text(k + 1)
                if (profile.introducers[next] != nil && next != "class") || profile.modifiers.contains(next) {
                    header.isStatic = true
                    sawPrefix = true
                    k += 1
                    continue
                }
            }
            if profile.modifiers.contains(w) {
                let modifierWithArgument = isPunct(k + 1, .openParen) && isIdent(k + 2) && isPunct(k + 3, .closeParen) && isIdent(k + 4)
                guard isIdent(k + 1) || modifierWithArgument else { break }
                // `private(set)` narrows only the setter; the declaration keeps its own access.
                if let access = profile.accessModifiers[w], !modifierWithArgument {
                    header.access = access
                }
                if w == "static" {
                    header.isStatic = true
                }
                if w == "override" {
                    header.isOverride = true
                }
                k += modifierWithArgument ? 4 : 1
                sawPrefix = true
                continue
            }
            break
        }

        guard isIdent(k) else {
            if sawPrefix {
                i = k
                return true
            }
            return false
        }

        let w = text(k)
        if facts.scopes[currentScope].kind == .accessor, profile.accessorWords.contains(w) {
            var n = k + 1
            if isPunct(n, .openParen) {
                n = matchingClose(n) + 1
            }
            if isPunct(n, .openBrace) {
                pendingBody = PendingBody(kind: .accessor, owner: facts.scopes[currentScope].owner, level: groupStack.count)
                i = n
                return true
            }
        }
        if w == profile.importKeyword {
            parseImport(k)
            return true
        }
        guard let kind = profile.introducers[w] else {
            if sawPrefix {
                i = k
                return true
            }
            return false
        }
        if profile.contextualIntroducers.contains(w), !isIdent(k + 1) {
            if sawPrefix {
                i = k
                return true
            }
            return false
        }

        switch kind {
        case .structure, .classType, .enumeration, .protocolType, .actor, .extension_:
            parseType(k, kind: kind, header: header)
        case .function, .initializer, .deinitializer, .subscript_, .macro:
            parseFunction(k, kind: kind, header: header)
        case .variable, .constant:
            parseBinding(k, kind: kind, header: header)
        case .enumCase:
            guard currentOwnerKind() == .enumeration else {
                if sawPrefix {
                    i = k
                    return true
                }
                return false
            }
            parseEnumCase(k, header: header)
        case .typeAlias, .associatedType:
            parseAlias(k, kind: kind, header: header)
        }
        return true
    }

    mutating func parseImport(_ k: Int) {
        var n = k + 1
        if isIdent(n), profile.introducers[text(n)] != nil, isIdent(n + 1) {
            n += 1
        }
        if isIdent(n) {
            facts.imports.append(text(n))
        }
        while n < count, tokens[n].kind != .newline {
            n += 1
        }
        i = n
    }

    mutating func parseType(
        _ k: Int,
        kind: Blueprint.DeclarationKind,
        header: Header
    ) {
        var n = k + 1
        guard isIdent(n) else {
            i = n
            return
        }
        let nameToken = n
        var name = text(n)
        n += 1
        if kind == .extension_ {
            while isPunct(n, .dot), isIdent(n + 1) {
                name += "." + text(n + 1)
                n += 2
            }
        }
        let decl = addDeclaration(kind, name: name, nameToken: nameToken, header: header)

        if kind == .extension_ {
            var j = nameToken
            while j < n {
                if isIdent(j) {
                    let shape: Blueprint.OccurrenceShape = j == n - 1 ? .extended : .type
                    if let o = recordOccurrence(at: j, hint: shape) {
                        facts.occurrences[o].shape = j == n - 1 ? .extended : facts.occurrences[o].shape
                        facts.occurrences[o].callLabels = nil
                    }
                }
                j += 1
            }
            if isOpenAngle(n) {
                n = skipAngles(n)
            }
        } else if isOpenAngle(n) {
            let (generics, after) = parseGenericParameters(n)
            facts.declarations[decl].genericParameters = generics
            n = after
        }

        if isPunct(n, .colon) {
            n = parseInheritance(from: n + 1, declaration: decl)
        }
        if isIdent(n), text(n) == "where" {
            let end = findTypeEnd(from: n + 1, stops: [.brace])
            recordTypes(from: n + 1, to: end)
            n = end
        }
        let body = skipNewlines(n)
        if isPunct(body, .openBrace) {
            pendingBody = PendingBody(
                kind: kind == .extension_ ? .extension_ : .type,
                owner: decl,
                level: groupStack.count
            )
            i = body
        } else {
            i = n
        }
    }

    mutating func parseInheritance(
        from start: Int,
        declaration: Int
    ) -> Int {
        var k = start
        var elementStart = start
        var lastNameOccurrence: Int?
        var angle = 0
        var depth = 0
        var elements: [String] = []

        func flush(_ walker: inout Walker, _ end: Int) {
            let element = walker.joinTokens(from: elementStart, to: end).trimmingSpaces()
            if !element.isEmpty {
                elements.append(element)
            }
            if let o = lastNameOccurrence {
                walker.facts.occurrences[o].shape = .inheritance
            }
            lastNameOccurrence = nil
        }

        while k < count {
            let t = tokens[k]
            if t.kind == .newline {
                k += 1
                continue
            }
            if t.kind == .punctuation {
                let c = bytes[Int(t.start)]
                if depth == 0, angle == 0, c == .openBrace {
                    break
                }
                if depth == 0, angle == 0, c == .comma {
                    flush(&self, k)
                    k += 1
                    elementStart = k
                    continue
                }
                if c == .openParen || c == .openBracket {
                    depth += 1
                } else if c == .closeParen || c == .closeBracket {
                    depth -= 1
                }
            } else if t.kind == .op {
                let s = text(k)
                if s != "->" {
                    for ch in s.utf8 {
                        if ch == .lessThan {
                            angle += 1
                        } else if ch == .greaterThan, angle > 0 {
                            angle -= 1
                        }
                    }
                }
            } else if t.kind == .identifier {
                let w = text(k)
                if depth == 0, angle == 0, w == "where" {
                    break
                }
                if !profile.keywords.contains(w), !profile.typeWords.contains(w), !isPunct(k - 1, .at) {
                    let o = recordOccurrence(at: k, hint: .type)
                    if let o {
                        facts.occurrences[o].callLabels = nil
                    }
                    if depth == 0, angle == 0 {
                        lastNameOccurrence = o
                    }
                }
            }
            k += 1
        }
        flush(&self, k)
        facts.declarations[declaration].inherits = elements
        return k
    }

    mutating func parseGenericParameters(_ open: Int) -> ([Blueprint.GenericParameter], Int) {
        let end = skipAngles(open)
        var params: [Blueprint.GenericParameter] = []
        var k = open + 1
        let close = end - 1
        while k < close {
            if isIdent(k), isPunct(k - 1, .comma) || k == open + 1 || isIdent(k - 1) && text(k - 1) == "each" {
                let name = text(k)
                if name == "each" {
                    k += 1
                    continue
                }
                var constraint: String?
                if isPunct(k + 1, .colon) {
                    var e = k + 2
                    var angle = 0
                    while e < close {
                        if isPunct(e, .comma), angle == 0 {
                            break
                        }
                        if tokens[e].kind == .op {
                            for ch in text(e).utf8 {
                                if ch == .lessThan {
                                    angle += 1
                                } else if ch == .greaterThan, angle > 0 {
                                    angle -= 1
                                }
                            }
                        }
                        e += 1
                    }
                    constraint = joinTokens(from: k + 2, to: e)
                    recordTypes(from: k + 2, to: e)
                    params.append(Blueprint.GenericParameter(name: name, constraint: constraint))
                    k = e
                    continue
                }
                params.append(Blueprint.GenericParameter(name: name, constraint: nil))
            }
            k += 1
        }
        return (params, end)
    }

    mutating func parseFunction(
        _ k: Int,
        kind: Blueprint.DeclarationKind,
        header: Header
    ) {
        var n = k + 1
        let name: String
        let nameToken: Int
        switch kind {
        case .initializer, .deinitializer, .subscript_:
            name = text(k)
            nameToken = k
            if tokens.indices.contains(n), tokens[n].kind == .op, text(n) == "?" || text(n) == "!" {
                n += 1
            }
        default:
            if isIdent(n) || (n < count && tokens[n].kind == .op) {
                name = text(n)
                nameToken = n
                n += 1
            } else {
                i = n
                return
            }
        }
        let decl = addDeclaration(kind, name: name, nameToken: nameToken, header: header)

        if isOpenAngle(n) {
            let (generics, after) = parseGenericParameters(n)
            facts.declarations[decl].genericParameters = generics
            n = after
        }
        if isPunct(n, .openParen) {
            let (params, after) = parseParameters(n, labelsFromSingleName: kind != .subscript_)
            facts.declarations[decl].parameters = params
            n = after
        }

        var returnType: String?
        while n < count {
            if isIdent(n) {
                let w = text(n)
                if w == "async" || w == "throws" || w == "rethrows" || w == "reasync" {
                    n += 1
                    if w == "throws", isPunct(n, .openParen) {
                        let close = matchingClose(n)
                        recordTypes(from: n + 1, to: close)
                        n = close + 1
                    }
                    continue
                }
                if w == "where" {
                    let end = findTypeEnd(from: n + 1, stops: [.brace, .newline])
                    recordTypes(from: n + 1, to: end)
                    applyWhereConstraints(from: n + 1, to: end, declaration: decl)
                    n = end
                    continue
                }
            }
            if isOp(n, "->") {
                let end = findTypeEnd(from: n + 1, stops: [.brace, .newline, .whereWord, .equals])
                returnType = joinTokens(from: n + 1, to: end).trimmingSpaces()
                recordTypes(from: n + 1, to: end)
                n = end
                continue
            }
            break
        }
        facts.declarations[decl].typeText = returnType

        var body = n
        if isNewline(body), !facts.declarations[decl].isRequirement {
            body = skipNewlines(body)
        }
        if isPunct(body, .openBrace) {
            pendingBody = PendingBody(kind: .function, owner: decl, level: groupStack.count)
            i = body
        } else {
            i = n
        }
    }

    mutating func parseParameters(
        _ open: Int,
        labelsFromSingleName: Bool
    ) -> ([Blueprint.Parameter], Int) {
        let close = matchingClose(open)
        var params: [Blueprint.Parameter] = []
        var elementStart = open + 1
        var k = open + 1
        var depth = 0
        var angle = 0
        while k <= close {
            let atEnd = k == close
            var split = atEnd
            if !atEnd {
                let t = tokens[k]
                if t.kind == .punctuation {
                    let c = bytes[Int(t.start)]
                    if c == .openParen || c == .openBracket || c == .openBrace {
                        depth += 1
                    } else if c == .closeParen || c == .closeBracket || c == .closeBrace {
                        depth -= 1
                    } else if c == .comma, depth == 0, angle == 0 {
                        split = true
                    }
                } else if t.kind == .op {
                    let s = text(k)
                    if s != "->" {
                        for ch in s.utf8 {
                            if ch == .lessThan {
                                angle += 1
                            } else if ch == .greaterThan, angle > 0 {
                                angle -= 1
                            }
                        }
                    }
                }
            }
            if split {
                if let p = parameter(from: elementStart, to: k, labelsFromSingleName: labelsFromSingleName) {
                    params.append(p)
                }
                elementStart = k + 1
            }
            k += 1
        }
        return (params, close + 1)
    }

    mutating func parameter(
        from start: Int,
        to end: Int,
        labelsFromSingleName: Bool
    ) -> Blueprint.Parameter? {
        var colon: Int?
        var depth = 0
        var k = start
        while k < end {
            if tokens[k].kind == .punctuation {
                let c = bytes[Int(tokens[k].start)]
                if c == .openParen || c == .openBracket {
                    depth += 1
                } else if c == .closeParen || c == .closeBracket {
                    depth -= 1
                } else if c == .colon, depth == 0 {
                    colon = k
                    break
                }
            }
            k += 1
        }
        guard let colon else {
            let type = joinTokens(from: start, to: end).trimmingSpaces()
            guard !type.isEmpty else { return nil }
            recordTypes(from: start, to: end)
            return Blueprint.Parameter(label: "_", name: "", type: type, hasDefault: false)
        }
        var names: [String] = []
        var j = start
        while j < colon {
            if isIdent(j), !isPunct(j - 1, .at) {
                names.append(text(j))
            } else if isIdent(j), let o = recordOccurrence(at: j, hint: .attribute) {
                // `@Builder _ build: …`: the attribute names a type.
                facts.occurrences[o].shape = .attribute
                facts.occurrences[o].callLabels = nil
            }
            j += 1
        }
        guard !names.isEmpty else { return nil }
        var typeEnd = end
        var hasDefault = false
        j = colon + 1
        depth = 0
        while j < end {
            if tokens[j].kind == .punctuation {
                let c = bytes[Int(tokens[j].start)]
                if c == .openParen || c == .openBracket {
                    depth += 1
                } else if c == .closeParen || c == .closeBracket {
                    depth -= 1
                }
            }
            if depth == 0, isOp(j, "=") {
                typeEnd = j
                hasDefault = true
                break
            }
            j += 1
        }
        let type = joinTokens(from: colon + 1, to: typeEnd).trimmingSpaces()
        recordTypes(from: colon + 1, to: typeEnd)
        if hasDefault {
            var d = typeEnd + 1
            while d < end {
                if isIdent(d), !isHardKeyword(text(d)) || isPunct(d - 1, .dot), !isArgumentLabelInRange(d) {
                    recordOccurrence(at: d, hint: .bare)
                }
                d += 1
            }
        }
        let label: String
        let name: String
        if names.count >= 2 {
            label = names[0]
            name = names[1]
        } else {
            label = labelsFromSingleName ? names[0] : "_"
            name = names[0]
        }
        return Blueprint.Parameter(label: label, name: name, type: type, hasDefault: hasDefault)
    }

    func isArgumentLabelInRange(_ k: Int) -> Bool {
        isPunct(k + 1, .colon) && (isPunct(k - 1, .openParen) || isPunct(k - 1, .comma))
    }

    mutating func parseBinding(
        _ k: Int,
        kind: Blueprint.DeclarationKind,
        header: Header
    ) {
        var n = k + 1
        while n < count {
            var names: [(String, Int)] = []
            if isIdent(n) {
                names = [(text(n), n)]
                n += 1
            } else if isPunct(n, .openParen) {
                let close = matchingClose(n)
                var j = n + 1
                while j < close {
                    if isIdent(j), text(j) != "_", !isHardKeyword(text(j)) {
                        names.append((text(j), j))
                    }
                    j += 1
                }
                n = close + 1
            } else {
                break
            }
            var declarations: [Int] = []
            for (name, token) in names {
                declarations.append(addDeclaration(kind, name: name, nameToken: token, header: header))
            }
            if isPunct(n, .colon) {
                let end = findTypeEnd(from: n + 1, stops: [.brace, .newline, .equals, .comma])
                let typeText = joinTokens(from: n + 1, to: end).trimmingSpaces()
                recordTypes(from: n + 1, to: end)
                for d in declarations {
                    facts.declarations[d].typeText = typeText
                }
                n = end
            }
            if isOp(n, "=") {
                for d in declarations where facts.declarations[d].isLocal {
                    markVisibleAfterInitializer(d, from: n + 1)
                }
                var v = n + 1
                while isIdent(v), text(v) == "try" || text(v) == "await" {
                    v += 1
                }
                // `Name(…)`, `Name<…>(…)`, `Name { }` start as a Name; anything
                // dotted (`Foo.shared`, `A.B(…)`) is typed through its chain.
                if isIdent(v), text(v).first?.isUppercase == true,
                   isPunct(v + 1, .openParen) || isOpenAngle(v + 1) || isPunct(v + 1, .openBrace) {
                    for d in declarations {
                        facts.declarations[d].inferredType = text(v)
                    }
                }
                if declarations.count == 1, facts.declarations[declarations[0]].typeText == nil,
                   let cast = castType(in: n + 1) {
                    facts.declarations[declarations[0]].typeText = cast
                } else if declarations.count == 1, facts.declarations[declarations[0]].typeText == nil,
                   let steps = chain(startingAt: n + 1, braceEnds: false) ?? ternaryBranch(after: n + 1) {
                    facts.declarations[declarations[0]].initializer = steps
                }
                break
            }
            if isPunct(n, .openBrace) {
                pendingBody = PendingBody(kind: .accessor, owner: declarations.first, level: groupStack.count)
                break
            }
            if isPunct(n, .comma) {
                n += 1
                continue
            }
            break
        }
        i = n
    }

    mutating func parseEnumCase(
        _ k: Int,
        header: Header
    ) {
        var n = k + 1
        while n < count {
            guard isIdent(n) else { break }
            let decl = addDeclaration(.enumCase, name: text(n), nameToken: n, header: header)
            n += 1
            if isPunct(n, .openParen) {
                let (params, after) = parseParameters(n, labelsFromSingleName: true)
                facts.declarations[decl].parameters = params
                n = after
            }
            if isOp(n, "=") {
                n += 1
                while n < count, !isPunct(n, .comma), !isNewline(n), !isPunct(n, .closeBrace), !isPunct(n, .semicolon) {
                    n += 1
                }
            }
            if isPunct(n, .comma) {
                n += 1
                continue
            }
            break
        }
        i = n
    }

    mutating func parseAlias(
        _ k: Int,
        kind: Blueprint.DeclarationKind,
        header: Header
    ) {
        var n = k + 1
        guard isIdent(n) else {
            i = n
            return
        }
        let decl = addDeclaration(kind, name: text(n), nameToken: n, header: header)
        n += 1
        if isOpenAngle(n) {
            let (generics, after) = parseGenericParameters(n)
            facts.declarations[decl].genericParameters = generics
            n = after
        }
        if isPunct(n, .colon) {
            let end = findTypeEnd(from: n + 1, stops: [.newline, .equals, .brace, .whereWord])
            facts.declarations[decl].inherits = [joinTokens(from: n + 1, to: end).trimmingSpaces()]
            recordTypes(from: n + 1, to: end)
            n = end
        }
        if isOp(n, "=") {
            let end = findTypeEnd(from: n + 1, stops: [.newline, .whereWord])
            facts.declarations[decl].typeText = joinTokens(from: n + 1, to: end).trimmingSpaces()
            recordTypes(from: n + 1, to: end)
            n = end
        }
        i = n
    }

    // MARK: type runs

    func findTypeEnd(
        from start: Int,
        stops: Set<TypeStop>
    ) -> Int {
        var k = start
        var depth = 0
        var angle = 0
        while k < count {
            let t = tokens[k]
            switch t.kind {
            case .newline:
                if depth == 0, angle == 0, stops.contains(.newline) {
                    return k
                }
            case .punctuation:
                let c = bytes[Int(t.start)]
                if depth == 0, angle == 0 {
                    if c == .openBrace, stops.contains(.brace) {
                        return k
                    }
                    if c == .comma, stops.contains(.comma) {
                        return k
                    }
                    if c == .closeBrace || c == .semicolon {
                        return k
                    }
                }
                if c == .openParen || c == .openBracket {
                    depth += 1
                } else if c == .closeParen || c == .closeBracket {
                    if depth == 0 {
                        return k
                    }
                    depth -= 1
                }
            case .op:
                let s = text(k)
                if s == "->" {
                    break
                }
                if depth == 0, angle == 0, s == "=", stops.contains(.equals) {
                    return k
                }
                for ch in s.utf8 {
                    if ch == .lessThan {
                        angle += 1
                    } else if ch == .greaterThan, angle > 0 {
                        angle -= 1
                    }
                }
            case .identifier:
                if depth == 0, angle == 0, stops.contains(.whereWord), text(k) == "where" {
                    return k
                }
            default:
                break
            }
            k += 1
        }
        return k
    }

    /// `where T: Proto, U: Other`: the first constraint of each generic
    /// parameter that has none written in its angle brackets.
    mutating func applyWhereConstraints(from start: Int, to end: Int, declaration decl: Int) {
        var k = start
        while k + 2 < end {
            if isIdent(k), isPunct(k + 1, .colon), isIdent(k + 2), k == start || isPunct(k - 1, .comma),
               let index = facts.declarations[decl].genericParameters.firstIndex(where: { $0.name == text(k) && $0.constraint == nil }) {
                facts.declarations[decl].genericParameters[index].constraint = text(k + 2)
            }
            k += 1
        }
    }

    mutating func recordTypes(from start: Int, to end: Int) {
        var k = start
        // Open groups: `[` (array or dictionary type) or `(` (tuple or function type).
        var groups: [UInt8] = []
        while k < end, k < count {
            if isPunct(k, .openBracket) || isPunct(k, .openParen) {
                groups.append(bytes[Int(tokens[k].start)])
            } else if isPunct(k, .closeBracket) || isPunct(k, .closeParen), !groups.isEmpty {
                groups.removeLast()
            }
            if isIdent(k) {
                let w = text(k)
                // `name:` labels a tuple or function element, but in `[Key: Value]` the key is a type.
                let label = isPunct(k + 1, .colon) && groups.last != .openBracket
                let skip = profile.keywords.contains(w)
                    || profile.typeWords.contains(w)
                    || label
                if !skip, let o = recordOccurrence(at: k, hint: isPunct(k - 1, .at) ? .attribute : .type) {
                    if isPunct(k - 1, .at) {
                        facts.occurrences[o].shape = .attribute
                    }
                    facts.occurrences[o].callLabels = nil
                    facts.occurrences[o].trailingClosure = false
                }
            }
            k += 1
        }
    }
}

extension String {
    func trimmingSpaces() -> String {
        var s = Substring(self)
        while s.first == " " {
            s = s.dropFirst()
        }
        while s.last == " " {
            s = s.dropLast()
        }
        return String(s)
    }
}
