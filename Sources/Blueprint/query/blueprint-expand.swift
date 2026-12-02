public extension Blueprint {
    enum Direction: String, Sendable, Codable, Hashable {
        case incoming
        case outgoing
    }

    struct ExpandRequest: Sendable, Codable, Hashable {
        public var symbol: Int
        public var direction: Direction
        public var depth: Int
        public var page: Int
        public var pageSize: Int
        /// Count calls to a requirement as callers of its implementations.
        public var dispatch: Bool
        /// Include candidates and unresolved edges.
        public var uncertain: Bool

        public init(
            symbol: Int,
            direction: Direction = .incoming,
            depth: Int = 1,
            page: Int = 1,
            pageSize: Int = 20,
            dispatch: Bool = true,
            uncertain: Bool = true
        ) {
            self.symbol = symbol
            self.direction = direction
            self.depth = depth
            self.page = page
            self.pageSize = pageSize
            self.dispatch = dispatch
            self.uncertain = uncertain
        }
    }

    struct PageRow: Sendable, Codable, Hashable {
        public let depth: Int
        public let relation: String
        /// Reached through a requirement this symbol implements.
        public let via: String?
        /// The neighbour, when the edge names one symbol.
        public let symbol: SymbolSummary?
        /// For candidates and unresolved edges.
        public let candidates: [String]
        public let site: Site
        public let basis: String
        public let basisKind: String
        /// The weakest basis on the path from the focus to this row: a row
        /// two hops out is only as certain as its weakest hop.
        public let pathBasis: String
    }

    struct FrontierNode: Sendable, Codable, Hashable {
        public let symbol: SymbolSummary
        public let edges: Int
    }

    struct Page: Sendable, Codable, Hashable {
        public let focus: SymbolSummary
        public let direction: Direction
        public let depth: Int
        public let page: Int
        public let pages: Int
        public let total: Int
        public let rows: [PageRow]
        /// Neighbours of this page's rows beyond the requested depth.
        public let frontier: [FrontierNode]
        public let furtherEdges: Int
        /// Rows on this page by basis: resolved, dispatch, uncertain.
        public let counts: [String: Int]
    }
}

struct Step {
    var edge: Blueprint.Edge
    var neighbour: Int?
    var via: Int?
}

public extension Blueprint.Index {
    func expand(_ request: Blueprint.ExpandRequest) -> Blueprint.Page {
        let depthLimit = max(1, request.depth)
        let pageSize = max(1, request.pageSize)

        struct Found {
            var step: Step
            var depth: Int
            var path: Blueprint.BasisKind
        }

        var order: [Found] = []
        var seen: Set<Int> = [request.symbol]
        var seenSites: Set<Int> = []
        var layer = [request.symbol]
        // How certain each reached symbol is: the weakest hop from the focus.
        var certainty: [Int: Blueprint.BasisKind] = [request.symbol: .lexical]
        for depth in 1...depthLimit {
            var next: [Int] = []
            for id in layer {
                let parent = certainty[id] ?? .lexical
                for step in steps(from: id, request: request) {
                    let kind = step.via != nil ? Blueprint.BasisKind.dispatch : step.edge.basis.kind
                    let path = Blueprint.BasisKind.weakest(parent, kind)
                    if let neighbour = step.neighbour {
                        guard seen.insert(neighbour).inserted else { continue }
                        certainty[neighbour] = path
                        next.append(neighbour)
                    } else {
                        guard seenSites.insert(step.edge.id).inserted else { continue }
                    }
                    order.append(Found(step: step, depth: depth, path: path))
                }
            }
            layer = next
            if layer.isEmpty {
                break
            }
        }

        let pages = max(1, (order.count + pageSize - 1) / pageSize)
        let page = min(max(1, request.page), pages)
        let slice = order.dropFirst((page - 1) * pageSize).prefix(pageSize)

        var counts: [String: Int] = ["resolved": 0, "dispatch": 0, "uncertain": 0]
        var rows: [Blueprint.PageRow] = []
        for found in slice {
            let edge = found.step.edge
            let kind = found.step.via != nil ? Blueprint.BasisKind.dispatch : edge.basis.kind
            if kind.isResolved {
                counts["resolved", default: 0] += 1
            } else if kind == .dispatch {
                counts["dispatch", default: 0] += 1
            } else {
                counts["uncertain", default: 0] += 1
            }
            rows.append(
                Blueprint.PageRow(
                    depth: found.depth,
                    relation: edge.relation.rawValue,
                    via: found.step.via.map { symbols[$0].display },
                    symbol: found.step.neighbour.map(summary),
                    candidates: found.step.neighbour == nil ? edge.candidates.map { symbols[$0].display } : [],
                    site: edge.site,
                    basis: found.step.via != nil ? "dispatch via \(symbols[found.step.via!].display)" : edge.basis.description,
                    basisKind: kind.rawValue,
                    pathBasis: found.path.rawValue
                )
            )
        }

        let deepest = order.filter { $0.depth == depthLimit }.compactMap(\.step.neighbour)
        let pageNodes = Set(slice.compactMap(\.step.neighbour)).intersection(deepest)
        var frontier: [Int: Int] = [:]
        var further = 0
        for id in pageNodes {
            for step in steps(from: id, request: request) {
                further += 1
                if let neighbour = step.neighbour, !seen.contains(neighbour) {
                    frontier[neighbour, default: 0] += 1
                }
            }
        }

        return Blueprint.Page(
            focus: summary(request.symbol),
            direction: request.direction,
            depth: depthLimit,
            page: page,
            pages: pages,
            total: order.count,
            rows: rows,
            frontier: frontier
                .sorted { ($1.value, symbols[$0.key].key) < ($0.value, symbols[$1.key].key) }
                .map { Blueprint.FrontierNode(symbol: summary($0.key), edges: $0.value) },
            furtherEdges: further,
            counts: counts
        )
    }

    internal func steps(
        from id: Int,
        request: Blueprint.ExpandRequest
    ) -> [Step] {
        var result: [Step] = []
        func allowed(_ edge: Blueprint.Edge) -> Bool {
            request.uncertain || edge.basis.kind.isCertainSite
        }
        switch request.direction {
        case .incoming:
            for edge in incomingEdges(of: id) where allowed(edge) {
                if edge.target == nil, edge.candidates.count > 1, !request.uncertain {
                    continue
                }
                result.append(Step(edge: edge, neighbour: edge.source, via: nil))
            }
            if request.dispatch {
                for requirement in requirements(implementedBy: id) {
                    for edge in incomingEdges(of: requirement)
                    where edge.relation == .calls && allowed(edge) && edge.source != id {
                        result.append(Step(edge: edge, neighbour: edge.source, via: requirement))
                    }
                }
            }
        case .outgoing:
            for edge in outgoingEdges(of: id) where allowed(edge) {
                let neighbour = edge.target ?? (edge.candidates.count == 1 ? edge.candidates[0] : nil)
                result.append(Step(edge: edge, neighbour: neighbour, via: nil))
            }
        }
        return result.sorted { $0.edge.site < $1.edge.site }
    }
}
