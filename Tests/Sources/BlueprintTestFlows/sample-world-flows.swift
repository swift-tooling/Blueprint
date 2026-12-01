import Blueprint
import BlueprintText
import TestFlows

/// The sample world from the proposal and the walkthrough page: two packages,
/// a protocol with one conformer, overloads, an extension, dispatch through
/// `some`/`any`, a `$0` call and a literal fact.
enum SampleWorldFlows {
    static let shelf = """
    import Primitives

    public protocol Shelving {
        func place(_ item: Item, at slot: Int) throws
    }

    public struct Shelf: Shelving {
        var items: [Item] = []

        public func place(_ item: Item, at slot: Int) throws { }

        public func place(_ batch: [Item]) throws {
            for (index, item) in batch.enumerated() {
                try place(item, at: index)
            }
        }
    }

    extension Shelf {
        mutating func clear() {
            items.removeAll()
        }
    }

    public struct Ledger {
        public func record(_ item: Item) { }
    }
    """

    static let stock = """
    import Shelf

    public func restock(_ target: some Shelving, from crate: Crate) throws {
        try target.place(crate.top, at: 0)
    }

    struct Sweep {
        func run(_ shelves: [any Shelving], items: [Item]) throws {
            try shelves.forEach {
                try $0.place(items[0], at: 0)
            }
        }
    }

    @Registered("stock_audit")
    struct Audit {
        let shelf: any Shelving
        let ledger: Ledger

        func verify(_ crate: Crate) throws {
            try shelf.place(crate.top, at: 1)
            ledger.record(crate.top)
        }
    }
    """

    static let crate = """
    import Shelf

    public struct Crate {
        public var top: Item
    }
    """

    static let placeFlow = """
    @_spi(Testing) import Shelf

    struct PlaceFlow {
        func test_place() throws {
            try Shelf().place(Item(), at: 0)
        }
    }
    """

    static var world: Blueprint.Index {
        FixtureWorld.index([
            .init(path: "Shelf/shelf.swift", module: "Shelf", source: shelf),
            .init(path: "Shelf/item.swift", module: "Shelf", source: "public struct Item {}"),
            .init(path: "Storeroom/stock.swift", module: "Storeroom", source: stock),
            .init(path: "Storeroom/crate.swift", module: "Storeroom", source: crate),
            .init(path: "ShelfTests/place-flow.swift", module: "ShelfTests", source: placeFlow),
        ])
    }

    static let flows: [TestFlow] = [
        TestFlow("sample-keys", tags: ["sample", "keys"]) {
            let index = world
            let keys = Set(index.symbols.map(\.key))
            try Expect.true(keys.contains("swift:Shelf/Shelving.place(_:Item,at:Int)"), "requirement key")
            try Expect.true(keys.contains("swift:Shelf/Shelf.place(_:Item,at:Int)"), "implementation key")
            try Expect.true(keys.contains("swift:Shelf/Shelf.place(_:[Item])"), "overload key")
            try Expect.true(keys.contains("swift:Shelf/Shelf.clear()"), "extension member joins Shelf")
            try Expect.true(keys.contains("swift:Storeroom/restock(_:some Shelving,from:Crate)"), "free function key")
            return [.field("symbols", "\(index.symbols.count)")]
        },

        TestFlow("sample-bases", tags: ["sample", "resolution"]) {
            let index = world
            let s = "Shelf/shelf.swift"
            let t = "Storeroom/stock.swift"
            try Expect.equal(FixtureWorld.site(index, s, 4, "Item"), "references Item lexical", "type in requirement")
            try Expect.equal(FixtureWorld.site(index, s, 7, "Shelving"), "conforms Shelving lexical", "conformance")
            try Expect.equal(FixtureWorld.site(index, s, 14, "place"), "calls Shelf.place(_:at:) labels", "overload by labels")
            try Expect.equal(FixtureWorld.site(index, s, 19, "Shelf"), "extends Shelf lexical", "extension")
            try Expect.equal(FixtureWorld.site(index, s, 21, "items"), "references Shelf.items lexical", "extension joins type scope")
            try Expect.equal(FixtureWorld.site(index, s, 13, "enumerated"), "none", "external member leaves no edge")
            try Expect.equal(FixtureWorld.site(index, t, 3, "Shelving"), "references Shelving lexical", "through import")
            try Expect.equal(FixtureWorld.site(index, t, 4, "place"), "calls Shelving.place(_:at:) dispatch", "some Shelving")
            try Expect.equal(FixtureWorld.site(index, t, 4, "top"), "references Crate.top qualified", "spelled receiver type")
            try Expect.equal(
                FixtureWorld.site(index, t, 10, "place"),
                "calls Shelving.place(_:at:) dispatch",
                "$0 of forEach over [any Shelving] dispatches through the requirement"
            )
            try Expect.equal(FixtureWorld.site(index, t, 21, "place"), "calls Shelving.place(_:at:) dispatch", "any Shelving property")
            try Expect.equal(FixtureWorld.site(index, t, 22, "record"), "calls Ledger.record(_:) qualified", "property receiver")
            try Expect.equal(
                FixtureWorld.site(index, "ShelfTests/place-flow.swift", 5, "place"),
                "calls Shelf.place(_:at:) labels",
                "constructed receiver; two overloads, the labels pick one"
            )
            return []
        },

        TestFlow("sample-implements", tags: ["sample", "relations"]) {
            let index = world
            let requirement = try FixtureWorld.symbol(index, "Shelving.place(_:at:)")
            let implementations = index.implementations(of: requirement).map { index.symbols[$0].display }
            try Expect.equal(implementations, ["Shelf.place(_:at:)"], "one implementation, not the overload")
            return []
        },

        TestFlow("sample-expand-dispatch", tags: ["sample", "expand"]) {
            let index = world
            let implementation = try FixtureWorld.symbol(index, "Shelf.place(_:at:)")
            let page = index.expand(.init(symbol: implementation, direction: .incoming, depth: 1))
            let callers = page.rows.compactMap { $0.symbol?.display }.sorted()
            try Expect.equal(
                callers,
                ["Audit.verify(_:)", "PlaceFlow.test_place()", "Shelf.place(_:)", "Sweep.run(_:items:)", "restock(_:from:)"],
                "callers including through the protocol"
            )
            let via = page.rows.filter { $0.via != nil }.compactMap { $0.symbol?.display }.sorted()
            try Expect.equal(via, ["Audit.verify(_:)", "Sweep.run(_:items:)", "restock(_:from:)"], "dispatch callers come via the requirement")

            let strict = index.expand(.init(symbol: implementation, depth: 1, dispatch: false, uncertain: false))
            try Expect.equal(
                strict.rows.compactMap { $0.symbol?.display }.sorted(),
                ["PlaceFlow.test_place()", "Shelf.place(_:)"],
                "without dispatch and unresolved"
            )
            return [.field("page", BlueprintText.page(page))]
        },

        TestFlow("sample-literal", tags: ["sample", "find"]) {
            let result = world.find("\"stock_audit\"")
            try Expect.equal(result.symbols.map(\.display), ["Audit"], "literal fact leads to its declaration")
            return []
        },
    ]
}
