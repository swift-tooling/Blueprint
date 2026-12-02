import Arguments
import Blueprint
import BlueprintText
import BlueprintViews
import Foundation
import Reporting
import TerminalReporting

/// Exit codes scripts and agents can branch on without reading the text.
enum CLIExit: Int32 {
    case failure = 1
    case usage = 2
    /// Several symbols match; the candidates are printed.
    case ambiguous = 3
    /// Nothing matches (no symbol, no such file, an empty find).
    case noMatch = 4
}

enum CLIFailure: Error, LocalizedError {
    case noSuchFile(String)
    case noSymbol(String)
    case ambiguous(String)
    /// Exit with a code; the result was already printed.
    case quiet(CLIExit)

    var exit: CLIExit {
        switch self {
        case .noSuchFile, .noSymbol: .noMatch
        case .ambiguous: .ambiguous
        case let .quiet(code): code
        }
    }

    var errorDescription: String? {
        switch self {
        case let .noSuchFile(path):
            return "no source file \(path) in this world"
        case let .noSymbol(query):
            return "no symbol named \(query)"
        case let .ambiguous(text):
            return text
        case .quiet:
            return nil
        }
    }
}

enum CLIOptions {
    static func world() -> [CommandComponentLowerable] {
        [
            opt(
                "root",
                as: String.self,
                help: "A directory to map from: its package, or a monorepo of packages. Default: the current directory's package, or its whole repository when that is a monorepo."
            ),
            flag(
                "json",
                negation: .none,
                help: "Print the result as JSON (the same value the Agentic tool returns)."
            ),
        ]
    }

    static let view = flag(
        "view",
        negation: .none,
        help: "Draw the view the Agentic tool attaches: graph, tables, facts."
    )
}

struct CLIWorld {
    let index: Blueprint.Index
    let json: Bool
    let cwd: URL

    init(_ invocation: ParsedInvocation) throws {
        let directory = URL(fileURLWithPath: FileManagerPath.current)
        cwd = directory
        let rootArgument = try invocation.value("root", as: String.self)
        let start = rootArgument.map { URL(fileURLWithPath: $0, relativeTo: directory).standardizedFileURL } ?? directory
        let root = rootArgument == nil ? Blueprint.Workspace.worldRoot(containing: start) : Blueprint.Workspace.packageRoot(containing: start)
        index = try Blueprint.Workspace.discover(root: root).index()
        json = try invocation.flag("json")
    }

    /// Draw a view document at the terminal's width (`COLUMNS`, else 100).
    func draw(_ document: () throws -> ReportDocument) throws {
        let columns = ProcessInfo.processInfo.environment["COLUMNS"].flatMap(Int.init) ?? 100
        print(TerminalReporting.Renderer().render(try document(), columns: columns))
    }

    func emit<Value: Encodable>(_ value: Value, text: () -> String) throws {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(value), as: UTF8.self))
        } else {
            print(text())
        }
    }

    func symbol(_ query: String) throws -> Int {
        switch index.lookup(query) {
        case let .found(id):
            return id
        case .missing:
            throw CLIFailure.noSymbol(query + "; `blueprint find` searches more loosely")
        case let .ambiguous(ids):
            throw CLIFailure.ambiguous(BlueprintText.ambiguous(query, ids.map(index.summary)))
        case let .similar(ids):
            throw CLIFailure.noSymbol(query + BlueprintText.similar(ids.prefix(5).map(index.summary)))
        }
    }
}

/// The working directory, from the environment the shell gave us.
enum FileManagerPath {
    static var current: String {
        ProcessInfo.processInfo.environment["PWD"] ?? "."
    }
}

enum FindCommand: RunnableArgumentCommand {
    static let name = "find"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Find symbols by name (place), qualified name (Shelving.place), labels (place(_:at:)), key, or a quoted literal (\"stock_audit\")."),
            arg("query", as: String.self, help: "What to look for."),
            opt("limit", as: Int.self, help: "Maximum results (default 20)."),
        ] + CLIOptions.world()
    }

    static func run(_ invocation: ParsedInvocation) async throws {
        let query = try invocation.require("query", as: String.self)
        let limit = try invocation.value("limit", as: Int.self) ?? 20
        let world = try CLIWorld(invocation)
        let result = world.index.find(query, limit: limit)
        try world.emit(result) { BlueprintText.find(result) }
        if result.symbols.isEmpty {
            throw CLIFailure.quiet(.noMatch)
        }
    }
}

