public extension Blueprint {
    /// The kind of a lexical scope, decided by what opened it.
    enum ScopeKind: String, Sendable, Codable, Hashable {
        case file
        case type
        case extension_ = "extension"
        case function
        case accessor
        case closure
        case control
    }

    struct Scope: Sendable, Codable, Hashable {
        public var kind: ScopeKind
        public var parent: Int?
        /// Index of the declaration whose body this scope is.
        public var owner: Int?
        public var line: Int
        /// Line of the closing brace; nil for the file scope.
        public var endLine: Int?
        /// For a closure passed to a collection method (`xs.map {`,
        /// `xs.sorted { a, b in`): the chain each parameter position (`$0`,
        /// `$1`) takes its value from; nil where unknown.
        public var parameters: [[ChainStep]?]?
        /// For a closure with a written result type: `{ x -> Node in`.
        public var result: String?
        /// For a closure whose value the enclosing function returns through
        /// `map`/`compactMap`/`flatMap` (`return xs.map { .x($0) }`): its
        /// result is the function's, one level unwrapped.
        public var forwardsResult: Bool?

        public init(
            kind: ScopeKind,
            parent: Int?,
            owner: Int?,
            line: Int
        ) {
            self.kind = kind
            self.parent = parent
            self.owner = owner
            self.line = line
        }
    }

    enum DeclarationKind: String, Sendable, Codable, Hashable {
        case structure = "struct"
        case classType = "class"
        case enumeration = "enum"
        case protocolType = "protocol"
        case actor
        case extension_ = "extension"
        case function = "func"
        case initializer = "init"
        case deinitializer = "deinit"
        case subscript_ = "subscript"
        case variable = "var"
        case constant = "let"
        case enumCase = "case"
        case typeAlias = "typealias"
        case associatedType = "associatedtype"
        case macro

        public var isNominalType: Bool {
            switch self {
            case .structure, .classType, .enumeration, .protocolType, .actor:
                return true
            default:
                return false
            }
        }

        public var isTypeLike: Bool {
            isNominalType || self == .typeAlias || self == .associatedType
        }

        public var isCallable: Bool {
            switch self {
            case .function, .initializer, .subscript_, .macro, .enumCase:
                return true
            default:
                return false
            }
        }

        public var isValue: Bool {
            self == .variable || self == .constant
        }
    }

    enum Access: String, Sendable, Codable, Hashable {
        case open
        case `public`
        case package
        case `internal`
        case `fileprivate`
        case `private`
    }

    struct Parameter: Sendable, Codable, Hashable {
        /// External label; "_" when the call site passes no label.
        public var label: String
        /// Internal name, a local inside the body.
        public var name: String
        public var type: String
        public var hasDefault: Bool

        public init(
            label: String,
            name: String,
            type: String,
            hasDefault: Bool
        ) {
            self.label = label
            self.name = name
            self.type = type
            self.hasDefault = hasDefault
        }
    }

    struct GenericParameter: Sendable, Codable, Hashable {
        public var name: String
        public var constraint: String?

        public init(
            name: String,
            constraint: String?
        ) {
            self.name = name
            self.constraint = constraint
        }
    }

    struct Attribute: Sendable, Codable, Hashable {
        public var name: String
        /// String literal arguments, stored as searchable facts.
        public var literals: [String]

        public init(
            name: String,
            literals: [String]
        ) {
            self.name = name
            self.literals = literals
        }
    }

