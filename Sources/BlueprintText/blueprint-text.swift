import Blueprint

/// Plain-text renderings of Blueprint results. The CLI prints them; Agentic tools
/// return them as the model-facing text. The structured values stay the record.
public enum BlueprintText {
    public static func find(_ result: Blueprint.FindResult) -> String {
        guard !result.symbols.isEmpty else {
            return "No symbol matches \(result.query)."
        }
        var lines: [String] = []
        if result.match == "similar" {
            lines.append("No exact match for \(result.query). Similar names:")
        } else if result.match == "literal" {
            lines.append("Declarations carrying the literal \(result.query):")
        }
        let rows = result.symbols.enumerated().map { index, s in
            [
                "\(index + 1)",
                s.display,
                s.requirement ? "requirement" : s.kind,
                "\(s.path):\(s.line)",
            ]
        }
        lines += table(rows)
        for (index, s) in result.symbols.enumerated() {
            lines.append("  \(index + 1)  \(s.key)")
        }
        if result.total > result.symbols.count {
            lines.append("(\(result.symbols.count) of \(result.total))")
        }
        return lines.joined(separator: "\n")
    }

    public static func outline(_ outline: Blueprint.Outline) -> String {
        var lines: [String] = []
        var head = outline.path
        if !outline.imports.isEmpty {
            head += "    imports " + outline.imports.joined(separator: ", ")
        }
        lines.append(head)
        for entry in outline.entries {
            let indent = String(repeating: "  ", count: entry.depth + 1)
            var line = indent + pad(entry.kind, 10) + entry.name
            if let detail = entry.detail {
                line += "  " + detail
            }
            line += "  :\(entry.line)"
            lines.append(line)
            for reference in entry.references {
                let ref = indent + "  " + pad(short(reference.relation), 6)
                    + pad(reference.name, 16) + "→ " + pad(reference.target, 34) + reference.basis
                lines.append(ref)
            }
        }
        if !outline.bases.isEmpty {
            let summary = outline.bases.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · ")
            lines.append("")
            lines.append("edges: " + summary)
        }
        return lines.joined(separator: "\n")
    }

    public static func page(_ page: Blueprint.Page) -> String {
        var lines: [String] = []
        lines.append(page.focus.display)
        lines.append(page.focus.key)
        lines.append("\(page.direction.rawValue) · depth \(page.depth) · page \(page.page) of \(page.pages) · \(page.total) total")
        guard !page.rows.isEmpty else {
            lines.append("")
            lines.append("No \(page.direction.rawValue) edges with these settings.")
            return lines.joined(separator: "\n")
        }
        lines.append(
            "resolved \(page.counts["resolved"] ?? 0)  dispatch \(page.counts["dispatch"] ?? 0)  uncertain \(page.counts["uncertain"] ?? 0)"
        )
        var depth = 0
        for row in page.rows {
            if row.depth != depth {
                depth = row.depth
                lines.append("")
                lines.append("depth \(depth)")
            }
            let who: String
            if let symbol = row.symbol {
                who = symbol.display
            } else if row.candidates.count == 1 {
                who = "? " + row.candidates[0]
            } else if !row.candidates.isEmpty {
                who = "? \(row.candidates.count) candidates"
            } else {
                who = "(file level)"
            }
            let label = relationLabel(row.relation, direction: page.direction, viaRequirement: row.via != nil)
            // Deeper rows say when their path is weaker than their own hop.
            let path = row.depth > 1 && row.pathBasis != row.basisKind ? "  (path \(row.pathBasis))" : ""
            lines.append("  " + pad(label, 20) + pad(who, 34) + pad(row.basis, 30) + row.site.description + path)
        }
        lines.append("")
        lines.append("frontier  \(page.frontier.count) node\(page.frontier.count == 1 ? "" : "s") · \(page.furtherEdges) further edge\(page.furtherEdges == 1 ? "" : "s")")
        for node in page.frontier.prefix(8) {
            lines.append("  +\(node.edges)  \(node.symbol.display)")
        }
        if page.page < page.pages {
            lines.append("next page: \(page.page + 1)")
        }
        return lines.joined(separator: "\n")
    }

    public static func statistics(_ s: Blueprint.Statistics) -> String {
        let edges = s.edges.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · ")
        var text = """
        files \(s.files) · lines \(s.lines) · symbols \(s.symbols) · occurrences \(s.occurrences)
        edges: \(edges)
        not linked: local \(s.local) · external \(s.external)
        """
        let phases = ["discover", "extract", "link"].compactMap { name in s.phases[name].map { "\(name) \($0) ms" } }
        if !phases.isEmpty {
            text += "\nphases: " + phases.joined(separator: " · ")
        }
        if !s.withheld.isEmpty {
            text += "\nnot read: \(s.withheld.count)"
            for item in s.withheld {
                text += "\n  \(item.path)  \(item.reason)"
            }
        }
        return text
    }

