import ANSI
import Blueprint
import BlueprintTerminal
import TestFlows

/// The explorer's state machine: grow in place, refocus with a trail, back exactly.
enum ExplorationFlows {
    static let flows: [TestFlow] = [
        TestFlow("exploration-grows-in-place", tags: ["exploration"]) {
            let index = SampleWorldFlows.world
            let requirement = try FixtureWorld.symbol(index, "Shelving.place(_:at:)")
            var exploration = Blueprint.Exploration(root: requirement)
            let first = exploration.rows(in: index)
            try Expect.equal(first[0].depth, 0, "the root comes first")
            try Expect.true(first.count > 1, "the root starts open")
            try Expect.true(first.dropFirst().allSatisfy { $0.depth == 1 }, "children one level down")

            exploration.move(1, in: index)
            let selected = exploration.selected
            let child = exploration.rows(in: index).first { $0.path == selected }!
            if child.hasChildren {
                exploration.expand(in: index)
                let grown = exploration.rows(in: index)
                try Expect.true(grown.contains { $0.depth == 2 && $0.path.starts(with: selected) }, "expanding shows grandchildren beneath")
                try Expect.equal(grown.first { $0.path == selected }?.isExpanded, true, "the row stays where it was, now open")
            }
            exploration.collapse()
            try Expect.false(exploration.rows(in: index).contains { $0.depth == 2 }, "collapse closes it again")
            return []
        },

        TestFlow("exploration-refocus-and-back", tags: ["exploration"]) {
            let index = SampleWorldFlows.world
            let requirement = try FixtureWorld.symbol(index, "Shelving.place(_:at:)")
            var exploration = Blueprint.Exploration(root: requirement)
            exploration.move(1, in: index)
            let before = (exploration.root, exploration.selected, exploration.expanded)
            exploration.refocus()
            try Expect.equal(exploration.trail.count, 1, "the old root joins the trail")
            try Expect.equal(exploration.root, before.1.last!, "the selection became the root")
            exploration.back()
            try Expect.equal(exploration.root, before.0, "back restores the root")
            try Expect.equal(exploration.selected, before.1, "and the selected row")
            try Expect.equal(exploration.expanded, before.2, "and what was open")
            return []
        },

        TestFlow("explore-session", tags: ["exploration", "terminal"]) {
            let index = SampleWorldFlows.world
            let requirement = try FixtureWorld.symbol(index, "Shelving.place(_:at:)")
            var session = ExploreSession(index: index, root: requirement)
            let first = session.lines(rows: 24, columns: 100).map(stripANSI)
            try Expect.equal(first.count, 24, "fills the rows it is given")
            try Expect.true(first[0].hasPrefix("Shelving.place(_:at:)"), "the trail starts with the root")
            try Expect.true(first.contains { $0.contains("├─") || $0.contains("└─") }, "children hang on rails")
            try Expect.equal(session.handle(.down), .handled, "arrows are the explorer's")
            try Expect.equal(session.handle(.char("x")), .ignored, "other keys go back to the host")
            try Expect.equal(session.handle(.escape), .close, "escape closes")
            return []
        },

        TestFlow("exploration-cycles", tags: ["exploration"]) {
            let source = """
            func a() { b() }
            func b() { a() }
            """
            let index = FixtureWorld.single(source)
            let a = try FixtureWorld.symbol(index, "a()")
            var exploration = Blueprint.Exploration(root: a)
            exploration.move(1, in: index)
            exploration.expand(in: index)
            let rows = exploration.rows(in: index)
            try Expect.equal(rows.map(\.symbol.display), ["a()", "b()", "a()"], "a ← b ← a")
            try Expect.true(rows[2].isCycle, "the repeat is marked a cycle")
            try Expect.false(rows[2].hasChildren, "and does not open")
            return []
        },
    ]
}
