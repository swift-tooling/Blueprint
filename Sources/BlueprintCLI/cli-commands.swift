import Arguments
import Blueprint
import BlueprintText
import BlueprintViews
import Foundation
import Reporting
import Terminal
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
    case missingQuery(String)
    /// Exit with a code; the result was already printed.
    case quiet(CLIExit)

    var exit: CLIExit {
        switch self {
        case .noSuchFile, .noSymbol: .noMatch
        case .ambiguous: .ambiguous
        case .missingQuery: .usage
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
        case let .missingQuery(name):
            return "missing \(name); for text starting with a dash put it after --, as in `blueprint find -- --wc`"
        case .quiet:
            return nil
        }
    }
}

extension ParsedInvocation {
    /// A positional query, or what follows `--` (`blueprint find -- --wc`):
    /// text that starts with a dash cannot be a positional before `--`.
    func query(_ name: String) throws -> String {
        if let value = try value(ParamName(name), as: String.self) {
            return value
        }
        guard !passthrough.isEmpty else {
            throw CLIFailure.missingQuery(name)
        }
        return passthrough.joined(separator: " ")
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

    /// Draw a view document at the terminal's width (100 when piped).
    func draw(_ document: () throws -> ReportDocument) throws {
        let columns = isatty(STDOUT_FILENO) == 1 ? max(40, Terminal.size(for: .standardOutput).columns) : 100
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
            arg("query", as: String.self, arity: .optional, help: "What to look for (after -- when it starts with a dash)."),
            opt("limit", as: Int.self, help: "Maximum results (default 20)."),
        ] + CLIOptions.world()
    }

    static func run(_ invocation: ParsedInvocation) async throws {
        let query = try invocation.query("query")
        let limit = try invocation.value("limit", as: Int.self) ?? 20
        let world = try CLIWorld(invocation)
        let result = world.index.find(query, limit: limit)
        try world.emit(result) { BlueprintText.find(result) }
        if result.symbols.isEmpty {
            if !world.json {
                print("For text inside the code (strings, comments), try `blueprint contains -- \(query)`.")
            }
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
            arg("symbol", as: String.self, arity: .optional, help: "A name, qualified name or key that names one symbol."),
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
        let query = try invocation.query("symbol")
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

enum ContainsCommand: RunnableArgumentCommand {
    static let name = "contains"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Text anywhere in the sources, grouped by the symbol it sits in: strings, comments and code. `find` matches names; this matches contents."),
            arg("text", as: String.self, arity: .optional, help: "The text (after -- when it starts with a dash: `contains -- --wc`)."),
            opt("in", as: String.self, help: "Materials to search: literals, comments, code, comma-separated (default all)."),
            opt("exclude", as: String.self, arity: .variadic, help: "Leave out lines containing this text; repeatable."),
            flag("ignore-case", negation: .none, help: "Match regardless of case."),
            flag("sources-only", negation: .none, help: "Leave out test and benchmark modules."),
            flag("summary", negation: .none, help: "One line per place with its count, no match lines."),
            opt("limit", as: Int.self, help: "Match lines to list (default 200); every place is counted and listed."),
            CLIOptions.view,
        ] + CLIOptions.world()
    }

    static func run(_ invocation: ParsedInvocation) async throws {
        let text = try invocation.query("text")
        let world = try CLIWorld(invocation)
        var materials = Set(Blueprint.Material.allCases)
        if let raw = try invocation.value("in", as: String.self) {
            materials = Set(raw.split(separator: ",").compactMap { word -> Blueprint.Material? in
                switch word.trimmingCharacters(in: .whitespaces) {
                case "literals", "literal", "strings": .literal
                case "comments", "comment": .comment
                case "code": .code
                default: nil
                }
            })
        }
        let result = world.index.contains(
            Blueprint.ContainsRequest(
                text: text,
                materials: materials,
                excluding: try invocation.values("exclude", as: String.self),
                ignoreCase: try invocation.flag("ignore-case"),
                sourcesOnly: try invocation.flag("sources-only"),
                limit: try invocation.value("limit", as: Int.self) ?? 200
            )
        )
        let summary = try invocation.flag("summary")
        if try invocation.flag("view") {
            try world.draw { try BlueprintViews.contains(result, summary: summary) }
        } else {
            try world.emit(result) { BlueprintText.contains(result, summary: summary) }
        }
        if result.total == 0 {
            throw CLIFailure.quiet(.noMatch)
        }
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
