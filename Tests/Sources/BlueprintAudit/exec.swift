import Foundation
import TestFlows

@main
struct BlueprintAuditMain {
    static func main() async {
        await TestFlowCLI.run(
            suite: BlueprintAuditSuite.self
        )
    }
}

enum BlueprintAuditSuite: TestFlowRegistry {
    static let title = "Blueprint audit (SourceKit)"

    static let flows: [TestFlow] = AuditFlows.flows
}
