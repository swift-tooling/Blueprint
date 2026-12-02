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

        public static func discover(
            root: URL,
            profile: Profile = .swift
        ) throws -> Workspace {
            let root = root.standardizedFileURL
            let fileSystem = FileSystem.default
            guard fileSystem.exists(root) else {
                throw WorkspaceError.missingRoot(root.path)
            }

            var modules: [Module] = []
            var sources: [SourceFile] = []

            func add(
                module name: String,
                role: ModuleRole,
                directory: URL
            ) throws {
                let files = try walk(directory, profile: profile)
                guard !files.isEmpty else { return }
                modules.append(Module(name: name, role: role, path: relative(directory, to: root)))
                for url in files {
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
                    let entries = try fileSystem.directory.entries(url)
                        .filter { $0.kind == .directory && !$0.url.lastPathComponent.hasPrefix(".") }
                        .sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
                    for entry in entries {
                        try add(module: entry.url.lastPathComponent, role: role, directory: entry.url)
                    }
                }
            }

            if fileSystem.exists(root.appendingPathComponent("Package.swift")) {
                try addPackage(root)
            } else {
                // A directory of packages (a monorepo): every package is part
                // of the world, so references between them resolve.
                let packages = findPackages(under: root)
                if packages.isEmpty {
                    let files = safeWalk(root, profile: profile)
                    if !files.isEmpty {
                        modules.append(Module(name: root.lastPathComponent, role: .source, path: ""))
                        for url in files {
                            sources.append(SourceFile(url: url, path: relative(url, to: root), module: root.lastPathComponent))
                        }
                    }
                } else {
                    for package in packages {
                        try addPackage(package)
                    }
                }
            }

            return Workspace(root: root, modules: modules, sources: sources)
        }

        /// Read and extract every file, then link the world.
        public func index(profile: Profile = .swift) throws -> Index {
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
            return Index.build(root: root.path, modules: modules, files: facts, profile: profile)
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

        /// Never entered while looking for sources: build products, other
        /// tools' trees, and secret-holding `env` directories.
        static let skippedDirectories: Set<String> = [".build", "node_modules", "env", "checkouts", "DerivedData", "Pods"]

        /// Directories holding a `Package.swift` beneath `root` (not descending
        /// into a package: its own Tests/Benchmarks packages are part of it).
        static func findPackages(under root: URL, maxDepth: Int = 6) -> [URL] {
            var packages: [URL] = []
            var pending: [(URL, Int)] = [(root, 0)]
            while let (directory, depth) = pending.popLast() {
                guard depth < maxDepth, let entries = try? FileSystem.default.directory.entries(directory) else { continue }
                for entry in entries where entry.kind == .directory {
                    let name = entry.url.lastPathComponent
                    guard !name.hasPrefix("."), !skippedDirectories.contains(name) else { continue }
                    if FileSystem.default.exists(entry.url.appendingPathComponent("Package.swift")) {
                        packages.append(entry.url)
                    } else {
                        pending.append((entry.url, depth + 1))
                    }
                }
            }
            return packages.sorted { $0.path < $1.path }
        }

        /// Source files under a directory that is not a package, skipping
        /// `skippedDirectories` and hidden entries; unreadable directories are left out.
        static func safeWalk(_ root: URL, profile: Profile) -> [URL] {
            var files: [URL] = []
            var pending = [root]
            while let directory = pending.popLast() {
                guard let entries = try? FileSystem.default.directory.entries(directory) else { continue }
                for entry in entries {
                    let name = entry.url.lastPathComponent
                    guard !name.hasPrefix("."), !skippedDirectories.contains(name) else { continue }
                    if entry.kind == .directory {
                        pending.append(entry.url)
                    } else if entry.kind == .file, profile.fileExtensions.contains(entry.url.pathExtension) {
                        files.append(entry.url)
                    }
                }
            }
            return files.sorted { $0.path < $1.path }
        }

        static func walk(
            _ directory: URL,
            profile: Profile
        ) throws -> [URL] {
            let walker = PathWalker(
                root: directory,
                configuration: .init(
                    includeHidden: false,
                    followSymlinks: false,
                    emitDirectories: false,
                    emitFiles: true
                )
            )
            return try walker.walk()
                .map(\.url)
                .filter { profile.fileExtensions.contains($0.pathExtension) }
                .sorted { $0.path < $1.path }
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
