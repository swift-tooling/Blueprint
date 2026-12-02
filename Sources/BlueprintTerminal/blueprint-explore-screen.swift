import ANSI
import Blueprint
import BlueprintViews
import Foundation
import Readers
import Surface
import Terminal
import TerminalReporting

/// Lays an exploration out on a screen: trail, tree, preview, keys.
public struct ExploreScreen {
    let index: Blueprint.Index
    /// Rows the tree had on the last frame (for paging).
    public private(set) var treeRows = 10
    /// First tree row shown, kept so the selection moves inside a still view.
    private var offset = 0
    private var sources: [String: [Substring]] = [:]

    public init(index: Blueprint.Index) {
        self.index = index
    }

    /// Rails cycle through these by depth, so depth reads at a glance.
    static let depthColors: [ANSIColor] = [.cyan, .magenta, .yellow, .green, .blue]

    /// The screen as lines (styled), `rows` × `columns`.
    public mutating func lines(_ exploration: Blueprint.Exploration, rows: Int, columns: Int) -> [String] {
        let columns = max(40, columns)
        let rows = max(12, rows)
        let preview = 7
        treeRows = max(3, rows - 3 - preview) // trail, path, rule; preview below

        var lines: [String] = []
        let tree = exploration.rows(in: index)
        let selectedIndex = tree.firstIndex { $0.path == exploration.selected } ?? 0

        // Trail: where this view came from, oldest first.
        let rootSummary = index.summary(exploration.root)
        let trail = exploration.trail.map { index.symbols[$0.root].display }
        let direction = exploration.direction == .incoming ? "who uses it" : "what it uses"
        let crumbs = (trail + [rootSummary.display]).joined(separator: " › ")
        lines.append(Self.fit(crumbs, columns - direction.count - 2).ansi(.bold) + "  " + direction.ansi(.dim))
        lines.append(Self.fit("\(rootSummary.path):\(rootSummary.line)", columns).ansi(.dim))

        // Tree, scrolled only as far as needed to keep the selection in view.
        if selectedIndex < offset {
            offset = selectedIndex
        } else if selectedIndex >= offset + treeRows {
            offset = selectedIndex - treeRows + 1
        }
        offset = min(offset, max(0, tree.count - treeRows))
        // Wide screens: a map of the selected symbol's neighbours beside the tree.
        let mapColumns = columns >= 120 ? min(64, columns * 2 / 5) : 0
        // The map sits right beside the tree, not at the far edge of a wide screen.
        let treeColumns = mapColumns > 0 ? min(columns - mapColumns - 3, 110) : columns
        var treeLines: [String] = []
        for position in offset..<min(tree.count, offset + treeRows) {
            treeLines.append(line(tree[position], selected: position == selectedIndex, direction: exploration.direction, columns: treeColumns))
        }
        while treeLines.count < treeRows {
            treeLines.append("")
        }
        if mapColumns > 0, tree.indices.contains(selectedIndex) {
            let map = self.map(of: tree[selectedIndex].path.last!, direction: exploration.direction, columns: mapColumns, rows: treeRows)
            treeLines = zip(treeLines, map).map { left, right in
                Self.padVisible(left, treeColumns) + " │ ".ansi(.dim) + right
            }
        }
        lines += treeLines

        // Preview: the source where the selected row meets its parent.
        let row = tree.indices.contains(selectedIndex) ? tree[selectedIndex] : nil
        let site = row?.sites.first ?? Blueprint.Site(path: rootSummary.path, line: rootSummary.line, column: 1)
        let more = (row?.sites.count ?? 0) > 1 ? "  +\((row?.sites.count ?? 1) - 1) more" : ""
        lines.append(Self.fit("── \(site.path):\(site.line)\(more) ", columns, pad: "─").ansi(.dim))
        lines += self.preview(site, height: preview - 1, columns: columns)

        lines.append(Self.fit("↑↓ move  → open  ← close  ⏎ focus  ⌫ back  ⇥ uses/used by  q quit", columns).ansi(.dim))

        return lines
    }

