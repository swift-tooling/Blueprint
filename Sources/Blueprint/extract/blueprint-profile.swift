public extension Blueprint {
    /// What the generic walker needs to know about a language. Data, not a parser.
    struct Profile: Sendable {
        public var language: String
        public var fileExtensions: Set<String>
        /// Word at a statement head → declaration kind.
        public var introducers: [String: DeclarationKind]
        /// Introducers that are also ordinary names; they count only when a name follows.
        public var contextualIntroducers: Set<String>
        public var modifiers: Set<String>
        public var accessModifiers: [String: Access]
        /// Words whose following `{` opens a control scope.
        public var controlKeywords: Set<String>
        /// Words that never name a symbol.
        public var keywords: Set<String>
        /// Keywords that are ordinary names outside a declaration's head
        /// (`let required = …`, `x.optional`).
        public var contextualKeywords: Set<String>
        /// Member types of library types the world does not declare, as
        /// written: `String.utf8` → `[UInt8]`. Lets chains continue through them.
        public var knownMembers: [String: [String: String]]
        /// Words that are keywords only at a statement head inside an accessor body.
        public var accessorWords: Set<String>
        /// Words that are effects or modifiers inside type text, kept with a trailing space.
        public var typeWords: Set<String>
        /// Directives that take the rest of their line.
        public var lineDirectives: Set<String>
        public var importKeyword: String

        public init(
            language: String,
            fileExtensions: Set<String>,
            introducers: [String: DeclarationKind],
            contextualIntroducers: Set<String>,
            modifiers: Set<String>,
            accessModifiers: [String: Access],
            controlKeywords: Set<String>,
            keywords: Set<String>,
            accessorWords: Set<String>,
            typeWords: Set<String>,
            lineDirectives: Set<String>,
            importKeyword: String,
            contextualKeywords: Set<String> = [],
            knownMembers: [String: [String: String]] = [:]
        ) {
            self.language = language
            self.fileExtensions = fileExtensions
            self.introducers = introducers
            self.contextualIntroducers = contextualIntroducers
            self.modifiers = modifiers
            self.accessModifiers = accessModifiers
            self.controlKeywords = controlKeywords
            self.keywords = keywords
            self.accessorWords = accessorWords
            self.typeWords = typeWords
            self.lineDirectives = lineDirectives
            self.importKeyword = importKeyword
            self.contextualKeywords = contextualKeywords
            self.knownMembers = knownMembers
        }
    }
}

public extension Blueprint.Profile {
    static let swift = Blueprint.Profile(
        language: "swift",
        fileExtensions: ["swift"],
        introducers: [
            "struct": .structure,
            "class": .classType,
            "enum": .enumeration,
            "protocol": .protocolType,
            "actor": .actor,
            "extension": .extension_,
            "func": .function,
            "init": .initializer,
            "deinit": .deinitializer,
            "subscript": .subscript_,
            "var": .variable,
            "let": .constant,
            "case": .enumCase,
            "typealias": .typeAlias,
            "associatedtype": .associatedType,
            "macro": .macro,
        ],
        contextualIntroducers: ["actor", "macro"],
        modifiers: [
            "open", "public", "package", "internal", "fileprivate", "private",
            "static", "final", "override", "mutating", "nonmutating", "lazy",
            "weak", "unowned", "dynamic", "optional", "required", "convenience",
            "indirect", "nonisolated", "isolated", "consuming", "borrowing",
            "distributed", "prefix", "postfix", "infix", "unsafe",
        ],
        accessModifiers: [
            "open": .open,
            "public": .public,
            "package": .package,
            "internal": .internal,
            "fileprivate": .fileprivate,
            "private": .private,
        ],
        controlKeywords: [
            "if", "guard", "else", "for", "while", "repeat", "switch",
            "do", "catch", "defer",
        ],
        keywords: [
            "associatedtype", "class", "deinit", "enum", "extension", "fileprivate",
            "func", "import", "init", "inout", "internal", "let", "open", "operator",
            "private", "precedencegroup", "protocol", "public", "rethrows", "static",
            "struct", "subscript", "typealias", "var", "break", "case", "catch",
            "continue", "default", "defer", "do", "else", "fallthrough", "for",
            "guard", "if", "in", "repeat", "return", "throw", "switch", "where",
            "while", "Any", "as", "await", "false", "is", "nil", "self", "Self",
            "super", "throws", "true", "try", "async", "some", "any", "consuming",
            "borrowing", "nonisolated", "isolated", "convenience", "dynamic", "final",
            "lazy", "mutating", "nonmutating", "optional", "override", "required",
            "unowned", "weak", "indirect", "prefix", "postfix", "infix", "each",
            "Type", "Protocol", "_", "discard", "then", "sending",
        ],
        accessorWords: ["get", "set", "willSet", "didSet", "_read", "_modify", "init", "yield"],
        typeWords: ["some", "any", "inout", "borrowing", "consuming", "each", "repeat", "sending"],
        lineDirectives: ["#if", "#elseif", "#else", "#endif", "#warning", "#error", "#sourceLocation"],
        importKeyword: "import",
        contextualKeywords: [
            "open", "convenience", "dynamic", "final", "lazy", "mutating", "nonmutating",
            "optional", "override", "required", "unowned", "weak", "indirect",
            "prefix", "postfix", "infix",
        ],
        knownMembers: [
            "String": [
                "utf8": "[UInt8]", "utf16": "[UInt16]", "unicodeScalars": "[Unicode.Scalar]",
                "count": "Int", "isEmpty": "Bool",
            ],
            "Substring": [
                "utf8": "[UInt8]", "utf16": "[UInt16]", "unicodeScalars": "[Unicode.Scalar]",
                "count": "Int", "isEmpty": "Bool",
            ],
        ]
    )
}
