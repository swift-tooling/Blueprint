import Blueprint
import TestFlows

/// An in-memory world: files are extracted from strings, no file system involved.
enum FixtureWorld {
    struct File {
        let path: String
        let module: String
        let source: String
    }

    static func index(_ files: [File]) -> Blueprint.Index {
        let facts = files.map {
            Blueprint.Extractor.extract(bytes: Array($0.source.utf8), path: $0.path, module: $0.module)
        }
        var seen: Set<String> = []
        let modules = files.compactMap { file -> Blueprint.Module? in
            guard seen.insert(file.module).inserted else { return nil }
            let role: Blueprint.ModuleRole = file.module.hasSuffix("Tests") ? .tests : .source
            return Blueprint.Module(name: file.module, role: role, path: "Sources/\(file.module)")
        }
        return Blueprint.Index.build(root: "/fixture", modules: modules, files: facts)
    }

    /// One file in module `M` at `m.swift`.
    static func single(_ source: String) -> Blueprint.Index {
        index([File(path: "m.swift", module: "M", source: source)])
    }

    /// The edge for `name` at `path:line`, as `relation target basis`; "none" when there is no edge.
    static func site(
        _ index: Blueprint.Index,
        _ path: String,
        _ line: Int,
        _ name: String
    ) -> String {
        let found = index.edges
            .filter { $0.site.path == path && $0.site.line == line && $0.name == name && $0.relation != .implements }
            .sorted { $0.site.column < $1.site.column }
        guard let edge = found.first else { return "none" }
        let target: String
        if let id = edge.target {
            target = index.symbols[id].display
        } else {
            target = "?" + edge.candidates.map { index.symbols[$0].display }.sorted().joined(separator: "|")
        }
        return "\(edge.relation.rawValue) \(target) \(edge.basis.description)"
    }

    /// 1-based line of the first line containing `snippet`.
    static func line(
        _ source: String,
        _ snippet: String
    ) -> Int {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        return (lines.firstIndex { $0.contains(snippet) } ?? -1) + 1
    }

    /// The edge for `name` on the first line of `m.swift` containing `snippet`.
    static func at(
        _ index: Blueprint.Index,
        _ source: String,
        _ snippet: String,
        _ name: String
    ) -> String {
        let found = line(source, snippet)
        guard found > 0 else { return "snippet not found: \(snippet)" }
        return site(index, "m.swift", found, name)
    }

    static func symbol(
        _ index: Blueprint.Index,
        _ query: String
    ) throws -> Int {
        switch index.lookup(query) {
        case let .found(id):
            return id
        case .missing:
            throw TestFlowAssertionFailure(label: query, message: "no symbol")
        case let .similar(ids):
            throw TestFlowAssertionFailure(
                label: query,
                message: "no symbol; close: " + ids.map { index.symbols[$0].display }.joined(separator: ", ")
            )
        case let .ambiguous(ids):
            throw TestFlowAssertionFailure(
                label: query,
                message: "ambiguous: " + ids.map { index.symbols[$0].display }.joined(separator: ", ")
            )
        }
    }
}