    /// A full-screen frame: home, each line cleared to its end, then clear below.
    public mutating func frame(_ exploration: Blueprint.Exploration, rows: Int, columns: Int) -> String {
        "\u{1B}[H" + lines(exploration, rows: rows, columns: columns).map { $0 + "\u{1B}[K" }.joined(separator: "\r\n") + "\u{1B}[J"
    }

    private func line(_ row: Blueprint.Exploration.Row, selected: Bool, direction: Blueprint.Direction, columns: Int) -> String {
        // Rails: one column per ancestor level, coloured by its depth.
        var rails = ""
        var plainWidth = 0
        if row.depth > 0 {
            for level in 1..<row.depth {
                let open = !row.lastFlags[level - 1]
                rails += (open ? "│  " : "   ").ansi(Self.depthColors[(level - 1) % Self.depthColors.count])
                plainWidth += 3
            }
            rails += (row.lastFlags.last == true ? "└─ " : "├─ ").ansi(Self.depthColors[(row.depth - 1) % Self.depthColors.count])
            plainWidth += 3
        }
        let glyph: String
        if row.isCycle {
            glyph = "↺"
        } else if row.isExpanded {
            glyph = "▾"
        } else if row.hasChildren {
            glyph = "▸"
        } else {
            glyph = "·"
        }
        let name = row.symbol.requirement ? "\(row.symbol.display) (requirement)" : row.symbol.display
        var detail = ""
        if let relation = row.relation {
            let arrow = direction == .incoming ? "→" : "←"
            let site = row.sites.first.map { "\($0.path.split(separator: "/").last ?? ""):\($0.line)" } ?? ""
            let count = row.sites.count > 1 ? " ×\(row.sites.count)" : ""
            let via = row.via.map { " via \($0)" } ?? ""
            detail = "  \(arrow) \(relation)\(count) · \(row.basis ?? "")\(via) · \(site)"
        }
        // Deeper rows say when their path is weaker than their own hop.
        if row.depth > 1, let path = row.pathBasis, path.rawValue != row.basis {
            detail += " · path \(path.rawValue)"
        }
        if row.isCycle {
            detail += "  (already above)"
        }
        let room = max(8, columns - plainWidth - 2)
        let text = Self.fit(name, room)
        let rest = Self.fit(detail, max(0, room - text.count))
        var body = "\(glyph) " + (row.depth == 0 ? text.ansi(.bold) : text) + rest.ansi(.dim)
        if selected {
            body = "\(glyph) \(text)\(rest)".ansi(.inverse)
        }
        return rails + body
    }

    /// The selected symbol and its direct neighbours, drawn as a graph.
    private mutating func map(of symbol: Int, direction: Blueprint.Direction, columns: Int, rows: Int) -> [String] {
        let hood = index.neighbourhood(.init(symbol: symbol, direction: direction, depth: 1, limit: 9))
        var lines = ["map: \(index.symbols[symbol].name) and its direct \(direction == .incoming ? "users" : "uses")".ansi(.dim)]
        // Short labels: the tree beside the map carries the full path.
        let full = BlueprintViews.NeighbourhoodView(hood)
        let short = BlueprintViews.NeighbourhoodView(
            focus: full.focus,
            incoming: full.incoming,
            nodes: full.nodes.map {
                .init(key: $0.key, display: Self.shortName($0.display), kind: $0.kind, path: $0.path, line: $0.line)
            },
            edges: full.edges,
            uncertain: full.uncertain,
            truncated: full.truncated
        )
        if let document = try? BlueprintViews.map(short) {
            lines += TerminalReporting.Renderer().rows(document, columns: columns, includeTitle: false)
                .filter { !stripANSI($0).contains(" → ") } // the diagram, not the edge list under it
        }
        if hood.truncated {
            lines.append("… more beyond the first 8".ansi(.dim))
        }
        let fitted = lines.prefix(rows).map { Self.cutVisible($0, columns) }
        return fitted + Array(repeating: "", count: max(0, rows - fitted.count))
    }

