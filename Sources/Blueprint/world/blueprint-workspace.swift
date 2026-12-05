import Foundation
import IO
import Path
import Readers

public extension Blueprint {
    struct SourceFile: Sendable, Hashable {
        public let url: URL
        /// Relative to the world root.
        public let path: String
        public let module: String
    }

    enum WorkspaceError: Error, Sendable, CustomStringConvertible {
        case missingRoot(String)
        case unreadable(String)

        public var description: String {
            switch self {
            case let .missingRoot(path):
                return "no directory at \(path)"
            case let .unreadable(path):
                return "could not read \(path)"
            }
        }
    }

    /// The files of one world. A Swift package root gives one module per
    /// `Sources/<Name>/`, plus `Tests/Sources/<Name>/` and `Benchmarks/Sources/<Name>/`;
    /// any other directory is one module named after it.
    struct Workspace: Sendable {
        public let root: URL
        public let modules: [Module]
        public let sources: [SourceFile]
        /// Found and not read: by `policy` (with its reason) or unreadable.
        public let withheld: [Withheld]
        /// How long `discover` took.
        public var discovery: Duration?

        public struct Withheld: Sendable, Hashable, Codable {
            /// Absolute while walking; relative to the world root in a `Workspace`.
            public let path: String
            public let reason: String

            init(url: URL, reason: String) {
                self.path = url.standardizedFileURL.path
                self.reason = reason
            }

            init(path: String, reason: String) {
                self.path = path
                self.reason = reason
            }
        }

        public static func discover(
            root: URL,
            profile: Profile = .swift
        ) throws -> Workspace {
            let clock = ContinuousClock()
            let started = clock.now
            let root = root.standardizedFileURL
            let fileSystem = FileSystem.default
            guard fileSystem.exists(root) else {
                throw WorkspaceError.missingRoot(root.path)
            }

            var modules: [Module] = []
            var sources: [SourceFile] = []
            var withheld: [Withheld] = []
            // One policy for the whole world, its rules relative to the root.
            let access = try Self.access(root)

            func add(
                module name: String,
                role: ModuleRole,
                directory: URL
            ) throws {
                let walked = try walk(directory, profile: profile, access: access)
                withheld += walked.withheld
                guard !walked.files.isEmpty else { return }
                modules.append(Module(name: name, role: role, path: relative(directory, to: root)))
                for url in walked.files {
                    sources.append(SourceFile(url: url, path: relative(url, to: root), module: name))
                }
            }

            /// A package's modules: one per directory of `Sources/`,
            /// `Tests/Sources/` and `Benchmarks/Sources/`.
            func addPackage(_ package: URL) throws {
                let layout: [(String, ModuleRole)] = [
                    ("Sources", .source),
                    ("Tests/Sources", .tests),
                    ("Benchmarks/Sources", .benchmarks),
                ]
                for (directory, role) in layout {
                    let url = package.appendingPathComponent(directory)
                    guard fileSystem.exists(url) else { continue }
                    // Module directories, through the policy (`Sources/env` is withheld).
                    let listing = try access.scans.walk(
                        from: url,
                        configuration: .init(maxDepth: 1, emitFiles: false)
                    )
                    withheld += Self.withheld(listing, profile: nil)
                    for entry in listing.entries where entry.depth == 1 {
                        try add(module: entry.url.lastPathComponent, role: role, directory: entry.url)
                    }
                }
            }

            if fileSystem.exists(root.appendingPathComponent("Package.swift")) {
                try addPackage(root)
            } else {
                // A directory of packages (a monorepo): every package is part
                // of the world, so references between them resolve.
                let found = packages(under: root, access: access)
                withheld += found.withheld
                if found.packages.isEmpty {
                    let walked = try walk(root, profile: profile, access: access)
                    withheld += walked.withheld
                    if !walked.files.isEmpty {
                        modules.append(Module(name: root.lastPathComponent, role: .source, path: ""))
                        for url in walked.files {
                            sources.append(SourceFile(url: url, path: relative(url, to: root), module: root.lastPathComponent))
                        }
                    }
                } else {
                    for package in found.packages {
                        try addPackage(package)
                    }
                }
            }

            var seen: Set<String> = []
            let relativeWithheld = withheld
                .map { Withheld(path: relative(URL(fileURLWithPath: $0.path), to: root), reason: $0.reason) }
                .filter { seen.insert($0.path).inserted }
                .sorted { $0.path < $1.path }
            return Workspace(
                root: root,
                modules: modules,
                sources: sources,
                withheld: relativeWithheld,
                discovery: clock.now - started
            )
        }

