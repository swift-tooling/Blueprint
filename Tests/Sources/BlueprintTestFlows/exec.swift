import TestFlows

@main
struct BlueprintTestFlowsMain {
    static func main() async {
        await TestFlowCLI.run(
            suite: BlueprintTestSuite.self
        )
    }
}

enum BlueprintTestSuite: TestFlowRegistry {
    static let title = "Blueprint"

    static let flows: [TestFlow] = SampleWorldFlows.flows + ConstructFlows.flows + QueryFlows.flows + ProjectionFlows.flows + ExplorationFlows.flows + WorkspaceFlows.flows
}
