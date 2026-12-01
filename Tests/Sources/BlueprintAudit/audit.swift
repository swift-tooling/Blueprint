import Blueprint
import Foundation
import Position
import Readers
import SwiftSemantics

/// Compares Blueprint's incoming edges with SourceKit-LSP references for every
/// declared symbol of a package's `Sources/`.
///
/// Positions: Blueprint columns are one-based bytes, SwiftSemantics columns
/// one-based UTF-16 code units; both are converted to UTF-16 before comparing.
enum Audit {
    struct Site: Hashable, Comparable, CustomStringConvertible {
        var path: String
        var line: Int
        var column: Int

        static func < (lhs: Site, rhs: Site) -> Bool {
            (lhs.path, lhs.line, lhs.column) < (rhs.path, rhs.line, rhs.column)
        }

        var description: String { "\(path):\(line):\(column)" }
    }

    /// A Blueprint edge SourceKit does not confirm, or a SourceKit reference
    /// Blueprint does not resolve to the symbol.
    struct Finding: Hashable, CustomStringConvertible {
        var symbol: String
        var site: Site
        var detail: String

        var description: String { "\(site) \(symbol): \(detail)" }
    }

    /// A finding known and accepted, with the reason.
    struct Exception: Hashable {
        var symbol: String
        var site: String
        var reason: String
    }

    struct Tally {
        var confirmed = 0
        var wrong = 0

        var total: Int { confirmed + wrong }
    }

    struct Report {
        var symbols = 0
        var references = 0
        /// Blueprint edges into the audited symbols, by basis.
        var bases: [String: Tally] = [:]
        /// Resolved or dispatch edges SourceKit does not list.
        var wrong: [Finding] = []
        /// SourceKit references not resolved to the symbol, by why.
        var missed: [String: [Finding]] = [:]
        /// Matches found only at the byte column (SourceKit's UTF-8 index columns).
        var byteColumns = 0
        var seconds = 0.0

        var resolved: Tally {
            bases.filter { Blueprint.BasisKind(rawValue: $0.key)?.isResolved == true }
                .values
                .reduce(into: Tally()) { $0.confirmed += $1.confirmed; $0.wrong += $1.wrong }
        }

        var precision: Double {
            let tally = resolved
            return tally.total == 0 ? 1 : Double(tally.confirmed) / Double(tally.total)
        }

        var recall: Double {
            let found = bases.values.reduce(0) { $0 + $1.confirmed }
            return references == 0 ? 1 : Double(found) / Double(references)
        }
    }

    /// Every symbol in `Sources/` except extensions.
    static func symbols(of index: Blueprint.Index) -> [Blueprint.Symbol] {
        index.symbols.filter { $0.role == .source && $0.kind != .extension_ }
    }

    static func run(
        root: URL,
        planted: [String: Set<Site>] = [:]
    ) async throws -> Report {
        let started = Date()
        let index = try Blueprint.Workspace.discover(root: root).index()
        var text = SourceText(root: root)
        let symbols = symbols(of: index)

        var edgesAt: [Site: [Blueprint.Edge]] = [:]
        for edge in index.edges where edge.site.path.hasPrefix("Sources/") {
            let utf16 = try text.site(edge.site)
            let bytes = Site(path: edge.site.path, line: edge.site.line, column: edge.site.column)
            edgesAt[utf16, default: []].append(edge)
            if bytes != utf16 {
                edgesAt[bytes, default: []].append(edge)
            }
        }

        let semantic = SwiftSemanticWorkspace(root: root)
        defer { Task { try? await semantic.shutdownCompilerSession() } }
        try await warmUp(semantic, index: index, symbols: symbols, text: &text)

        var report = Report()
        report.symbols = symbols.count
        for symbol in symbols {
            let declaration = try text.site(.init(path: symbol.path, line: symbol.line, column: symbol.column))
            let references = try await semantic.references(
                in: root.appendingPathComponent(symbol.path),
                at: .init(line: declaration.line, utf16Column: declaration.column),
                includeDeclaration: false
            )
            var expected = Set(references.compactMap { text.site(of: $0) })
            expected.remove(declaration)
            report.references += expected.count

            // (UTF-16 site, byte-column site, basis)
            var edges: [(Site, Site, Blueprint.BasisKind)] = []
            for edge in index.incomingEdges(of: symbol.id)
            where edge.target == symbol.id && edge.relation != .implements && edge.site.path.hasPrefix("Sources/") {
                let bytes = Site(path: edge.site.path, line: edge.site.line, column: edge.site.column)
                edges.append((try text.site(edge.site), bytes, edge.basis.kind))
            }
            for site in planted[symbol.key] ?? [] {
                edges.append((site, site, .lexical))
            }

            var matched: Set<Site> = []
            for (site, bytes, basis) in edges where basis.isCertainSite {
                if expected.contains(site) {
                    report.bases[basis.rawValue, default: .init()].confirmed += 1
                    matched.insert(site)
                } else if bytes != site, expected.contains(bytes) {
                    // SourceKit reports index locations in files it has not
                    // opened with UTF-8 columns, though LSP promises UTF-16.
                    report.bases[basis.rawValue, default: .init()].confirmed += 1
                    report.byteColumns += 1
                    matched.insert(bytes)
                } else {
                    report.bases[basis.rawValue, default: .init()].wrong += 1
                    let sameLine = expected.filter { $0.path == site.path && $0.line == site.line }.map(\.column).sorted()
                    let detail = sameLine.isEmpty ? basis.rawValue : "\(basis.rawValue); SourceKit on this line at \(sameLine)"
                    report.wrong.append(.init(symbol: symbol.key, site: site, detail: detail))
                }
            }

            for site in expected.subtracting(matched).sorted() {
                var reason = why(site: site, symbol: symbol.id, at: edgesAt[site] ?? [], index: index)
                // Not a spelling of the name: SourceKit counts `Self` and
                // subscript brackets as references to the type or subscript.
                let word = text.word(at: site)
                // An initializer is spelled as its type's name: `Shelf(…)`.
                let spelling = symbol.kind == .initializer ? String(symbol.ownerPath.split(separator: ".").last ?? "") : symbol.name
                if word != spelling, word != symbol.name {
                    reason = "spelled \"\(word)\" (not the name)"
                } else if reason == "not seen", let first = word.unicodeScalars.first,
                          !(first == "_" || first.properties.isAlphabetic) {
                    // `a < b` uses `static func <`; Blueprint does not track operators.
                    reason = "operator \(word) (not tracked)"
                }
                report.missed[reason, default: []].append(.init(symbol: symbol.key, site: site, detail: reason))
            }
        }
        report.seconds = Date().timeIntervalSince(started)
        return report
    }