    struct Declaration: Sendable, Codable, Hashable {
        public var kind: DeclarationKind
        public var name: String
        /// Path of the enclosing type ("Shelf", "Outer.Inner"); empty at module level.
        /// For an extension, `name` holds the extended path and `owner` is empty.
        public var owner: [String]
        public var parameters: [Parameter]
        public var genericParameters: [GenericParameter]
        /// Annotation of a value, return type of a function, target of an alias.
        public var typeText: String?
        /// `let x = Name(…)`: the type a value starts as, when it is spelled.
        public var inferredType: String?
        /// `let x = a.b(c)[d]`, `for x in a.b`: the chain the value comes from,
        /// typed by the linker when no type is written.
        public var initializer: [ChainStep]?
        /// Inheritance and conformance list as written.
        public var inherits: [String]
        public var access: Access?
        public var isStatic: Bool
        public var attributes: [Attribute]
        /// Scope the declaration sits in.
        public var scope: Int
        /// Scope of its body, if it has one.
        public var body: Int?
        public var line: Int
        public var column: Int
        /// For a local bound with `=`: where it becomes visible (the end of
        /// its initializer); `line`/`column` only.
        public var visibleFrom: LabelSite?
        /// Declared directly in a protocol body.
        public var isRequirement: Bool
        /// Written with `override`: used through its superclass.
        public var isOverride: Bool = false
        /// Declared inside a function, closure or control body: kept for shadowing, not a symbol.
        public var isLocal: Bool

        public init(
            kind: DeclarationKind,
            name: String,
            owner: [String],
            scope: Int,
            line: Int,
            column: Int
        ) {
            self.kind = kind
            self.name = name
            self.owner = owner
            self.parameters = []
            self.genericParameters = []
            self.typeText = nil
            self.inferredType = nil
            self.initializer = nil
            self.inherits = []
            self.access = nil
            self.isStatic = false
            self.attributes = []
            self.scope = scope
            self.body = nil
            self.line = line
            self.column = column
            self.isRequirement = false
            self.isLocal = false
        }

        /// Labels as a call site writes them: `place(_:at:)`.
        public var labelSignature: String {
            guard kind.isCallable, kind != .enumCase || !parameters.isEmpty else {
                return ""
            }
            return "(" + parameters.map { "\($0.label):" }.joined() + ")"
        }

        /// Labels and spelled types: `(_:Item,at:Int)`. Tells overloads apart at the declaration.
        public var typedSignature: String {
            guard kind.isCallable, kind != .enumCase || !parameters.isEmpty else {
                return ""
            }
            return "(" + parameters.map { "\($0.label):\($0.type)" }.joined(separator: ",") + ")"
        }

        /// Path of the type this declaration's members belong to, if it is a type or extension.
        public var memberPath: [String]? {
            if kind == .extension_ {
                return name.split(separator: ".").map(String.init)
            }
            if kind.isNominalType {
                return owner + [name]
            }
            return nil
        }
    }

    enum OccurrenceShape: String, Sendable, Codable, Hashable {
        /// A plain name: `place`, `Item`.
        case bare
        /// `receiver.name`.
        case member
        /// `.name` with no receiver.
        case implicitMember
        /// A name in a type position.
        case type
        /// A name in an inheritance list.
        case inheritance
        /// The name after `extension`.
        case extended
        /// `@Name`.
        case attribute
    }

    enum Receiver: Sendable, Codable, Hashable {
        /// An identifier or a dotted type path: `crate`, `Outer.Inner`.
        case name(String)
        case selfValue
        case selfType
        case superValue
        /// `$0`, `$1`.
        case dollar(String)
        /// A constructor call: `Shelf().place(…)`, `JSONEncoder().encode(…)`.
        case constructed(String)
        /// A chain the linker can type step by step: `facts.scopes[s].owner`,
        /// `walker.joinTokens(from: a, to: b)`.
        case chain([ChainStep])
        /// Anything else: a literal, a closure result, a parenthesized expression.
        case expression
    }

