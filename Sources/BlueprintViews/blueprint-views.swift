import Blueprint
import Primitives
import Reporting
import Search

/// Blueprint's projections as renderer-neutral documents: what the Agentic
/// tools attach (`ToolPresenting`) and what `blueprint … --view` draws in a
/// terminal. The model never reads these; it gets `BlueprintText`.
///
/// The documents are built from small view values so any surface can supply
/// them: the CLI from the index, the Agentic tools from their recorded output.
public enum BlueprintViews {
    public struct NodeView: Sendable, Codable, Hashable {
        public let key: String
        public let display: String
        public let kind: String
        public let path: String
        public let line: Int

        public init(key: String, display: String, kind: String, path: String, line: Int) {
            self.key = key
            self.display = display
            self.kind = kind
            self.path = path
            self.line = line
        }
    }

    public struct EdgeView: Sendable, Codable, Hashable {
        /// User → used: caller → callee.
        public let source: String
        public let destination: String
        public let relation: String
        public let basis: String
        /// The requirement a dispatch call goes through.
        public let via: String?
        public let path: String
        public let line: Int

        public init(source: String, destination: String, relation: String, basis: String, via: String?, path: String, line: Int) {
            self.source = source
            self.destination = destination
            self.relation = relation
            self.basis = basis
            self.via = via
            self.path = path
            self.line = line
        }
    }

    public struct NeighbourhoodView: Sendable, Codable, Hashable {
        public let focus: String
        public let incoming: Bool
        public let nodes: [NodeView]
        public let edges: [EdgeView]
        public let uncertain: Int
        public let truncated: Bool
        /// The package the symbols belong to, so a host can reopen it
        /// interactively (see `anchor(of:)`).
        public let root: String?

        public init(focus: String, incoming: Bool, nodes: [NodeView], edges: [EdgeView], uncertain: Int, truncated: Bool, root: String? = nil) {
            self.focus = focus
            self.incoming = incoming
            self.nodes = nodes
            self.edges = edges
            self.uncertain = uncertain
            self.truncated = truncated
            self.root = root
        }

        public init(_ hood: Blueprint.Neighbourhood, root: String? = nil) {
            self.init(
                focus: hood.focus,
                incoming: hood.direction == .incoming,
                nodes: hood.graph.nodes.map {
                    NodeView(key: $0.id, display: $0.value.display, kind: $0.value.kind, path: $0.value.path, line: $0.value.line)
                },
                edges: hood.graph.edges.map {
                    EdgeView(
                        source: $0.source,
                        destination: $0.destination,
                        relation: $0.value.relation,
                        basis: $0.value.basis,
                        via: $0.value.via,
                        path: $0.value.site.path,
                        line: $0.value.site.line
                    )
                },
                uncertain: hood.uncertain,
                truncated: hood.truncated,
                root: root
            )
        }
    }

    /// Where a neighbourhood document came from: its focus symbol and package
    /// root, for a host that can open it interactively.
    public struct Anchor: Sendable, Hashable {
        public let focus: String
        public let root: String
        public let incoming: Bool
    }

    public static func anchor(of document: ReportDocument) -> Anchor? {
        guard let row = document.datasets.first(where: { $0.id == "anchor" })?.rows.first,
              let focus = row.sources.first(where: { $0.namespace == "blueprint.focus" })?.identifier,
              let root = row.sources.first(where: { $0.namespace == "blueprint.root" })?.identifier
        else { return nil }
        let direction = row.sources.first { $0.namespace == "blueprint.direction" }?.identifier
        return Anchor(focus: focus, root: root, incoming: direction != "outgoing")
    }

    public struct OutlineRowView: Sendable, Codable, Hashable {
        public let depth: Int
        public let name: String
        public let kind: String
        public let key: String?
        public let line: Int
        public let detail: String?
        public let references: Int

        public init(depth: Int, name: String, kind: String, key: String?, line: Int, detail: String?, references: Int) {
            self.depth = depth
            self.name = name
            self.kind = kind
            self.key = key
            self.line = line
            self.detail = detail
            self.references = references
        }
    }

    public struct OutlineView: Sendable, Codable, Hashable {
        public let path: String
        public let module: String
        /// Edge counts by basis.
        public let bases: [String: Int]
        /// In source order, nested by `depth`.
        public let rows: [OutlineRowView]

        public init(path: String, module: String, bases: [String: Int], rows: [OutlineRowView]) {
            self.path = path
            self.module = module
            self.bases = bases
            self.rows = rows
        }

        public init(_ outline: Blueprint.Outline) {
            self.init(
                path: outline.path,
                module: outline.module,
                bases: outline.bases,
                rows: outline.entries.map {
                    OutlineRowView(
                        depth: $0.depth,
                        name: $0.name,
                        kind: $0.kind,
                        key: $0.key,
                        line: $0.line,
                        detail: $0.detail,
                        references: $0.references.count
                    )
                }
            )
        }
    }

