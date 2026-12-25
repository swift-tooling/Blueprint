import TestFlows

@main
struct BlueprintTestFlowsMain {
    static func main() async {
        await TestFlowCLI.run(BlueprintTestSuite.suite)
    }
}

enum BlueprintTestSuite {
    static var suite: TestSuite { TestSuite("blueprint", title: "Blueprint", tests: flows) }

    static let flows: [Test] = SampleWorldFlows.flows + ConstructFlows.flows + QueryFlows.flows + ProjectionFlows.flows + ExplorationFlows.flows + WorkspaceFlows.flows
}
