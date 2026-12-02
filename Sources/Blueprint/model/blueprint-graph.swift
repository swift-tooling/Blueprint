public extension Blueprint {
    enum ModuleRole: String, Sendable, Codable, Hashable {
        case source
        case tests
        case benchmarks
    }

    struct Module: Sendable, Codable, Hashable {
        public var name: String
        public var role: ModuleRole
        /// Directory relative to the world root.
        public var path: String

        public init(
            name: String,
            role: ModuleRole,
            path: String
        ) {
            self.name = name
            self.role = role
            self.path = path
        }
    }

    struct Symbol: Sendable, Codable, Hashable {
        public let id: Int
        /// Stable identity without a compiler: `swift:Shelf/Shelving.place(_:Item,at:Int)`.
        public let key: String
        public let kind: DeclarationKind
        public let name: String
        /// `Shelving.place(_:at:)`.
        public let display: String
        public let module: String
        public let role: ModuleRole
        public let path: String
        public let line: Int
        public let column: Int
        public let access: Access?
        public let isRequirement: Bool
        /// Path of the owning type, joined: `Shelf`, `Outer.Inner`.
        public let ownerPath: String
        public let file: Int
        public let declaration: Int
    }

    enum Relation: String, Sendable, Codable, Hashable, CaseIterable {
        case references
        case calls
        case conforms
        case inherits
        case extends
        case implements
        case annotates
    }

    enum BasisKind: String, Sendable, Codable, Hashable {
        /// One declaration fits through the scope chain and imports.
        case lexical
        /// A spelled receiver type: `Type.member`, `self.member`, `crate.top` with `crate: Crate`.
        case qualified
        /// Overloads told apart by argument labels.
        case labels
        /// The receiver's type is not written; it follows from declared types
        /// along a chain: `let d = declaration(of: s); d.kind`, `symbols[i].name`.
        case inferred
        /// A call to a protocol requirement; the conformer is decided at run time.
        case dispatch
        /// More than one declaration remains.
        case candidates
        /// Not resolved; the edge lists same-named declarations for review.
        case unresolved

        public var isResolved: Bool {
            self == .lexical || self == .qualified || self == .labels || self == .inferred
        }

        /// 0 for written or label-chosen targets, rising as certainty falls:
        /// inferred, dispatch (decided at run time), candidates, unresolved.
        public var weakness: Int {
            switch self {
            case .lexical, .qualified, .labels: 0
            case .inferred: 1
            case .dispatch: 2
            case .candidates: 3
            case .unresolved: 4
            }
        }

        /// A path is as certain as its weakest hop.
        public static func weakest(_ a: BasisKind, _ b: BasisKind) -> BasisKind {
            a.weakness >= b.weakness ? a : b
        }

        public var isCertainSite: Bool {
            isResolved || self == .dispatch
        }
    }

    struct Basis: Sendable, Codable, Hashable {
        public var kind: BasisKind
        /// Why an edge is unresolved: `$0`, `receiver`, `implicit member`, …
        public var reason: String?

        public init(
            _ kind: BasisKind,
            reason: String? = nil
        ) {
            self.kind = kind
            self.reason = reason
        }

        public var description: String {
            if let reason {
                return "\(kind.rawValue)(\(reason))"
            }
            return kind.rawValue
        }
    }

    struct Site: Sendable, Codable, Hashable, Comparable {
        public var path: String
        public var line: Int
        public var column: Int

        public init(
            path: String,
            line: Int,
            column: Int
        ) {
            self.path = path
            self.line = line
            self.column = column
        }

        public static func < (lhs: Site, rhs: Site) -> Bool {
            (lhs.path, lhs.line, lhs.column) < (rhs.path, rhs.line, rhs.column)
        }

        public var description: String {
            "\(path):\(line)"
        }
    }

    struct Edge: Sendable, Codable, Hashable {
        public let id: Int
        /// The symbol the occurrence belongs to; nil for file-level code.
        public let source: Int?
        /// The resolved target; nil for candidates and unresolved edges.
        public let target: Int?
        /// For `candidates` and `unresolved`: the declarations that could be meant.
        public let candidates: [Int]
        public let relation: Relation
        public let basis: Basis
        public let site: Site
        /// The name as written at the site.
        public let name: String
        /// File and declaration index the occurrence sits under, for outlines.
        public let file: Int
        public let context: Int?
    }
}
