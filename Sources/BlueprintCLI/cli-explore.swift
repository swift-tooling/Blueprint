import Arguments
import Blueprint
import BlueprintTerminal
import Foundation
import Surface
import Terminal

/// `blueprint explore`: an `ExploreSession` full screen.
enum ExploreCommand: RunnableArgumentCommand {
    static let name = "explore"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Explore callers (or, with Tab, what a symbol uses) as a tree that grows in place."),
            arg("symbol", as: String.self, help: "A name, qualified name or key that names one symbol."),
            flag("out", negation: .none, help: "Start with what the symbol uses (default: who uses it)."),
        ] + CLIOptions.world()
    }

    static func run(_ invocation: ParsedInvocation) async throws {
        let query = try invocation.require("symbol", as: String.self)
        let world = try CLIWorld(invocation)
        var session = ExploreSession(
            index: world.index,
            root: try world.symbol(query),
            direction: try invocation.flag("out") ? .outgoing : .incoming
        )

        let terminal = try TerminalSession(options: .interactive)
        defer { terminal.restore() }
        let reader = TerminalKeyReader()

        var drawn: (rows: Int, columns: Int)?
        while true {
            let size = Terminal.size(for: .standardError)
            // A resize clears first, so no stale cells survive the new layout.
            let resized = drawn.map { $0 != (size.rows, size.columns) } ?? true
            Terminal.write((resized ? "\u{1B}[2J" : "") + session.frame(rows: size.rows, columns: size.columns), to: .standardError)
            Terminal.flush(.standardError)
            drawn = (size.rows, size.columns)

            // Wait for a key, looking at the size meanwhile.
            var pressed: SurfaceInput.Key?
            while pressed == nil {
                pressed = reader.readKey(timeoutMilliseconds: 150)
                let now = Terminal.size(for: .standardError)
                if pressed == nil, now.rows != size.rows || now.columns != size.columns {
                    break
                }
            }
            guard let key = pressed else { continue }
            if case .control(let c) = key, c == "C" || c == "D" {
                return
            }
            if session.handle(key) == .close {
                return
            }
        }
    }
}
