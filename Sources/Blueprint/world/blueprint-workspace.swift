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

            if fileSystem.exists(root.appendingPathComponent("Package.swift")) {
                let layout: [(String, ModuleRole)] = [
                    ("Sources", .source),
                    ("Tests/Sources", .tests),
                    ("Benchmarks/Sources", .benchmarks),
                ]
                for (directory, role) in layout {
                    let url = root.appendingPathComponent(directory)
                    guard fileSystem.exists(url) else { continue }
                    let entries = try fileSystem.directory.entries(url)
                        .filter { $0.kind == .directory && !$0.url.lastPathComponent.hasPrefix(".") }
                        .sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
                    for entry in entries {
                        try add(module: entry.url.lastPathComponent, role: role, directory: entry.url)
                    }
                }
            } else {
                try add(module: root.lastPathComponent, role: .source, directory: root)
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
