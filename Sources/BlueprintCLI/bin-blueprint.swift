import Arguments

@main
enum BlueprintCLI {
    static func main() async {
        await BlueprintCommand.main()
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
            StatsCommand.self,
        ]
    }

    static func components() throws -> [CommandComponentLowerable] {
        [
            about(
                "A syntactic code map: declarations, references and how each was resolved, without a compiler. Read-only. The world is the Swift package containing --root (default: the current directory)."
            ),
        ]
    }
}