enum OutlineCommand: RunnableArgumentCommand {
    static let name = "outline"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Declarations of one file with every reference under them, where it resolved, and the basis."),
            arg("file", as: String.self, help: "A source file, relative to the current directory or the package root."),
            CLIOptions.view,
        ] + CLIOptions.world()
    }

    static func run(_ invocation: ParsedInvocation) async throws {
        let file = try invocation.require("file", as: String.self)
        let world = try CLIWorld(invocation)
        let absolute = URL(fileURLWithPath: file, relativeTo: world.cwd).standardizedFileURL.path
        let root = world.index.root.hasSuffix("/") ? world.index.root : world.index.root + "/"
        let relative = absolute.hasPrefix(root) ? String(absolute.dropFirst(root.count)) : file
        guard let outline = world.index.outline(path: relative) ?? world.index.outline(path: file) else {
            throw CLIFailure.noSuchFile(file)
        }
        if try invocation.flag("view") {
            try world.draw { try BlueprintViews.outline(outline) }
            return
        }
        try world.emit(outline) { BlueprintText.outline(outline) }
    }
}

enum ExpandCommand: RunnableArgumentCommand {
    static let name = "expand"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Walk the edges around a symbol, page by page, with a frontier of what lies beyond."),
            arg("symbol", as: String.self, help: "A name, qualified name or key that names one symbol."),
            flag("out", negation: .none, help: "Follow outgoing edges (default: incoming)."),
            opt("depth", as: Int.self, help: "Rings to walk (default 1)."),
            opt("page", as: Int.self, help: "Page number (default 1)."),
            opt("page-size", as: Int.self, help: "Rows per page (default 20)."),
            flag("no-dispatch", negation: .none, help: "Don't count calls to a requirement as callers of its implementations."),
            flag("no-unresolved", negation: .none, help: "Leave out candidates and unresolved edges."),
            CLIOptions.view,
        ] + CLIOptions.world()
    }

    static func run(_ invocation: ParsedInvocation) async throws {
        let query = try invocation.require("symbol", as: String.self)
        let world = try CLIWorld(invocation)
        let request = Blueprint.ExpandRequest(
            symbol: try world.symbol(query),
            direction: try invocation.flag("out") ? .outgoing : .incoming,
            depth: try invocation.value("depth", as: Int.self) ?? 1,
            page: try invocation.value("page", as: Int.self) ?? 1,
            pageSize: try invocation.value("page-size", as: Int.self) ?? 20,
            dispatch: !(try invocation.flag("no-dispatch")),
            uncertain: !(try invocation.flag("no-unresolved"))
        )
        if try invocation.flag("view") {
            let hood = world.index.neighbourhood(
                Blueprint.NeighbourhoodRequest(
                    symbol: request.symbol,
                    direction: request.direction,
                    depth: request.depth,
                    dispatch: request.dispatch
                )
            )
            try world.draw { try BlueprintViews.neighbourhood(hood) }
            return
        }
        let page = world.index.expand(request)
        try world.emit(page) { BlueprintText.page(page) }
    }
}

enum ReportCommand: RunnableArgumentCommand {
    static let name = "report"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("What matters here: most-used symbols, edges between modules, symbols only uncertain edges reach, and declarations nothing refers to."),
            opt("limit", as: Int.self, help: "Rows per section (default 15)."),
            CLIOptions.view,
        ] + CLIOptions.world()
    }

    static func run(_ invocation: ParsedInvocation) async throws {
        let world = try CLIWorld(invocation)
        let report = world.index.report(limit: try invocation.value("limit", as: Int.self) ?? 15)
        if try invocation.flag("view") {
            try world.draw { try BlueprintViews.report(report) }
            return
        }
        try world.emit(report) { BlueprintText.report(report) }
    }
}

enum StatsCommand: RunnableArgumentCommand {
    static let name = "stats"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Files, symbols and edges by basis for the world, with the time it took."),
        ] + CLIOptions.world()
    }

    static func run(_ invocation: ParsedInvocation) async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let world = try CLIWorld(invocation)
        let elapsed = clock.now - start
        let statistics = world.index.statistics
        try world.emit(statistics) {
            BlueprintText.statistics(statistics) + "\nindexed in \(elapsed.formatted(.units(allowed: [.milliseconds])))"
        }
    }
}