    public static func contains(_ result: Blueprint.ContainsResult, summary: Bool = false) -> String {
        guard result.total > 0 else {
            return "Nothing contains \(result.text) with these settings."
        }
        let materials = result.materials.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · ")
        var lines = ["\(result.text): \(result.total) match\(result.total == 1 ? "" : "es") in \(result.hits.count) place\(result.hits.count == 1 ? "" : "s") · \(materials)"]
        for hit in result.hits {
            lines.append("")
            if summary {
                lines.removeLast()
                let place = hit.symbol.map { "\($0.display)  \($0.path):\($0.line)" } ?? "(file level)  \(hit.path)"
                lines.append(pad("\(hit.count)", 7) + place)
                continue
            }
            if let symbol = hit.symbol {
                lines.append("\(symbol.display)  (\(hit.count))  \(symbol.path):\(symbol.line)  \(symbol.key)")
            } else {
                lines.append("(file level)  (\(hit.count))  \(hit.path)")
            }
            for match in hit.matches {
                lines.append("  " + pad("\(match.site.line)", 6) + pad(match.material.rawValue, 9) + match.line)
            }
        }
        if result.truncated, !summary {
            lines.append("")
            lines.append("(every place is listed with its count; lines are capped by --limit. --summary lists places only)")
        }
        return lines.joined(separator: "\n")
    }

    public static func report(_ report: Blueprint.Report) -> String {
        var lines = ["\(report.symbols) symbols"]
        lines.append("")
        lines.append("hubs (distinct certain users · edges)")
        for hub in report.hubs {
            lines.append("  " + pad("\(hub.users) · \(hub.edges)", 12) + pad(hub.symbol.display, 48) + "\(hub.symbol.path):\(hub.symbol.line)")
        }
        if !report.crossings.isEmpty {
            lines.append("")
            lines.append("module crossings (certain edges)")
            for crossing in report.crossings {
                lines.append("  " + pad("\(crossing.edges)", 8) + "\(crossing.from) → \(crossing.to)")
            }
        }
        if !report.uncertainOnly.isEmpty {
            lines.append("")
            lines.append("used only uncertainly (candidate or unresolved edges; check before renaming)")
            for item in report.uncertainOnly {
                lines.append("  " + pad("\(item.edges)", 8) + pad(item.symbol.display, 48) + "\(item.symbol.path):\(item.symbol.line)")
            }
        }
        if !report.unreferenced.isEmpty {
            lines.append("")
            lines.append("no references found: \(report.unreferencedTotal) (not public; check before deleting: reflection, frameworks and code outside the world are not seen)")
            for symbol in report.unreferenced {
                lines.append("  " + pad(symbol.kind, 10) + pad(symbol.display, 48) + "\(symbol.path):\(symbol.line)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// `; close: a, b`, for a name nothing carries.
    public static func similar(_ symbols: [Blueprint.SymbolSummary]) -> String {
        symbols.isEmpty ? "" : "; close: " + symbols.map(\.display).joined(separator: ", ")
    }

    public static func ambiguous(_ query: String, _ symbols: [Blueprint.SymbolSummary]) -> String {
        var lines = ["\(query) matches \(symbols.count) symbols; name one by its key or qualified name:"]
        for s in symbols.prefix(12) {
            lines.append("  \(s.display)  \(s.path):\(s.line)  \(s.key)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: helpers

    static func relationLabel(
        _ relation: String,
        direction: Blueprint.Direction,
        viaRequirement: Bool
    ) -> String {
        if viaRequirement {
            return "called via protocol"
        }
        switch (relation, direction) {
        case ("calls", .incoming): return "called from"
        case ("references", .incoming): return "referenced by"
        case ("implements", .incoming): return "implemented by"
        case ("conforms", .incoming): return "conformed to by"
        case ("inherits", .incoming): return "inherited by"
        case ("extends", .incoming): return "extended by"
        case ("annotates", .incoming): return "annotates"
        case ("conforms", .outgoing): return "conforms to"
        default: return relation
        }
    }

    static func short(_ relation: String) -> String {
        switch relation {
        case "references": return "ref"
        case "calls": return "call"
        case "conforms": return "conf"
        case "inherits": return "inh"
        case "extends": return "ext"
        case "implements": return "impl"
        case "annotates": return "attr"
        default: return relation
        }
    }

    static func pad(_ s: String, _ width: Int) -> String {
        s.count >= width ? s + " " : s + String(repeating: " ", count: width - s.count)
    }

    static func table(_ rows: [[String]]) -> [String] {
        guard let columns = rows.map(\.count).max() else { return [] }
        let widths = (0..<columns).map { column in
            rows.map { $0.indices.contains(column) ? $0[column].count : 0 }.max() ?? 0
        }
        return rows.map { row in
            row.enumerated().map { index, cell in
                index == row.count - 1 ? cell : pad(cell, widths[index] + 1)
            }.joined()
        }
    }
}