    /// Where an implicit member (`.fast`, `.init(…)`) gets its type from.
    enum Expectation: Sendable, Codable, Hashable {
        /// An argument: the callee's occurrence (index in the file's
        /// occurrences), the argument's position and label.
        case argument(callee: Int, position: Int, label: String?)
        /// The type of a value it is compared with, assigned to or matched
        /// against: `a.kind == .x`, `mode = .x`, `x ?? .x`, `if case .x = v`.
        case value([ChainStep])
        /// The type annotation of the binding it initializes: `let t: [K: V] = …`.
        case written(String)
        /// A `case` label of `switch subject`.
        case caseOf([ChainStep])
        /// `return .x`: the enclosing function's return type.
        case returned
        /// The first expression of a body: a single-expression function or
        /// getter returns it (`var v: T { .x }`).
        case bodyValue
        /// A case's value in a switch that is a body's value.
        case switchValue
        /// An element of an array or set literal whose type is expected.
        indirect case element(Expectation)
        /// A value in a dictionary literal whose type is expected.
        indirect case dictionaryValue(Expectation)
        /// Element `position` of a tuple whose type is expected: `("a", .x)`.
        indirect case tupleElement(Expectation, Int)
        /// A tuple of chains: `switch (relation, direction)`.
        case tuple([[ChainStep]?])
    }

    /// One step of a value chain, read left to right.
    enum ChainStep: Sendable, Codable, Hashable {
        /// The label a `.call` ends with when a trailing closure follows.
        public static let trailingClosure = "{}"

        /// A call's labels without the trailing-closure mark, and whether it was there.
        public static func split(_ labels: [String]) -> ([String], Bool) {
            labels.last == trailingClosure ? (Array(labels.dropLast()), true) : (labels, false)
        }

        /// The head: a value, a type or a function name; `self`.
        case name(String)
        /// `.member`
        case member(String)
        /// `(…)` with its argument labels ("_" when unlabeled).
        case call([String])
        /// `[…]`
        case subscript_
        /// `[a..<b]`, `[a...]`: a range subscript, a slice.
        case slice
        /// One element of a sequence: what `for x in` binds.
        case element
        /// What `x.map {` / `x.flatMap {` hands its closure: the wrapped value
        /// when `x` is optional, an element when it is a sequence.
        case mapped
        /// Payload `position` of enum case `name`: what `case .name(let x)` binds.
        case payload(String, Int)
        /// An array of the value so far: `xs.map { T(…) }` is `[T]`, written
        /// as the closure's steps followed by this one.
        case collected
    }

    /// A named argument label and where it is written.
    struct LabelSite: Sendable, Codable, Hashable {
        public var name: String
        public var line: Int
        public var column: Int

        public init(name: String, line: Int, column: Int) {
            self.name = name
            self.line = line
            self.column = column
        }
    }

    struct Occurrence: Sendable, Codable, Hashable {
        public var name: String
        public var shape: OccurrenceShape
        public var receiver: Receiver?
        /// Argument labels when the name is called; "_" for unlabeled arguments.
        public var callLabels: [String]?
        public var trailingClosure: Bool
        /// Where each named argument label is written, for labels that name
        /// stored properties (memberwise initializers).
        public var labelSites: [LabelSite]?
        /// For an implicit member: where its type comes from.
        public var expectation: Expectation?
        /// Called with exactly one literal argument: `Name("x")`.
        public var literalArgument: Bool?
        public var scope: Int
        /// The symbol-level declaration the occurrence belongs to.
        public var context: Int?
        public var line: Int
        public var column: Int

        public init(
            name: String,
            shape: OccurrenceShape,
            receiver: Receiver?,
            callLabels: [String]?,
            trailingClosure: Bool,
            scope: Int,
            context: Int?,
            line: Int,
            column: Int
        ) {
            self.name = name
            self.shape = shape
            self.receiver = receiver
            self.callLabels = callLabels
            self.trailingClosure = trailingClosure
            self.scope = scope
            self.context = context
            self.line = line
            self.column = column
        }
    }

    /// Everything the extractor learns from one file. A pure function of its bytes.
    struct FileFacts: Sendable, Codable, Hashable {
        public var path: String
        public var module: String
        public var imports: [String]
        public var scopes: [Scope]
        public var declarations: [Declaration]
        public var occurrences: [Occurrence]
        public var lineCount: Int

        public init(
            path: String,
            module: String
        ) {
            self.path = path
            self.module = module
            self.imports = []
            self.scopes = []
            self.declarations = []
            self.occurrences = []
            self.lineCount = 0
        }
    }
}