    /// `Outer.Inner.method(_:)` → `Inner.method(_:)`: the owner and the name.
    static func shortName(_ display: String) -> String {
        let head = display.prefix { $0 != "(" }
        let tail = display.dropFirst(head.count)
        let parts = head.split(separator: ".")
        return parts.suffix(2).joined(separator: ".") + tail
    }

    /// Pad a styled string to `width` visible columns.
    static func padVisible(_ text: String, _ width: Int) -> String {
        let visible = stripANSI(text).count
        return visible >= width ? text : text + String(repeating: " ", count: width - visible)
    }

    /// Cut a styled string to `width` visible columns (styles reset after).
    static func cutVisible(_ text: String, _ width: Int) -> String {
        let plain = stripANSI(text)
        guard plain.count > width else { return text }
        return fit(plain, width)
    }

    private mutating func preview(_ site: Blueprint.Site, height: Int, columns: Int) -> [String] {
        let lines = sourceLines(site.path)
        let first = max(0, site.line - 1 - height / 2)
        var result: [String] = []
        for number in first..<min(lines.count, first + height) {
            let gutter = String(number + 1).leftPadded(to: 5) + "  "
            let code = Self.fit(String(lines[number]).replacingOccurrences(of: "\t", with: "    "), columns - gutter.count)
            result.append(number + 1 == site.line ? (gutter + code).ansi(.bold) : gutter.ansi(.dim) + code)
        }
        while result.count < height {
            result.append("")
        }
        return result
    }

    private mutating func sourceLines(_ path: String) -> [Substring] {
        if let cached = sources[path] {
            return cached
        }
        let url = URL(fileURLWithPath: index.root).appendingPathComponent(path)
        let text = (try? DataFileReader(url).read().data).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        sources[path] = lines
        return lines
    }

    /// Cut to `width` characters (ellipsis when cut), or pad with `pad`.
    static func fit(_ text: String, _ width: Int, pad: Character? = nil) -> String {
        guard width > 0 else { return "" }
        if text.count > width {
            return String(text.prefix(max(0, width - 1))) + "…"
        }
        if let pad {
            return text + String(repeating: pad, count: width - text.count)
        }
        return text
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}

/// An exploration with its screen and keys: what any host embeds (the CLI's
/// full screen, an attachment in a conversation). Give it a size, draw the
/// lines; give it keys, it says whether it stays open.
public struct ExploreSession {
    public private(set) var exploration: Blueprint.Exploration
    public let index: Blueprint.Index
    private var screen: ExploreScreen

    public init(index: Blueprint.Index, root: Int, direction: Blueprint.Direction = .incoming) {
        self.index = index
        self.exploration = Blueprint.Exploration(root: root, direction: direction)
        self.screen = ExploreScreen(index: index)
    }

    public mutating func lines(rows: Int, columns: Int) -> [String] {
        screen.lines(exploration, rows: rows, columns: columns)
    }

    public mutating func frame(rows: Int, columns: Int) -> String {
        screen.frame(exploration, rows: rows, columns: columns)
    }

    public enum Outcome: Sendable {
        case handled
        /// Not an explorer key; the host may use it.
        case ignored
        /// q or Escape: the host closes the view.
        case close
    }

    /// Apply one key.
    public mutating func handle(_ key: SurfaceInput.Key) -> Outcome {
        switch key {
        case .up, .char("k"):
            exploration.move(-1, in: index)
        case .down, .char("j"):
            exploration.move(1, in: index)
        case .pageUp:
            exploration.move(-screen.treeRows, in: index)
        case .pageDown:
            exploration.move(screen.treeRows, in: index)
        case .home:
            exploration.move(-Int.max / 2, in: index)
        case .end:
            exploration.move(Int.max / 2, in: index)
        case .right, .char("l"):
            exploration.expand(in: index)
        case .left, .char("h"):
            exploration.collapse()
        case .enter:
            exploration.refocus()
        case .backspace, .char("b"):
            exploration.back()
        case .tab:
            exploration.flip()
        case .char("q"), .escape:
            return .close
        default:
            return .ignored
        }
        return .handled
    }
}
