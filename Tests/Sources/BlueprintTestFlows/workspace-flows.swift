import Blueprint
import Foundation
import IO
import TestFlows
import Writers

/// Discovery on disk: a directory of packages maps as one world, and what
/// the policy withholds (`env` anywhere) is reported, never read.
enum WorkspaceFlows {
    static let flows: [TestFlow] = [
        TestFlow("workspace-monorepo-withheld", tags: ["workspace"]) {
            let base = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("BlueprintWorkspace-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? FileSystem.default.remove(base)
            }
            let files = [
                "services/one/Package.swift": "// package",
                "services/one/Sources/One/one.swift": "import Lib\nfunc run() { helper() }\n",
                "services/one/Sources/One/env/secret.swift": "func leaked() {}\n",
                "lib/Package.swift": "// package",
                "lib/Sources/Lib/lib.swift": "public func helper() {}\n",
                "lib/Sources/env/keys.swift": "func moduleLeak() {}\n",
                "lib/Tests/Package.swift": "// nested tests package",
                "lib/Tests/Sources/LibTests/lib-tests.swift": "func checkHelper() { helper() }\n",
                "env/root.swift": "func rootLeak() {}\n",
            ]
            for (path, text) in files {
                try FileWriter(base.appendingPathComponent(path)).write(text, options: .overwriteWithoutBackup)
            }

            let workspace = try Blueprint.Workspace.discover(root: base)
            try Expect.equal(
                workspace.modules.map(\.name).sorted(),
                ["Lib", "LibTests", "One"],
                "two packages, the nested Tests package part of its parent"
            )
            try Expect.true(
                !workspace.sources.contains { $0.path.split(separator: "/").contains("env") },
                "nothing under env is read: \(workspace.sources.map(\.path))"
            )
            try Expect.equal(
                workspace.withheld.map(\.path),
                ["env", "lib/Sources/env", "services/one/Sources/One/env"],
                "every env found is reported: between packages, as a module, inside a module"
            )
            try Expect.true(
                workspace.withheld.allSatisfy { $0.reason == "Environment and key directories are never read." },
                "with the policy's reason"
            )

            let index = try workspace.index()
            try Expect.equal(index.statistics.withheld, workspace.withheld, "the index carries what was withheld")
            try Expect.equal(index.find("helper").total, 1, "references across packages resolve in one world")
            try Expect.true(
                !index.symbols.contains { ["leaked", "moduleLeak", "rootLeak"].contains($0.name) },
                "a withheld file declares nothing"
            )
            return []
        },
    ]
}