    /// Why a SourceKit reference did not become a certain edge to the symbol.
    static func why(
        site: Site,
        symbol: Int,
        at edges: [Blueprint.Edge],
        index: Blueprint.Index
    ) -> String {
        guard !edges.isEmpty else { return "not seen" }
        if let edge = edges.first(where: { $0.candidates.contains(symbol) }) {
            if edge.basis.kind == .unresolved {
                return "unresolved(\(edge.basis.reason ?? "?"))"
            }
            return edge.basis.kind.rawValue
        }
        if let edge = edges.first(where: { $0.target != nil && $0.target != symbol }) {
            let other = index.symbols[edge.target!]
            return "other target (\(edge.basis.kind.rawValue), \(other.kind.rawValue))"
        }
        return "no candidate (\(edges[0].basis.kind.rawValue))"
    }

    /// Background indexing builds the package first; wait until a symbol with
    /// many resolved edges has SourceKit references.
    static func warmUp(
        _ semantic: SwiftSemanticWorkspace,
        index: Blueprint.Index,
        symbols: [Blueprint.Symbol],
        text: inout SourceText
    ) async throws {
        // The symbol with the most certain incoming edges: SourceKit lists
        // references to it once the index is ready.
        func certain(_ symbol: Blueprint.Symbol) -> Int {
            index.incomingEdges(of: symbol.id).filter { $0.target == symbol.id && $0.basis.kind.isCertainSite }.count
        }
        let probe = symbols.max { certain($0) < certain($1) }!
        let site = try text.site(.init(path: probe.path, line: probe.line, column: probe.column))
        for _ in 0..<10 {
            try? await semantic.synchronizeIndex(timeoutSeconds: 120)
            let references = try await semantic.references(
                in: text.root.appendingPathComponent(probe.path),
                at: .init(line: site.line, utf16Column: site.column),
                includeDeclaration: false
            )
            if !references.isEmpty { return }
        }
        throw AuditError.indexNotReady(probe.key)
    }
}

enum AuditError: Error, CustomStringConvertible {
    case indexNotReady(String)
    case unreadable(String)

    var description: String {
        switch self {
        case let .indexNotReady(key): "SourceKit returned no references for \(key) after waiting for the index"
        case let .unreadable(path): "cannot read \(path)"
        }
    }
}

/// Text maps of the package's files, for UTF-8 → UTF-16 column conversion.
struct SourceText {
    let root: URL
    private var maps: [String: Position.TextMap] = [:]
    private var sources: [String: String] = [:]

    init(root: URL) {
        self.root = root.standardizedFileURL
    }

    /// The identifier (or single character) at a site, for classifying.
    func word(at site: Audit.Site) -> String {
        guard let source = sources[site.path] else { return "" }
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        guard site.line >= 1, site.line <= lines.count else { return "" }
        let utf16 = Array(lines[site.line - 1].utf16)
        var k = site.column - 1
        guard k >= 0, k < utf16.count else { return "" }
        var word: [UInt16] = []
        while k < utf16.count, let scalar = Unicode.Scalar(utf16[k]), scalar == "_" || scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) {
            word.append(utf16[k])
            k += 1
        }
        if word.isEmpty {
            word = [utf16[site.column - 1]]
        }
        return String(decoding: word, as: UTF16.self)
    }

    mutating func site(_ site: Blueprint.Site) throws -> Audit.Site {
        let utf8 = try Position.Coordinate<Position.Unit.UTF8>(line: site.line, column: site.column)
        let utf16 = try map(of: site.path).convert(utf8, to: Position.Unit.UTF16.self)
        return .init(path: site.path, line: utf16.line, column: utf16.column)
    }

    /// A SourceKit location inside `Sources/` of the root, relative.
    func site(of location: SwiftSemanticLocation) -> Audit.Site? {
        let rootPath = root.resolvingSymlinksInPath().path + "/"
        let path = location.uri.standardizedFileURL.resolvingSymlinksInPath().path
        guard path.hasPrefix(rootPath) else { return nil }
        let relative = String(path.dropFirst(rootPath.count))
        guard relative.hasPrefix("Sources/") else { return nil }
        return .init(path: relative, line: location.range.start.line, column: location.range.start.utf16Column)
    }

    private mutating func map(of path: String) throws -> Position.TextMap {
        if let cached = maps[path] { return cached }
        let source: String
        do {
            source = String(decoding: try DataFileReader(root.appendingPathComponent(path)).read().data, as: UTF8.self)
        } catch {
            throw AuditError.unreadable(path)
        }
        let map = Position.TextMap(source: source)
        maps[path] = map
        sources[path] = source
        return map
    }
}