        /// Read and extract every file, then link the world.
        public func index(profile: Profile = .swift) throws -> Index {
            let clock = ContinuousClock()
            let started = clock.now
            var facts: [FileFacts] = []
            facts.reserveCapacity(sources.count)
            for source in sources {
                let bytes: [UInt8]
                do {
                    bytes = Array(try DataFileReader(source.url).read().data)
                } catch {
                    throw WorkspaceError.unreadable(source.path)
                }
                facts.append(Extractor.extract(bytes: bytes, path: source.path, module: source.module, profile: profile))
            }
            let extracted = clock.now
            var index = Index.build(root: root.path, modules: modules, files: facts, withheld: withheld, profile: profile)
            index.statistics.phases["extract"] = Self.milliseconds(extracted - started)
            index.statistics.phases["link"] = Self.milliseconds(clock.now - extracted)
            if let discovery {
                index.statistics.phases["discover"] = Self.milliseconds(discovery)
            }
            return index
        }

        static func milliseconds(_ duration: Duration) -> Int {
            Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
        }

        /// The nearest directory at or above `url` that holds a `Package.swift`, or `url` itself.
        /// What to map from `url`: inside a monorepo (a git repository with
        /// no `Package.swift` of its own and several packages), the whole
        /// repository, so references between its packages resolve; otherwise
        /// the nearest package.
        public static func worldRoot(containing url: URL) -> URL {
            let package = packageRoot(containing: url)
            var current = url.standardizedFileURL
            let fileSystem = FileSystem.default
            while true {
                if fileSystem.exists(current.appendingPathComponent(".git")) {
                    if !fileSystem.exists(current.appendingPathComponent("Package.swift")),
                       findPackages(under: current).count > 1 {
                        return current
                    }
                    return package
                }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path || parent.path.isEmpty {
                    return package
                }
                current = parent
            }
        }

        public static func packageRoot(containing url: URL) -> URL {
            var current = url.standardizedFileURL
            let fileSystem = FileSystem.default
            while true {
                if fileSystem.exists(current.appendingPathComponent("Package.swift")) {
                    return current
                }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path || parent.path.isEmpty {
                    return url.standardizedFileURL
                }
                current = parent
            }
        }

        /// What Blueprint never reads: Path's workspace defaults (build
        /// output, `.git`, keys, `.env` files, databases), plus secret-holding
        /// `env` directories and other tools' dependency trees.
        public static let policy = PathAccessPolicy.defaults.workspace.prepending([
            .denyComponent("env", reason: "Environment and key directories are never read."),
            .denyComponent("checkouts", reason: "Dependency checkouts are not part of the world."),
            .denyComponent("Pods", reason: "Dependency checkouts are not part of the world."),
        ])

        /// Directories holding a `Package.swift` beneath `root` (not descending
        /// into a package: its own Tests/Benchmarks packages are part of it).
        static func findPackages(under root: URL, maxDepth: Int = 6) -> [URL] {
            guard let access = try? access(root) else { return [] }
            return packages(under: root, maxDepth: maxDepth, access: access).packages
        }

        /// The packages beneath `root`, and what the policy withheld on the way.
        static func packages(
            under root: URL,
            maxDepth: Int = 6,
            access: PathAccessController
        ) -> (packages: [URL], withheld: [Withheld]) {
            guard let report = try? access.scans.walk(
                from: root,
                configuration: .init(
                    maxDepth: maxDepth,
                    emitDirectories: false,
                    emitFiles: false,
                    boundaries: ["Package.swift"],
                    holdsUnreadable: true
                )
            ) else { return ([], []) }
            var packages: [URL] = []
            for hold in report.held where hold.reason == .boundary("Package.swift") {
                packages.append(hold.entry.url)
            }
            return (packages, withheld(report, profile: nil))
        }

        /// Source files under `directory`, and what the policy withheld there.
        static func walk(
            _ directory: URL,
            profile: Profile,
            access: PathAccessController
        ) throws -> (files: [URL], withheld: [Withheld]) {
            let report = try access.scans.walk(
                from: directory,
                configuration: .init(
                    emitDirectories: false,
                    holdsUnreadable: true
                )
            )
            let files = report.entries
                .map(\.url)
                .filter { profile.fileExtensions.contains($0.pathExtension) }
            return (files, withheld(report, profile: profile))
        }

        static func access(_ root: URL) throws -> PathAccessController {
            PathAccessController.project(scope: try PathAccessScope(root: root, policy: policy))
        }

        /// Withheld directories, and withheld files the profile would have read.
        static func withheld(_ report: PathWalkReport, profile: Profile?) -> [Withheld] {
            report.held.compactMap { hold in
                let reason: String
                switch hold.reason {
                case let .withheld(text):
                    reason = text ?? "policy"
                case .unreadable:
                    reason = "unreadable"
                case .boundary:
                    return nil
                }
                if hold.entry.type == .file {
                    guard let profile, profile.fileExtensions.contains(hold.entry.url.pathExtension) else { return nil }
                }
                return Withheld(url: hold.entry.url, reason: reason)
            }
        }

        static func relative(
            _ url: URL,
            to root: URL
        ) -> String {
            let path = url.standardizedFileURL.path
            let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
            return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
        }
    }
}
