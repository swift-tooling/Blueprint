import Primitives

/// The index seen through Primitives' shapes, for every surface that draws
/// it (the Agentic tools, the CLI, views): a symbol's neighbourhood as a
/// `Graph`, a file's declarations as a `Tree`.
public extension Blueprint {
    /// Symbols (by key) and the certain edges between them. An edge runs from
    /// the user to the used: caller → callee, conformer → protocol.
    typealias SymbolGraph = Graph<String, SymbolSummary, Int, GraphEdge>

    struct GraphEdge: Sendable, Codable, Hashable {
        public let relation: String
        public let basis: String
        public let basisKind: String
        public let site: Site
        /// A call through this requirement reaches the destination at run time.
        public let via: String?
    }

    struct NeighbourhoodRequest: Sendable, Codable, Hashable {
        public var symbol: Int
        public var direction: Direction
        public var depth: Int
        /// At most this many symbols; the walk stops adding beyond it.
        public var limit: Int
        /// Count calls to a requirement as callers of its implementations.
        public var dispatch: Bool

        public init(
            symbol: Int,
            direction: Direction = .incoming,
            depth: Int = 1,
            limit: Int = 60,
            dispatch: Bool = true
        ) {
            self.symbol = symbol
            self.direction = direction
            self.depth = depth
            self.limit = limit
            self.dispatch = dispatch
        }
    }

    struct Neighbourhood: Sendable {
        public let focus: String
        public let direction: Direction
        public let graph: SymbolGraph
        /// Candidate and unresolved edges met on the way: not drawn, since
        /// they name no single symbol.
        public let uncertain: Int
        /// The walk reached `limit` before `depth`.
        public let truncated: Bool
        /// Per symbol key: the weakest basis on its path from the focus.
        public let certainty: [String: BasisKind]
    }

    /// One declaration of a file and what it contains.
    typealias OutlineTree = Tree<OutlineEntry>
}

public extension Blueprint.Index {
    /// A symbol's certain neighbourhood, `depth` steps out, as a graph.
    func neighbourhood(_ request: Blueprint.NeighbourhoodRequest) -> Blueprint.Neighbourhood {
        let expand = Blueprint.ExpandRequest(
            symbol: request.symbol,
            direction: request.direction,
            depth: request.depth,
            dispatch: request.dispatch,
            uncertain: true
        )
        var nodes: [Int] = [request.symbol]
        var seen: Set<Int> = [request.symbol]
        var drawn: [Blueprint.SymbolGraph.Edge] = []
        var drawnKeys: Set<[Int]> = []
        var uncertain = 0
        var truncated = false
        var layer = [request.symbol]
        var certainty: [Int: Blueprint.BasisKind] = [request.symbol: .lexical]

        depthLoop: for _ in 1...max(1, request.depth) {
            var next: [Int] = []
            for id in layer {
                let parent = certainty[id] ?? .lexical
                for step in steps(from: id, request: expand) {
                    let edge = step.edge
                    guard let neighbour = step.neighbour, step.via != nil || edge.basis.kind.isCertainSite else {
                        uncertain += 1
                        continue
                    }
                    let hop = step.via != nil ? Blueprint.BasisKind.dispatch : edge.basis.kind
                    let path = Blueprint.BasisKind.weakest(parent, hop)
                    if !seen.contains(neighbour) {
                        guard nodes.count < request.limit else {
                            truncated = true
                            break depthLoop
                        }
                        seen.insert(neighbour)
                        nodes.append(neighbour)
                        next.append(neighbour)
                        certainty[neighbour] = path
                    } else if let known = certainty[neighbour], path.weakness < known.weakness {
                        // A stronger path to a symbol already reached wins.
                        certainty[neighbour] = path
                    }
                    // User → used, whichever way the walk went.
                    let (source, destination) = request.direction == .incoming ? (neighbour, id) : (id, neighbour)
                    guard drawnKeys.insert([edge.id, source, destination]).inserted else { continue }
                    let kind = step.via != nil ? Blueprint.BasisKind.dispatch : edge.basis.kind
                    drawn.append(
                        .init(
                            id: drawn.count,
                            source: symbols[source].key,
                            destination: symbols[destination].key,
                            value: Blueprint.GraphEdge(
                                relation: edge.relation.rawValue,
                                basis: step.via != nil ? "dispatch" : edge.basis.description,
                                basisKind: kind.rawValue,
                                site: edge.site,
                                via: step.via.map { symbols[$0].key }
                            )
                        )
                    )
                }
            }
            layer = next
            if layer.isEmpty {
                break
            }
        }

        let graphNodes = nodes.map { Blueprint.SymbolGraph.Node(id: symbols[$0].key, value: summary($0)) }
        // Keys are unique and every edge joins two listed nodes.
        let graph: Blueprint.SymbolGraph
        do {
            graph = try Blueprint.SymbolGraph(nodes: graphNodes, edges: drawn)
        } catch {
            preconditionFailure("neighbourhood graph broke its invariant: \(error)")
        }
        return Blueprint.Neighbourhood(
            focus: symbols[request.symbol].key,
            direction: request.direction,
            graph: graph,
            uncertain: uncertain,
            truncated: truncated,
            certainty: Dictionary(uniqueKeysWithValues: certainty.map { (symbols[$0.key].key, $0.value) })
        )
    }

    /// A file's declarations nested as written, each with its references.
    func outlineTree(path: String) -> Blueprint.OutlineTree? {
        guard let outline = outline(path: path) else { return nil }
        return Self.nest(outline.entries)
    }

    /// Flat entries with depths → a tree, keeping source order.
    internal static func nest(_ entries: [Blueprint.OutlineEntry]) -> Blueprint.OutlineTree {
        var index = 0
        func children(atDepth depth: Int) -> [Blueprint.OutlineTree.Node] {
            var nodes: [Blueprint.OutlineTree.Node] = []
            while index < entries.count, entries[index].depth >= depth {
                let entry = entries[index]
                index += 1
                let inner = children(atDepth: entry.depth + 1)
                nodes.append(.init(entry, children: inner))
            }
            return nodes
        }
        return Blueprint.OutlineTree(roots: children(atDepth: 0))
    }
}