    /// A symbol's neighbourhood: summary facts, the graph, and every drawn edge.
    public static func neighbourhood(_ view: NeighbourhoodView) throws -> ReportDocument {
        let focus = view.nodes.first { $0.key == view.focus }
        let name = focus?.display ?? view.focus
        let title = view.incoming ? "Who uses \(name)" : "What \(name) uses"

        var facts: [ReportBlock.Facts.Fact] = [
            .init("Symbol", name),
            .init("Symbols", "\(view.nodes.count)"),
            .init("Edges", "\(view.edges.count)"),
        ]
        if let focus {
            facts.insert(.init("Declared", "\(focus.path):\(focus.line)"), at: 1)
        }
        if view.uncertain > 0 {
            facts.append(.init("Not drawn", "\(view.uncertain) candidate or unresolved"))
        }
        if view.truncated {
            facts.append(.init("Truncated", "symbol limit reached"))
        }

        let labels = Dictionary(view.nodes.map { ($0.key, $0.display) }, uniquingKeysWith: { first, _ in first })
        let rows = view.edges.map { edge in
            ReportDataset.Row(
                values: [
                    .text(labels[edge.source] ?? edge.source),
                    .text(edge.relation),
                    .text(labels[edge.destination] ?? edge.destination),
                    .text(edge.via.map { "dispatch via \(labels[$0] ?? $0)" } ?? edge.basis),
                    .text("\(edge.path.split(separator: "/").last.map(String.init) ?? edge.path):\(edge.line)"),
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
            coverage: view.truncated ? .unknown : .complete
        )

        // One drawn edge per pair and relation; the table keeps every site.
        var counts: [String: Int] = [:]
        var order: [(source: String, destination: String, label: String)] = []
        for edge in view.edges {
            let label = edge.via != nil ? "dispatch" : edge.relation
            let key = [edge.source, edge.destination, label].joined(separator: "\u{1F}")
            if counts[key] == nil {
                order.append((edge.source, edge.destination, label))
            }
            counts[key, default: 0] += 1
        }
        let graph = ReportBlock.Graph(
            title: nil,
            nodes: view.nodes.map { .init(id: $0.key, label: $0.display, kind: $0.kind) },
            edges: order.enumerated().map { index, edge in
                let count = counts[[edge.source, edge.destination, edge.label].joined(separator: "\u{1F}")] ?? 1
                return .init(
                    id: "\(index)",
                    source: edge.source,
                    destination: edge.destination,
                    label: count > 1 ? "\(edge.label) ×\(count)" : edge.label
                )
            }
        )

        // Not drawn: which symbol and package this is, for interactive hosts.
        var datasets = [edges]
        if let root = view.root {
            datasets.append(
                try ReportDataset(
                    id: "anchor",
                    columns: [StructuredField("focus", kind: .text)],
                    rows: [
                        ReportDataset.Row(
                            values: [.text(view.focus)],
                            sources: [
                                ReportSource(namespace: "blueprint.focus", identifier: view.focus),
                                ReportSource(namespace: "blueprint.root", identifier: root),
                                ReportSource(namespace: "blueprint.direction", identifier: view.incoming ? "incoming" : "outgoing"),
                            ]
                        ),
                    ],
                    coverage: .complete
                )
            )
        }

        return try ReportDocument(
            title: title,
            datasets: datasets,
            blocks: [
                .facts(.init(facts: facts)),
                .graph(graph),
                .table(.init(dataset: "edges", columns: ["from", "relation", "to", "basis", "site"], title: "Edges")),
            ]
        )
    }

    /// Only the graph: for a small map beside other views.
    public static func map(_ view: NeighbourhoodView) throws -> ReportDocument {
        let full = try neighbourhood(view)
        return try ReportDocument(title: full.title, datasets: [], blocks: full.blocks.filter {
            if case .graph = $0 { return true }
            return false
        })
    }

    public struct ReportRow: Sendable, Codable, Hashable {
        public let key: String
        public let display: String
        public let path: String
        public let line: Int
        /// Users for a hub, uncertain edges for an uncertain-only symbol, 0 otherwise.
        public let count: Int

        public init(key: String, display: String, path: String, line: Int, count: Int) {
            self.key = key
            self.display = display
            self.path = path
            self.line = line
            self.count = count
        }
    }

    public struct CrossingRow: Sendable, Codable, Hashable {
        public let from: String
        public let to: String
        public let edges: Int

        public init(from: String, to: String, edges: Int) {
            self.from = from
            self.to = to
            self.edges = edges
        }
    }

    public struct ReportView: Sendable, Codable, Hashable {
        public let symbols: Int
        public let hubs: [ReportRow]
        public let crossings: [CrossingRow]
        public let uncertainOnly: [ReportRow]
        public let unreferenced: [ReportRow]
        public let unreferencedTotal: Int

        public init(symbols: Int, hubs: [ReportRow], crossings: [CrossingRow], uncertainOnly: [ReportRow], unreferenced: [ReportRow], unreferencedTotal: Int) {
            self.symbols = symbols
            self.hubs = hubs
            self.crossings = crossings
            self.uncertainOnly = uncertainOnly
            self.unreferenced = unreferenced
            self.unreferencedTotal = unreferencedTotal
        }

        public init(_ report: Blueprint.Report) {
            func row(_ s: Blueprint.SymbolSummary, _ count: Int) -> ReportRow {
                ReportRow(key: s.key, display: s.display, path: s.path, line: s.line, count: count)
            }
            self.init(
                symbols: report.symbols,
                hubs: report.hubs.map { row($0.symbol, $0.users) },
                crossings: report.crossings.map { CrossingRow(from: $0.from, to: $0.to, edges: $0.edges) },
                uncertainOnly: report.uncertainOnly.map { row($0.symbol, $0.edges) },
                unreferenced: report.unreferenced.map { row($0, 0) },
                unreferencedTotal: report.unreferencedTotal
            )
        }
    }

    /// The hub report: hubs, module crossings, uncertain-only and unreferenced symbols.
    public static func report(_ view: ReportView) throws -> ReportDocument {
        func symbolRows(_ items: [ReportRow]) -> [ReportDataset.Row] {
            items.map { item in
                ReportDataset.Row(
                    values: [.text(item.display), .integer(Int64(item.count)), .text("\(item.path):\(item.line)")],
                    sources: [ReportSource(namespace: "blueprint.symbol", identifier: item.key)]
                )
            }
        }
        let symbolColumns = [
            StructuredField("symbol", kind: .text),
            StructuredField("count", kind: .integer),
            StructuredField("declared", kind: .text),
        ]
        let hubs = try ReportDataset(id: "hubs", columns: symbolColumns, rows: symbolRows(view.hubs), coverage: .complete)
        let crossings = try ReportDataset(
            id: "crossings",
            columns: [StructuredField("from", kind: .text), StructuredField("to", kind: .text), StructuredField("edges", kind: .integer)],
            rows: view.crossings.map { .init(values: [.text($0.from), .text($0.to), .integer(Int64($0.edges))]) },
            coverage: .complete
        )
        let uncertain = try ReportDataset(id: "uncertain", columns: symbolColumns, rows: symbolRows(view.uncertainOnly), coverage: .complete)
        let unreferenced = try ReportDataset(
            id: "unreferenced", columns: symbolColumns, rows: symbolRows(view.unreferenced),
            coverage: view.unreferenced.count < view.unreferencedTotal ? .partial(offset: 0, total: view.unreferencedTotal) : .complete
        )
        var blocks: [ReportBlock] = [
            .facts(.init(facts: [
                .init("Symbols", "\(view.symbols)"),
                .init("Unreferenced", "\(view.unreferencedTotal) (check before deleting)"),
            ])),
            .table(.init(dataset: "hubs", columns: ["symbol", "count", "declared"], title: "Hubs (distinct certain users)")),
        ]
        if !view.crossings.isEmpty {
            blocks.append(.table(.init(dataset: "crossings", columns: ["from", "to", "edges"], title: "Module crossings")))
        }
        if !view.uncertainOnly.isEmpty {
            blocks.append(.table(.init(dataset: "uncertain", columns: ["symbol", "count", "declared"], title: "Used only uncertainly")))
        }
        if !view.unreferenced.isEmpty {
            blocks.append(.table(.init(dataset: "unreferenced", columns: ["symbol", "declared"], title: "No references found")))
        }
        return try ReportDocument(title: "Code report", datasets: [hubs, crossings, uncertain, unreferenced], blocks: blocks)
    }

    public static func report(_ report: Blueprint.Report) throws -> ReportDocument {
        try self.report(ReportView(report))
    }

    /// The places holding a text, most matches first: what the Agentic tool
    /// attaches. `count` is matches in the place; line 0 means file level.
    public static func places(text: String, total: Int, places rows: [ReportRow]) throws -> ReportDocument {
        let places = try ReportDataset(
            id: "places",
            columns: [
                StructuredField("count", kind: .integer),
                StructuredField("symbol", kind: .text),
                StructuredField("declared", kind: .text),
            ],
            rows: rows.map { row in
                let file = row.path.split(separator: "/").last.map(String.init) ?? row.path
                return ReportDataset.Row(
                    values: [
                        .integer(Int64(row.count)),
                        .text(row.display),
                        .text(row.line > 0 ? "\(file):\(row.line)" : file),
                    ],
                    sources: row.key.isEmpty ? [] : [ReportSource(namespace: "blueprint.symbol", identifier: row.key)]
                )
            },
            coverage: .complete
        )
        return try ReportDocument(
            title: "Contains \(text)",
            datasets: [places],
            blocks: [
                .facts(.init(facts: [
                    .init("Matches", "\(total)"),
                    .init("Places", "\(rows.count)"),
                ])),
                .table(.init(dataset: "places", columns: ["count", "symbol", "declared"], title: "Places")),
            ]
        )
    }

    /// Content matches: every place with its count, then (unless `summary`)
    /// one row per listed match.
    public static func contains(_ result: Blueprint.ContainsResult, summary: Bool = false) throws -> ReportDocument {
        let places = try ReportDataset(
            id: "places",
            columns: [
                StructuredField("count", kind: .integer),
                StructuredField("symbol", kind: .text),
                StructuredField("declared", kind: .text),
            ],
            rows: result.hits.map { hit in
                ReportDataset.Row(
                    values: [
                        .integer(Int64(hit.count)),
                        .text(hit.symbol?.display ?? "(file level)"),
                        .text("\(hit.path.split(separator: "/").last.map(String.init) ?? hit.path)" + (hit.symbol.map { ":\($0.line)" } ?? "")),
                    ],
                    sources: hit.symbol.map { [ReportSource(namespace: "blueprint.symbol", identifier: $0.key)] } ?? []
                )
            },
            coverage: .complete
        )
        var rows: [ReportDataset.Row] = []
        for hit in result.hits {
            for match in hit.matches {
                rows.append(
                    ReportDataset.Row(
                        values: [
                            .text(hit.symbol?.display ?? "(file level)"),
                            .text(match.material.rawValue),
                            .text("\(match.site.path.split(separator: "/").last.map(String.init) ?? match.site.path):\(match.site.line)"),
                            .text(match.line),
                        ],
                        sources: hit.symbol.map { [ReportSource(namespace: "blueprint.symbol", identifier: $0.key)] } ?? []
                    )
                )
            }
        }
        let matches = try ReportDataset(
            id: "matches",
            columns: [
                StructuredField("symbol", kind: .text),
                StructuredField("material", kind: .text),
                StructuredField("site", kind: .text),
                StructuredField("line", kind: .text),
            ],
            rows: rows,
            coverage: result.truncated ? .partial(offset: 0, total: result.total) : .complete
        )
        let materials = result.materials.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · ")
        var blocks: [ReportBlock] = [
            .facts(.init(facts: [
                .init("Matches", "\(result.total)"),
                .init("Places", "\(result.hits.count)"),
                .init("Material", materials.isEmpty ? "—" : materials),
            ])),
            .table(.init(dataset: "places", columns: ["count", "symbol", "declared"], title: "Places")),
        ]
        if !summary {
            blocks.append(.table(.init(dataset: "matches", columns: ["symbol", "material", "site", "line"], title: "Matches")))
        }
        return try ReportDocument(title: "Contains \(result.text)", datasets: [places, matches], blocks: blocks)
    }

    public static func neighbourhood(_ hood: Blueprint.Neighbourhood) throws -> ReportDocument {
        try neighbourhood(NeighbourhoodView(hood))
    }

    /// A file's declarations, nested, with how many references each makes.
    public static func outline(_ view: OutlineView) throws -> ReportDocument {
        // Nested rows drop their owner's prefix: indentation shows it.
        var owners: [String] = []
        let names = view.rows.map { row -> String in
            owners = Array(owners.prefix(row.depth))
            let owner = owners.last
            owners.append(row.name)
            if let owner, row.name.hasPrefix(owner + ".") {
                return String(row.name.dropFirst(owner.count + 1))
            }
            return row.name
        }
        let rows = zip(view.rows, names).map { row, name in
            ReportDataset.Row(
                values: [
                    .text(String(repeating: "  ", count: row.depth) + name),
                    .text(row.kind),
                    .integer(Int64(row.line)),
                    row.detail.map { .text($0) },
                    .integer(Int64(row.references)),
                ],
                sources: row.key.map { [ReportSource(namespace: "blueprint.symbol", identifier: $0)] } ?? []
            )
        }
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
            .init("File", view.path),
            .init("Module", view.module),
            .init("Declarations", "\(view.rows.count)"),
        ]
        if !view.bases.isEmpty {
            let bases = view.bases.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · ")
            facts.append(.init("Edges", bases))
        }
        return try ReportDocument(
            title: "Outline of \(view.path)",
            datasets: [declarations],
            blocks: [
                .facts(.init(facts: facts)),
                .table(.init(dataset: "declarations", columns: ["declaration", "kind", "line", "detail", "references"])),
            ]
        )
    }

    public static func outline(_ outline: Blueprint.Outline) throws -> ReportDocument {
        try self.outline(OutlineView(outline))
    }
}
