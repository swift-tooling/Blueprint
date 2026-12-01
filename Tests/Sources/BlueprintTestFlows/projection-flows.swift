import Blueprint
import BlueprintViews
import Primitives
import Reporting
import TestFlows

/// The index through Primitives' shapes: neighbourhood graphs and outline trees.
enum ProjectionFlows {
    static let flows: [TestFlow] = [
        TestFlow("projection-neighbourhood", tags: ["projection", "graph"]) {
            let index = SampleWorldFlows.world
            let implementation = try FixtureWorld.symbol(index, "Shelf.place(_:at:)")
            let hood = index.neighbourhood(.init(symbol: implementation, depth: 1))
            let displays = hood.graph.nodes.map(\.value.display).sorted()
            try Expect.equal(
                displays,
                ["Audit.verify(_:)", "PlaceFlow.test_place()", "Shelf.place(_:)", "Shelf.place(_:at:)", "Sweep.run(_:items:)", "restock(_:from:)"],
                "the focus and its certain callers, dispatch included"
            )
            let focus = index.symbols[implementation].key
            try Expect.true(hood.graph.edges.allSatisfy { $0.destination == focus }, "edges run caller → callee")
            let via = hood.graph.edges.filter { $0.value.via != nil }.map(\.source).compactMap { key in
                hood.graph.nodes.first { $0.id == key }?.value.display
            }.sorted()
            try Expect.equal(via, ["Audit.verify(_:)", "Sweep.run(_:items:)", "restock(_:from:)"], "dispatch callers carry the requirement")
            let reached = try hood.graph.walk(starting_at: focus, direction: .incoming)
            try Expect.equal(reached.count, hood.graph.nodes.count, "Primitives' walk reaches every node from the focus")
            return [.field("uncertain", "\(hood.uncertain)")]
        },

        TestFlow("projection-neighbourhood-limit", tags: ["projection", "graph"]) {
            let index = SampleWorldFlows.world
            let implementation = try FixtureWorld.symbol(index, "Shelf.place(_:at:)")
            let hood = index.neighbourhood(.init(symbol: implementation, depth: 2, limit: 3))
            try Expect.equal(hood.graph.nodes.count, 3, "stops at the limit")
            try Expect.true(hood.truncated, "and says so")
            return []
        },

        TestFlow("views-neighbourhood-document", tags: ["views"]) {
            let index = SampleWorldFlows.world
            let implementation = try FixtureWorld.symbol(index, "Shelf.place(_:at:)")
            let document = try BlueprintViews.neighbourhood(index.neighbourhood(.init(symbol: implementation)))
            try Expect.equal(document.title, "Who uses Shelf.place(_:at:)", "title")
            guard case let .graph(graph) = document.blocks[1], case let .table(table) = document.blocks[2] else {
                throw TestFlowAssertionFailure(label: "blocks", message: "expected facts, graph, table")
            }
            try Expect.equal(graph.nodes.count, 6, "graph block carries the neighbourhood")
            try Expect.equal(document.datasets.first { $0.id == table.dataset }?.rows.count, graph.edges.count, "one table row per drawn edge")
            try Expect.true(BlueprintViews.anchor(of: document) == nil, "no root given: no anchor")
            let anchored = try BlueprintViews.neighbourhood(
                BlueprintViews.NeighbourhoodView(index.neighbourhood(.init(symbol: implementation)), root: "/pkg")
            )
            try Expect.equal(BlueprintViews.anchor(of: anchored)?.focus, index.symbols[implementation].key, "the anchor names the focus")
            try Expect.equal(BlueprintViews.anchor(of: anchored)?.root, "/pkg", "and the package")
            return []
        },

        TestFlow("views-outline-document", tags: ["views"]) {
            let index = SampleWorldFlows.world
            let path = index.files[0].path
            guard let outline = index.outline(path: path) else {
                throw TestFlowAssertionFailure(label: "outline", message: "no outline")
            }
            let document = try BlueprintViews.outline(outline)
            try Expect.equal(document.datasets[0].rows.count, outline.entries.count, "one row per declaration")
            return []
        },

        TestFlow("projection-outline-tree", tags: ["projection", "tree"]) {
            let source = """
            struct Outer {
                struct Inner {
                    func a() {}
                }
                func b() {}
            }
            func c() {}
            """
            let index = FixtureWorld.single(source)
            guard let tree = index.outlineTree(path: "m.swift") else {
                throw TestFlowAssertionFailure(label: "outline", message: "no tree")
            }
            try Expect.equal(tree.roots.map(\.value.name), ["Outer", "c()"], "top level")
            try Expect.equal(tree.roots[0].children.map(\.value.name), ["Outer.Inner", "Outer.b()"], "nested in Outer")
            try Expect.equal(tree.roots[0].children[0].children.map(\.value.name), ["Outer.Inner.a()"], "nested in Inner")
            return []
        },
    ]
}
