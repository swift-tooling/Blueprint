import Foundation
import Readers

/// Text anywhere in the sources, mapped to the symbol it sits in: where
/// `find` matches names, `contains` matches contents (a CSS variable in a
/// component's strings, a phrase in a comment, a call spelled in code).
public extension Blueprint {
    /// Which material a match is in.
    enum Material: String, Sendable, Codable, Hashable, CaseIterable {
        /// Inside a string literal.
        case literal
        /// Inside a comment.
        case comment
        /// Code: identifiers, operators, punctuation.
        case code
    }

    struct ContainsRequest: Sendable, Codable, Hashable {
        public var text: String
        public var materials: Set<Material>
        /// Lines containing any of these are left out.
        public var excluding: [String]
        public var ignoreCase: Bool
        /// Leave out test and benchmark modules.
        public var sourcesOnly: Bool
        /// At most this many matches are listed (all are counted).
        public var limit: Int

        public init(
            text: String,
            materials: Set<Material> = Set(Material.allCases),
            excluding: [String] = [],
            ignoreCase: Bool = false,
            sourcesOnly: Bool = false,
            limit: Int = 200
        ) {
            self.text = text
            self.materials = materials
            self.excluding = excluding
            self.ignoreCase = ignoreCase
            self.sourcesOnly = sourcesOnly
            self.limit = limit
        }
    }

    struct ContentMatch: Sendable, Codable, Hashable {
        public let site: Site
        public let material: Material
        /// The line, trimmed.
        public let line: String
    }

    /// The matches inside one symbol (innermost declaration around them), or
    /// at file level when `symbol` is nil.
    struct ContentHit: Sendable, Codable, Hashable {
        public let symbol: SymbolSummary?
        public let path: String
        /// Every match in it, listed or not.
        public let count: Int
        /// The listed ones (the request's limit caps lines, not places).
        public let matches: [ContentMatch]
    }

    struct ContainsResult: Sendable, Codable, Hashable {
        public let text: String
        /// Matches counted, listed or not.
        public let total: Int
        /// Symbols (and files) holding them, most matches first.
        public let hits: [ContentHit]
        /// Matches by material.
        public let materials: [String: Int]
        public let truncated: Bool
    }
}

public extension Blueprint.Index {
    /// `read` supplies a file's bytes by path; the default reads it from disk
    /// under the world's root.
    func contains(
        _ request: Blueprint.ContainsRequest,
        read: ((String) -> [UInt8]?)? = nil
    ) -> Blueprint.ContainsResult {
        guard !request.text.isEmpty else {
            return .init(text: request.text, total: 0, hits: [], materials: [:], truncated: false)
        }
        let needle = Array((request.ignoreCase ? request.text.lowercased() : request.text).utf8)
        let excluding = request.excluding.map { request.ignoreCase ? $0.lowercased() : $0 }
        let testModules = Set(modules.filter { $0.role != .source }.map(\.name))

        var total = 0
        var listed = 0
        var byMaterial: [String: Int] = [:]
        // Hits keyed by symbol id, or by path for file-level matches; every
        // match is counted toward its place, only `limit` are listed.
        var bySymbol: [Int: [Blueprint.ContentMatch]] = [:]
        var byFile: [String: [Blueprint.ContentMatch]] = [:]
        var symbolCounts: [Int: Int] = [:]
        var fileCounts: [String: Int] = [:]

        for (f, facts) in files.enumerated() {
            if request.sourcesOnly, testModules.contains(facts.module) {
                continue
            }
            let bytes: [UInt8]
            if let read {
                guard let supplied = read(facts.path) else { continue }
                bytes = supplied
            } else {
                let url = URL(fileURLWithPath: root).appendingPathComponent(facts.path)
                guard let data = try? DataFileReader(url).read().data else { continue }
                bytes = Array(data)
            }
            var haystack = bytes
            if request.ignoreCase {
                // Lowercasing can change byte lengths outside ASCII; offsets
                // must stay those of the file, so such files compare as written.
                let lowered = Array(String(decoding: bytes, as: UTF8.self).lowercased().utf8)
                if lowered.count == bytes.count {
                    haystack = lowered
                }
            }
            let offsets = Self.occurrences(of: needle, in: haystack)
            guard !offsets.isEmpty else { continue }

            let tokens = Blueprint.Scanner.scan(bytes)
            let lineStarts = Self.lineStarts(bytes)
            for offset in offsets {
                let material = Self.material(at: offset, tokens: tokens)
                guard request.materials.contains(material) else { continue }
                let lineIndex = Self.lineIndex(of: offset, in: lineStarts)
                let lineEnd = lineIndex + 1 < lineStarts.count ? lineStarts[lineIndex + 1] - 1 : bytes.count
                let lineBytes = bytes[lineStarts[lineIndex]..<max(lineStarts[lineIndex], lineEnd)]
                let lineText = String(decoding: lineBytes, as: UTF8.self)
                let comparable = request.ignoreCase ? lineText.lowercased() : lineText
                if excluding.contains(where: { !$0.isEmpty && comparable.contains($0) }) {
                    continue
                }
                total += 1
                byMaterial[material.rawValue, default: 0] += 1
                let symbol = enclosingSymbol(file: f, line: lineIndex + 1)
                if let symbol {
                    symbolCounts[symbol, default: 0] += 1
                } else {
                    fileCounts[facts.path, default: 0] += 1
                }
                guard listed < request.limit else { continue }
                listed += 1
                let match = Blueprint.ContentMatch(
                    site: Blueprint.Site(path: facts.path, line: lineIndex + 1, column: offset - lineStarts[lineIndex] + 1),
                    material: material,
                    line: lineText.trimmingSpaces()
                )
                if let symbol {
                    bySymbol[symbol, default: []].append(match)
                } else {
                    byFile[facts.path, default: []].append(match)
                }
            }
        }

        var hits = symbolCounts.map { id, count in
            Blueprint.ContentHit(symbol: summary(id), path: symbols[id].path, count: count, matches: bySymbol[id] ?? [])
        }
        hits += fileCounts.map { path, count in
            Blueprint.ContentHit(symbol: nil, path: path, count: count, matches: byFile[path] ?? [])
        }
        hits.sort { ($0.count, $1.path, $1.symbol?.line ?? 0) > ($1.count, $0.path, $0.symbol?.line ?? 0) }
        return Blueprint.ContainsResult(
            text: request.text,
            total: total,
            hits: hits,
            materials: byMaterial,
            truncated: total > listed
        )
    }

