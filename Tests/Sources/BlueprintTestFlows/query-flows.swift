import Blueprint
import BlueprintText
import TestFlows

enum QueryFlows {
    static let flows: [TestFlow] = [
        TestFlow("find-forms", tags: ["query", "find"]) {
            let index = SampleWorldFlows.world
            try Expect.equal(index.find("Shelving.place").symbols.map(\.display), ["Shelving.place(_:at:)"], "qualified")
            try Expect.equal(index.find("place(_:)").symbols.map(\.display), ["Shelf.place(_:)"], "labels")
            try Expect.equal(index.find("Storeroom.restock").symbols.map(\.display), ["restock(_:from:)"], "module-qualified")
            try Expect.equal(index.find("place").total, 3, "plain name")
            try Expect.equal(
                index.find("swift:Shelf/Shelf.place(_:[Item])").symbols.map(\.display),
                ["Shelf.place(_:)"],
                "key"
            )
            let similar = index.find("Shelvng")
            try Expect.equal(similar.match, "similar", "a typo falls back to ranked search")
            try Expect.true(similar.symbols.map(\.display).contains("Shelving"), "and still finds it")
            return []
        },

        TestFlow("expand-weakest-hop", tags: ["query", "expand"]) {
            let source = """
            struct T { func a() {} }
            func makeT() -> T { T() }
            func b() {
                let t = makeT()
                t.a()
            }
            func c() { b() }
            """
            let index = FixtureWorld.single(source)
            let a = try FixtureWorld.symbol(index, "T.a()")
            let page = index.expand(.init(symbol: a, depth: 2))
            let b = page.rows.first { $0.symbol?.display == "b()" }
            let c = page.rows.first { $0.symbol?.display == "c()" }
            try Expect.equal(b?.basisKind, "inferred", "b reaches a through an inferred receiver")
            try Expect.equal(c?.basisKind, "lexical", "c calls b lexically")
            try Expect.equal(c?.pathBasis, "inferred", "but c's path to a is only as certain as its weakest hop")

            var exploration = Blueprint.Exploration(root: a)
            exploration.move(1, in: index)
            exploration.expand(in: index)
            let row = exploration.rows(in: index).first { $0.symbol.display == "c()" }
            try Expect.equal(row?.pathBasis, .inferred, "the explorer carries the same path basis")

            let hood = index.neighbourhood(.init(symbol: a, depth: 2))
            try Expect.equal(hood.certainty[index.symbols[try FixtureWorld.symbol(index, "c()")].key], .inferred, "and the neighbourhood graph")
            return []
        },

        TestFlow("report-sections", tags: ["query", "report"]) {
            let source = """
            struct Hub { func use() {} }
            func a(h: Hub) { h.use() }
            func b(h: Hub) { h.use() }
            private func forgotten() {}
            public func exported() {}
            protocol P { func p() }
            struct Conformer: P { func p() {} }
            class Base { func f() {} }
            class Sub: Base { override func f() {} }
            """
            let index = FixtureWorld.single(source)
            let report = index.report()
            try Expect.equal(report.hubs.first?.symbol.display, "Hub", "the most-used symbol leads")
            try Expect.equal(report.hubs.first { $0.symbol.display == "Hub.use()" }?.users, 2, "users are distinct symbols")
            let unreferenced = report.unreferenced.map(\.display)
            try Expect.true(unreferenced.contains("forgotten()"), "a private function nothing calls")
            try Expect.false(unreferenced.contains("exported()"), "public API is not reported")
            try Expect.false(unreferenced.contains("Conformer.p()"), "nor a requirement's implementation")
            try Expect.false(unreferenced.contains("Sub.f()"), "nor an override")
            return []
        },

        TestFlow("contains-maps-contents", tags: ["query", "contains"]) {
            let source = """
            struct Card {
                // uses --wc-gap from the theme
                func stylesheet() -> String {
                    let gap = "--wc-gap: 4px"
                    return gap + "var(--wc-gap)"
                }
                static let css = \"\"\"
                    .card { --wc-pad: 2px; }
                    \"\"\"
            }
            func wcHelper() {}
            """
            let index = FixtureWorld.single(source)
            let read: (String) -> [UInt8]? = { _ in Array(source.utf8) }

            let all = index.contains(.init(text: "--wc"), read: read)
            try Expect.equal(all.total, 4, "every occurrence")
            try Expect.equal(all.materials, ["literal": 3, "comment": 1], "by material")
            try Expect.equal(all.hits.first?.symbol?.display, "Card.stylesheet()", "grouped by the innermost symbol, most first")
            try Expect.equal(all.hits.first?.count, 2, "with its count")
            try Expect.true(all.hits.contains { $0.symbol?.display == "Card.css" }, "a multi-line literal belongs to its declaration")
            try Expect.true(all.hits.contains { $0.symbol?.display == "Card" && $0.matches.first?.material == .comment }, "a comment in the type's body belongs to the type")

            let literals = index.contains(.init(text: "--wc", materials: [.literal], excluding: ["var("]), read: read)
            try Expect.equal(literals.total, 2, "literals only, lines with var( left out")

            let capped = index.contains(.init(text: "--wc", limit: 1), read: read)
            try Expect.equal(capped.hits.reduce(0) { $0 + $1.count }, 4, "a limit caps lines, never the count")
            try Expect.true(capped.truncated, "and says so")

            try Expect.equal(index.find("--wc").match, "none", "find matches names; text is not a name")
            return []
        },

        TestFlow("lookup-ambiguity", tags: ["query", "find"]) {
            let index = SampleWorldFlows.world
            guard case let .ambiguous(ids) = index.lookup("place") else {
                throw TestFlowAssertionFailure(label: "place", message: "expected an ambiguous lookup")
            }
            try Expect.equal(ids.count, 3, "three declarations named place")
            guard case .similar = index.lookup("Shelvng") else {
                throw TestFlowAssertionFailure(label: "Shelvng", message: "a typo is close, not ambiguous")
            }
            guard case .found = index.lookup("Shelf.place(_:at:)") else {
                throw TestFlowAssertionFailure(label: "Shelf.place(_:at:)", message: "expected one symbol")
            }
            return []
        },

        TestFlow("expand-paging", tags: ["query", "expand"]) {
            let index = SampleWorldFlows.world
            let requirement = try FixtureWorld.symbol(index, "Shelving.place(_:at:)")
            // implementation, two dispatch callers, one $0 call; the test calls Shelf.place directly
            let first = index.expand(.init(symbol: requirement, depth: 1, page: 1, pageSize: 3))
            try Expect.equal(first.total, 4, "four incoming at depth 1")
            try Expect.equal(first.pages, 2, "pages of three")
            try Expect.equal(first.rows.count, 3, "first page")
            let last = index.expand(.init(symbol: requirement, depth: 1, page: 2, pageSize: 3))
            try Expect.equal(last.rows.count, 1, "last page")
            let deep = index.expand(.init(symbol: requirement, depth: 2))
            try Expect.true(
                deep.rows.contains { $0.depth == 2 && $0.symbol?.display == "Shelf.place(_:)" },
                "the overload calls the implementation at depth 2"
            )
            return []
        },

        TestFlow("outline-sample", tags: ["query", "outline"]) {
            let index = SampleWorldFlows.world
            guard let outline = index.outline(path: "Shelf/shelf.swift") else {
                throw TestFlowAssertionFailure(label: "outline", message: "no outline")
            }
            let kinds = outline.entries.map { "\($0.depth) \($0.kind) \($0.name)" }
            try Expect.equal(
                kinds,
                [
                    "0 protocol Shelving",
                    "1 func Shelving.place(_:at:)",
                    "0 struct Shelf",
                    "1 var Shelf.items",
                    "1 func Shelf.place(_:at:)",
                    "1 func Shelf.place(_:)",
                    "0 extension Shelf",
                    "1 func Shelf.clear()",
                    "0 struct Ledger",
                    "1 func Ledger.record(_:)",
                ],
                "declarations with nesting"
            )
            let text = BlueprintText.outline(outline)
            try Expect.contains(text, "→ Shelf.place(_:at:)", "rendered target")
            return [.field("outline", text)]
        },
    ]
}
