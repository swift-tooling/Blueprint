import Blueprint
import Foundation
import TestFlows
import Writers

/// The audit runs SourceKit once over Blueprint's own `Sources/` (or the
/// package at `BLUEPRINT_AUDIT_ROOT`); every flow reads that one report.
enum AuditFlows {
    /// Accepted findings. A finding listed here and no longer produced fails
    /// as stale.
    static let exceptions: [Audit.Exception] = []

    /// Precision required of lexical, qualified and labels edges.
    static let gate = 0.99

    /// Recall floor over references that spell the symbol's name (not `Self`,
    /// subscript brackets or operators). Raised as resolution improves; a
    /// drop fails.
    static let recallFloor = 0.99

    struct Run {
        let report: Audit.Report
        let planted: Audit.Finding
    }

    static var auditsOtherRoot: Bool {
        !(ProcessInfo.processInfo.environment["BLUEPRINT_AUDIT_ROOT"] ?? "").isEmpty
    }

    static let root: URL = {
        if let path = ProcessInfo.processInfo.environment["BLUEPRINT_AUDIT_ROOT"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }()

    static let shared = Task { () throws -> Run in
        // Plant one wrong edge: a symbol's own declaration, claimed as a
        // lexical reference. SourceKit never lists it, so the audit must.
        let index = try Blueprint.Workspace.discover(root: root).index()
        let target = Audit.symbols(of: index).sorted { $0.key < $1.key }.first!
        var text = SourceText(root: root)
        let site = try text.site(.init(path: target.path, line: target.line, column: target.column))
        let report = try await Audit.run(root: root, planted: [target.key: [site]])
        return Run(report: report, planted: .init(symbol: target.key, site: site, detail: "lexical"))
    }

    static func accepted(_ finding: Audit.Finding) -> Bool {
        exceptions.contains { $0.symbol == finding.symbol && $0.site == finding.site.description }
    }

    static let flows: [TestFlow] = [
        TestFlow("sourcekit-planted-edge", tags: ["audit", "sourcekit"]) {
            let run = try await shared.value
            try Expect.true(run.report.wrong.contains(run.planted), "the planted edge is reported as wrong")
            return [.field("planted", run.planted.description)]
        },

        TestFlow("sourcekit-precision", tags: ["audit", "sourcekit"]) {
            let run = try await shared.value
            let report = run.report
            let wrong = report.wrong.filter { $0 != run.planted && !accepted($0) }
            let resolvedWrong = wrong.filter {
                Blueprint.BasisKind(rawValue: String($0.detail.prefix { $0 != ";" }))?.isResolved == true
            }
            let total = report.resolved.total - 1
            let precision = total == 0 ? 1 : Double(total - resolvedWrong.count) / Double(total)

            var diagnostics: [TestDiagnostic] = [
                .field("root", root.path),
                .field("symbols", "\(report.symbols)"),
                .field("sourcekit references", "\(report.references)"),
                .field("precision (resolved)", percent(precision)),
                .field("recall (certain edges)", percent(report.recall)),
                .field("recall (name spellings)", percent(spelledRecall(report))),
                .field("seconds", String(format: "%.1f", report.seconds)),
                .field("matched at byte column only", "\(report.byteColumns)"),
                .section("bases", report.bases.sorted { $0.key < $1.key }.map { key, tally in
                    "\(key): \(tally.confirmed) confirmed, \(tally.wrong) not listed by SourceKit"
                }),
                .section("missed, by why", report.missed.sorted { $0.value.count > $1.value.count }.map { key, findings in
                    "\(findings.count)  \(key)  e.g. \(findings.prefix(2).map(\.site.description).joined(separator: ", "))"
                }),
            ]
            if !wrong.isEmpty {
                diagnostics.append(.section("not listed by SourceKit", wrong.prefix(40).map(\.description)))
            }
            // BLUEPRINT_AUDIT_OUT=<file>: every finding, one per line, for working through them.
            if let out = ProcessInfo.processInfo.environment["BLUEPRINT_AUDIT_OUT"], !out.isEmpty {
                let lines = wrong.map { "wrong\t\($0)" }
                    + report.missed.keys.sorted().flatMap { key in report.missed[key]!.map { "missed\t\($0)" } }
                try FileWriter(URL(fileURLWithPath: (out as NSString).expandingTildeInPath))
                    .write(lines.joined(separator: "\n") + "\n", options: .overwriteWithoutBackup)
                diagnostics.append(.field("findings", out))
            }
            try Expect.true(precision >= gate, "precision \(percent(precision)) ≥ \(percent(gate))")
            // The floor guards Blueprint's own sources; other packages are measured.
            if !auditsOtherRoot {
                try Expect.true(spelledRecall(report) >= recallFloor, "recall \(percent(spelledRecall(report))) ≥ \(percent(recallFloor))")
            }
            return diagnostics
        },

        TestFlow("sourcekit-exceptions-current", tags: ["audit", "sourcekit"]) {
            let run = try await shared.value
            let produced = Set(run.report.wrong + run.report.missed.values.flatMap { $0 })
            let stale = exceptions.filter { exception in
                !produced.contains { $0.symbol == exception.symbol && $0.site.description == exception.site }
            }
            try Expect.true(stale.isEmpty, "stale exceptions: \(stale.map { "\($0.symbol) \($0.site)" })")
            return []
        },
    ]

    /// Recall leaving out SourceKit references that do not spell the name.
    static func spelledRecall(_ report: Audit.Report) -> Double {
        let unspelled = report.missed.filter { $0.key.hasPrefix("spelled") || $0.key.hasPrefix("operator") }
            .values.reduce(0) { $0 + $1.count }
        let references = report.references - unspelled
        let found = report.bases.values.reduce(0) { $0 + $1.confirmed }
        return references == 0 ? 1 : Double(found) / Double(references)
    }

    static func percent(_ value: Double) -> String {
        String(format: "%.2f%%", value * 100)
    }
}