    /// The innermost symbol whose declaration spans `line`: its body from the
    /// declaration line to the closing brace; without a body (`let css = """…"""`),
    /// up to the next declaration beside it or the end of its scope.
    func enclosingSymbol(file f: Int, line: Int) -> Int? {
        let facts = files[f]
        let lastLine = facts.lineCount
        var best: (symbol: Int, span: Int)?
        for (d, declaration) in facts.declarations.enumerated() where !declaration.isLocal {
            guard let symbol = symbolByDeclaration[f][d], declaration.line <= line else { continue }
            let end: Int
            if let body = declaration.body, let closing = facts.scopes[body].endLine {
                end = closing
            } else {
                let sibling = facts.declarations[(d + 1)...].first { !$0.isLocal && $0.scope == declaration.scope && $0.line > declaration.line }
                let scopeEnd = facts.scopes[declaration.scope].endLine ?? lastLine
                end = min(sibling.map { $0.line - 1 } ?? scopeEnd, scopeEnd)
            }
            guard line <= end else { continue }
            let span = end - declaration.line
            if best == nil || span < best!.span {
                best = (symbol, span)
            }
        }
        return best?.symbol
    }

    // MARK: text

    static func occurrences(of needle: [UInt8], in haystack: [UInt8]) -> [Int] {
        guard !needle.isEmpty, haystack.count >= needle.count else { return [] }
        var result: [Int] = []
        let first = needle[0]
        var i = 0
        let last = haystack.count - needle.count
        while i <= last {
            if haystack[i] == first {
                var j = 1
                while j < needle.count, haystack[i + j] == needle[j] {
                    j += 1
                }
                if j == needle.count {
                    result.append(i)
                    i += needle.count
                    continue
                }
            }
            i += 1
        }
        return result
    }

    static func lineStarts(_ bytes: [UInt8]) -> [Int] {
        var starts = [0]
        for (index, byte) in bytes.enumerated() where byte == UInt8(ascii: "\n") {
            starts.append(index + 1)
        }
        return starts
    }

    static func lineIndex(of offset: Int, in starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    /// A string segment holds a literal; any other token is code; what lies
    /// between tokens (outside whitespace) is a comment or a string's quotes.
    static func material(at offset: Int, tokens: [Blueprint.Token]) -> Blueprint.Material {
        var low = 0
        var high = tokens.count - 1
        var found: Blueprint.Token?
        while low <= high {
            let mid = (low + high) / 2
            let token = tokens[mid]
            if offset < Int(token.start) {
                high = mid - 1
            } else if offset >= Int(token.end) {
                low = mid + 1
            } else {
                found = token
                break
            }
        }
        guard let token = found else { return .comment }
        return token.kind == .string ? .literal : .code
    }
}
