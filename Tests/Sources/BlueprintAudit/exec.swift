import Foundation
import TestFlows

@main
struct BlueprintAuditMain {
    static func main() async {
        await TestFlowCLI.run(BlueprintAuditSuite.suite)
    }
}

enum BlueprintAuditSuite {
    static var suite: TestSuite { TestSuite("blueprint-audit", title: "Blueprint audit (SourceKit)", tests: flows) }

    static let flows: [Test] = AuditFlows.flows
}
