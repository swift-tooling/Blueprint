import Arguments

/// `blueprint contains -- --wc --view`: text after `--` is one word (quote it
/// to search for several), and this command's own options written after it
/// are options. Names come from the command's spec, so they cannot drift.
enum TrailingOptions {
    /// The arguments with options that follow the text moved before `--`.
    static func normalized(_ arguments: [String], root: CommandSpec) -> [String] {
        guard let marker = arguments.firstIndex(of: "--"), marker + 2 < arguments.count,
              let name = arguments.first(where: { !$0.hasPrefix("-") }),
              let command = root.children.first(where: { $0.name.rawValue == name || $0.aliases.contains { $0.rawValue == name } })
        else { return arguments }

        var flags: Set<String> = []
        var valued: Set<String> = []
        func collect(_ params: [ParamSpec]) {
            for param in params {
                switch param {
                case let .flag(spec):
                    flags.formUnion(([spec.name] + spec.aliases).map { "--" + $0.rawValue })
                case let .option(spec):
                    valued.formUnion(([spec.name] + spec.aliases).map { "--" + $0.rawValue })
                case let .group(group):
                    collect(group.params)
                case .positional:
                    break
                }
            }
        }
        collect(command.params)

        var moved: [String] = []
        var rest: [String] = []
        var i = marker + 2
        while i < arguments.count {
            let argument = arguments[i]
            let option = argument.split(separator: "=", maxSplits: 1).first.map(String.init) ?? argument
            if flags.contains(argument) {
                moved.append(argument)
            } else if valued.contains(option), option != argument {
                moved.append(argument)
            } else if valued.contains(argument), i + 1 < arguments.count {
                moved += [argument, arguments[i + 1]]
                i += 1
            } else {
                rest.append(argument)
            }
            i += 1
        }
        return Array(arguments[..<marker]) + moved + ["--", arguments[marker + 1]] + rest
    }
}
