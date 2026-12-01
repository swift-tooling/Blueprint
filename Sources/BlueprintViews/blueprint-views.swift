import Blueprint
import Primitives
import Reporting
import Search

/// Blueprint's projections as renderer-neutral documents: what the Agentic
/// tools attach (`ToolPresenting`) and what `blueprint … --view` draws in a
/// terminal. The model never reads these; it gets `BlueprintText`.
public enum BlueprintViews {
    /// A symbol's neighbourhood: summary facts, the graph, and every drawn edge.
    public static func neighbourhood(_ hood: Blueprint.Neighbourhood) throws -> ReportDocument {
        let graph = hood.graph
        let focus = graph.nodes.first { $0.id == hood.focus }?.value
        let name = focus?.display ?? hood.focus
        let title = hood.direction == .incoming ? "Who uses \(name)" : "What \(name) uses"

        var facts: [ReportBlock.Facts.Fact] = [
            .init("Symbol", name),
            .init("Symbols", "\(graph.nodes.count)"),
            .init("Edges", "\(graph.edges.count)"),
        ]
        if let focus {
            facts.insert(.init("Declared", "\(focus.path):\(focus.line)"), at: 1)
        }
        if hood.uncertain > 0 {
            facts.append(.init("Not drawn", "\(hood.uncertain) candidate or unresolved"))
        }
        if hood.truncated {
            facts.append(.init("Truncated", "symbol limit reached"))
        }

        let labels = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0.value.display) })
        let rows = graph.edges.map { edge in
            ReportDataset.Row(
                values: [
                    .text(labels[edge.source] ?? edge.source),
                    .text(edge.value.relation),
                    .text(labels[edge.destination] ?? edge.destination),
                    .text(edge.value.via.map { "dispatch via \(labels[$0] ?? $0)" } ?? edge.value.basis),
                    .text("\(edge.value.site.path):\(edge.value.site.line)"),
                ],
                sources: [ReportSource(namespace: "blueprint.symbol", identifier: edge.source)]
            )
        }
        let edges = try ReportDataset(
            id: "edges",
            columns: [
                StructuredField("from", kind: .text),
                StructuredField("relation", kind: .text),
                StructuredField("to", kind: .text),
                StructuredField("basis", kind: .text),
                StructuredField("site", kind: .text),
            ],
            rows: rows,
            coverage: hood.truncated ? .unknown : .complete
        )

        let reportGraph = ReportBlock.Graph(
            title: nil,
            nodes: graph.nodes.map { .init(id: $0.id, label: $0.value.display, kind: $0.value.kind) },
            edges: graph.edges.map { edge in
                .init(
                    id: "\(edge.id)",
                    source: edge.source,
                    destination: edge.destination,
                    label: edge.value.via != nil ? "dispatch" : edge.value.relation
                )
            }
        )

        return try ReportDocument(
            title: title,
            datasets: [edges],
            blocks: [
                .facts(.init(facts: facts)),
                .graph(reportGraph),
                .table(.init(dataset: "edges", columns: ["from", "relation", "to", "basis", "site"], title: "Edges")),
            ]
        )
    }

    /// A file's declarations, nested, with how many references each makes.
    public static func outline(_ outline: Blueprint.Outline, tree: Blueprint.OutlineTree) throws -> ReportDocument {
        var rows: [ReportDataset.Row] = []
        func add(_ nodes: [Blueprint.OutlineTree.Node], depth: Int) {
            for node in nodes {
                let entry = node.value
                rows.append(
                    ReportDataset.Row(
                        values: [
                            .text(String(repeating: "  ", count: depth) + entry.name),
                            .text(entry.kind),
                            .integer(Int64(entry.line)),
                            entry.detail.map { .text($0) },
                            .integer(Int64(entry.references.count)),
                        ],
                        sources: entry.key.map { [ReportSource(namespace: "blueprint.symbol", identifier: $0)] } ?? []
                    )
                )
                add(node.children, depth: depth + 1)
            }
        }
        add(tree.roots, depth: 0)
        let declarations = try ReportDataset(
            id: "declarations",
            columns: [
                StructuredField("declaration", kind: .text),
                StructuredField("kind", kind: .text),
                StructuredField("line", kind: .integer),
                StructuredField("detail", kind: .text),
                StructuredField("references", kind: .integer),
            ],
            rows: rows,
            coverage: .complete
        )
        var facts: [ReportBlock.Facts.Fact] = [
            .init("File", outline.path),
            .init("Module", outline.module),
            .init("Declarations", "\(outline.entries.count)"),
        ]
        if !outline.bases.isEmpty {
            let bases = outline.bases.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · ")
            facts.append(.init("Edges", bases))
        }
        return try ReportDocument(
            title: "Outline of \(outline.path)",
            datasets: [declarations],
            blocks: [
                .facts(.init(facts: facts)),
                .table(.init(dataset: "declarations", columns: ["declaration", "kind", "line", "detail", "references"])),
            ]
        )
    }
}
