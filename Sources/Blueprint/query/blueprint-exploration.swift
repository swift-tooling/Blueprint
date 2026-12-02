/// An exploration of the index that never teleports: the focus symbol is a
/// root, its neighbours grow in place beneath it as a tree, and refocusing
/// keeps a trail that `back` restores exactly (rows open, row selected).
/// Pure state; a terminal, the Conversation UI or a test drives it.
public extension Blueprint {
    struct Exploration: Sendable {
        /// One visible line of the tree.
        public struct Row: Sendable, Hashable {
            /// Symbol ids from the root down to this row.
            public let path: [Int]
            public let symbol: SymbolSummary
            /// Relation to the parent row (`calls`, `references`, …); nil for the root.
            public let relation: String?
            /// Best basis among the sites joining it to its parent.
            public let basis: String?
            /// Sites joining it to its parent, first in source order.
            public let sites: [Site]
            /// A requirement the call goes through (dispatch).
            public let via: String?
            /// The weakest basis on the path from the root to this row; nil for the root.
            public let pathBasis: BasisKind?
            /// The symbol is already an ancestor on this path.
            public let isCycle: Bool
            public let isExpanded: Bool
            /// Whether expanding it would show anything.
            public let hasChildren: Bool
            /// For rails: for each ancestor level, whether that ancestor was
            /// the last of its siblings; the final element is this row's own.
            public let lastFlags: [Bool]

            public var depth: Int { path.count - 1 }
        }

        public struct Frame: Sendable {
            public let root: Int
            public let direction: Direction
            public let expanded: Set<[Int]>
            public let selected: [Int]
        }

        public private(set) var root: Int
        public private(set) var direction: Direction
        /// Paths whose children are shown.
        public private(set) var expanded: Set<[Int]>
        /// The selected row's path.
        public private(set) var selected: [Int]
        /// Earlier roots, oldest first; `back` returns to the last one.
        public private(set) var trail: [Frame] = []
        /// Show calls through a requirement as callers of its implementations.
        public var dispatch: Bool = true

        public init(root: Int, direction: Direction = .incoming) {
            self.root = root
            self.direction = direction
            self.expanded = [[root]]
            self.selected = [root]
        }

        // MARK: actions

        public mutating func move(_ offset: Int, in index: Index) {
            let rows = rows(in: index)
            guard let current = rows.firstIndex(where: { $0.path == selected }) else {
                selected = [root]
                return
            }
            let target = min(max(current + offset, 0), rows.count - 1)
            selected = rows[target].path
        }

        /// Open the selected row in place; on an open row, step to its first child.
        public mutating func expand(in index: Index) {
            let rows = rows(in: index)
            guard let row = rows.first(where: { $0.path == selected }), row.hasChildren, !row.isCycle else { return }
            if expanded.contains(selected) {
                move(1, in: index)
            } else {
                expanded.insert(selected)
            }
        }

        /// Close the selected row; on a closed one, step to its parent.
        public mutating func collapse() {
            if expanded.contains(selected) {
                // Close it and everything opened beneath it.
                expanded = expanded.filter { !$0.starts(with: selected) }
            } else if selected.count > 1 {
                selected.removeLast()
            }
        }

        /// Make the selected symbol the root; the current view joins the trail.
        public mutating func refocus() {
            guard let symbol = selected.last, symbol != root else { return }
            trail.append(Frame(root: root, direction: direction, expanded: expanded, selected: selected))
            root = symbol
            expanded = [[symbol]]
            selected = [symbol]
        }

        /// Return to the previous root exactly as it was left.
        public mutating func back() {
            guard let frame = trail.popLast() else { return }
            root = frame.root
            direction = frame.direction
            expanded = frame.expanded
            selected = frame.selected
        }

        /// Callers ⇄ what it uses, around the same root.
        public mutating func flip() {
            direction = direction == .incoming ? .outgoing : .incoming
            expanded = [[root]]
            selected = [root]
        }

        // MARK: rows

        /// The visible tree, depth first, as the rows a surface draws.
        public func rows(in index: Index) -> [Row] {
            var rows: [Row] = []
            func visit(_ path: [Int], link: Link?, lastFlags: [Bool], certainty: BasisKind?) {
                let symbol = path[path.count - 1]
                let cycle = path.dropLast().contains(symbol)
                let children = cycle ? [] : self.children(of: symbol, in: index)
                let open = !cycle && expanded.contains(path)
                rows.append(
                    Row(
                        path: path,
                        symbol: index.summary(symbol),
                        relation: link?.relation,
                        basis: link?.basis,
                        sites: link?.sites ?? [],
                        via: link?.via.map { index.symbols[$0].display },
                        pathBasis: certainty,
                        isCycle: cycle,
                        isExpanded: open,
                        hasChildren: !children.isEmpty,
                        lastFlags: lastFlags
                    )
                )
                guard open else { return }
                for (offset, child) in children.enumerated() {
                    let hop = BasisKind(rawValue: child.basis) ?? .unresolved
                    visit(path + [child.symbol], link: child, lastFlags: lastFlags + [offset == children.count - 1],
                          certainty: certainty.map { BasisKind.weakest($0, hop) } ?? hop)
                }
            }
            visit([root], link: nil, lastFlags: [], certainty: nil)
            return rows
        }

        /// One neighbour, all the sites joining it to the parent.
        struct Link {
            var symbol: Int
            var relation: String
            var basis: String
            var sites: [Site]
            var via: Int?
        }

        /// Certain neighbours in the current direction, one per symbol, in
        /// order of their first site.
        func children(of symbol: Int, in index: Index) -> [Link] {
            let request = ExpandRequest(symbol: symbol, direction: direction, dispatch: dispatch, uncertain: false)
            var links: [Link] = []
            var position: [Int: Int] = [:]
            for step in index.steps(from: symbol, request: request) {
                guard let neighbour = step.neighbour, neighbour != symbol else { continue }
                let basis = step.via != nil ? "dispatch" : step.edge.basis.kind.rawValue
                if let at = position[neighbour] {
                    links[at].sites.append(step.edge.site)
                } else {
                    position[neighbour] = links.count
                    links.append(Link(symbol: neighbour, relation: step.edge.relation.rawValue, basis: basis,
                                      sites: [step.edge.site], via: step.via))
                }
            }
            return links
        }
    }
}
