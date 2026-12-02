import Arguments
import Foundation
import Terminal

@main
enum BlueprintCLI {
    /// 0 found · 1 failed · 2 usage · 3 ambiguous · 4 no match.
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        if let spec = try? BlueprintCommand.spec() {
            arguments = TrailingOptions.normalized(arguments, root: spec)
        }
        await ArgumentProgram.main(arguments: arguments, command: BlueprintCommand.self, errorHandler: { error in
            let code: CLIExit
            switch error {
            case let failure as CLIFailure:
                code = failure.exit
            case is ArgumentParseError:
                code = .usage
            default:
                code = .failure
            }
            if let message = (error as? LocalizedError)?.errorDescription ?? (error is CLIFailure ? nil : "\(error)") {
                Terminal.write("blueprint: \(message)\n", to: .standardError)
            }
            return code.rawValue
        })
    }
}

enum BlueprintCommand: ArgumentCommand {
    static let name = "blueprint"

    static var children: [ArgumentCommandType] {
        [
            FindCommand.self,
            OutlineCommand.self,
            ExpandCommand.self,
            ExploreCommand.self,
            ContainsCommand.self,
            ReportCommand.self,
            StatsCommand.self,
        ]
    }

    static func components() throws -> [CommandComponentLowerable] {
        [
            about(
                "A syntactic code map: declarations, references and how each was resolved, without a compiler. Read-only. The world is the Swift package containing --root (default: the current directory), or its whole monorepo. Exit codes: 0 found, 1 failed, 2 usage, 3 ambiguous, 4 no match."
            ),
        ]
    }
}
