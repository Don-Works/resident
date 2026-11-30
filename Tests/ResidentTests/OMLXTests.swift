import XCTest
@testable import Resident

final class OMLXTests: XCTestCase {
    private let rows: [String: Any] = ["models": [
        ["id": "Qwen2B", "model_alias": "admin", "loaded": true, "actual_size": 100,
         "model_type": "llm", "last_access": 1000.0, "max_context_window": 16384],
        ["id": "Qwen35B", "model_alias": "dev", "loaded": true, "actual_size": 900,
         "model_type": "llm"],
        ["id": "flint", "loaded": false, "is_loading": true, "estimated_size": 500],
        ["id": "unloaded", "loaded": false, "estimated_size": 1000]
    ]]

    func testOnlyLoadedOrLoadingModelsAreResidentAndSizesAreNotDuplicated() {
        let models = OMLX.parse(status: ["active_requests": 0], models: rows, runtime: "oMLX:8001")
        XCTAssertEqual(models.map(\.identifier), ["Qwen2B", "Qwen35B", "flint"])
        XCTAssertEqual(models.totalBytes, 1500)
        XCTAssertEqual(models[0].displayName, "admin")
        XCTAssertEqual(models[0].menuName, "Qwen2B (admin)")
        XCTAssertEqual(models[0].contextLength, 16384)
        XCTAssertEqual(models[2].activity, .loading)
        XCTAssertEqual(models.idleModels.map(\.identifier), ["Qwen2B", "Qwen35B"])
    }

    func testAggregateActivityNeverPretendsToIdentifyTheGeneratingModel() {
        let models = OMLX.parse(status: ["active_requests": 2], models: rows, runtime: "oMLX:8001")
        XCTAssertEqual(models[0].activity, .loaded)
        XCTAssertEqual(models[1].activity, .loaded)
        XCTAssertEqual(models[0].runtimeInFlight, 2)
        XCTAssertTrue(models.idleModels.isEmpty)
        XCTAssertTrue(models.allSatisfy { $0.currentTokensPerSecond == nil })
    }

    func testBusyRowsShowLastAccessOrResidencyWhenActivityIsOnlyServerWide() {
        let models = OMLX.parse(status: ["active_requests": 1], models: rows, runtime: "oMLX:8001")
        XCTAssertEqual(models[0].activityLabel(at: 1005), "used 5s ago")
        XCTAssertEqual(models[1].activityLabel(at: 1005), "loaded")
        XCTAssertEqual(models[2].activityLabel(at: 1005), "loading")
        XCTAssertTrue(models.idleModels.isEmpty)
    }

    func testDashboardActivityAttributesRequestsByModelID() {
        let activity: [String: Any] = ["total_active_requests": 2, "models": [
            ["id": "Qwen35B", "active_requests": 2, "waiting_requests": 0],
            ["id": "Qwen2B", "active_requests": 0, "waiting_requests": 0]
        ]]
        let models = OMLX.parse(status: ["active_requests": 2], models: rows, runtime: "oMLX:8001",
                                activity: activity)
        XCTAssertEqual(models.map(\.activity), [.idle, .generating, .loading])
        XCTAssertEqual(models[1].inFlight, 2)
        XCTAssertNil(models[1].runtimeInFlight)
    }

    func testIncompleteDetailPreservesServerCountAndKeepsAllCandidatesOutOfIdle() {
        let activity: [String: Any] = ["total_active_requests": 2, "models": [
            ["id": "Qwen2B", "active_requests": 0, "waiting_requests": 0]
        ]]
        let models = OMLX.parse(status: ["active_requests": 2], models: rows, runtime: "oMLX:8001",
                                activity: activity)
        XCTAssertTrue(models.idleModels.isEmpty)
        XCTAssertEqual(models[0].runtimeInFlight, 2)
    }

    func testQueuedModelIsNotIdle() {
        let activity: [String: Any] = ["total_active_requests": 0, "total_waiting_requests": 1, "models": [
            ["id": "Qwen2B", "active_requests": 0, "waiting_requests": 1],
            ["id": "Qwen35B", "active_requests": 0, "waiting_requests": 0]
        ]]
        let status = ["active_requests": 0, "waiting_requests": 1]
        let models = OMLX.parse(status: status, models: rows, runtime: "oMLX:8001", activity: activity)
        XCTAssertEqual(models[0].activity, .queued)
        XCTAssertEqual(models.idleModels.map(\.identifier), ["Qwen35B"])
        XCTAssertTrue(OMLX.parse(status: status, models: rows, runtime: "oMLX:8001").idleModels.isEmpty)
    }

    func testOnlyResidentModelGetsServerActivityWhenBothEndpointsIdentifyIt() {
        let inventory: [String: Any] = ["models": [["id": "only", "loaded": true]]]
        let status: [String: Any] = ["active_requests": 2, "loaded_models": ["only"]]
        let model = OMLX.parse(status: status, models: inventory, runtime: "oMLX:8001")[0]
        XCTAssertEqual(model.activity, .generating)
        XCTAssertEqual(model.inFlight, 2)
        XCTAssertNil(model.runtimeInFlight)
        XCTAssertFalse(model.supportsRelease)
    }

    func testMissingActivityNeverBecomesIdle() {
        let models = OMLX.parse(status: [:], models: rows, runtime: "oMLX:8001")
        XCTAssertTrue(models.idleModels.isEmpty)
    }

    func testRenamedAndPlainOMLXProcessesAreDiscoveredButClientsAreNot() {
        XCTAssertTrue(OMLX.isOMLX(["omlx-server"]))
        XCTAssertTrue(OMLX.isOMLX(["/venv/bin/omlx", "serve", "--port", "8011"]))
        XCTAssertFalse(OMLX.isOMLX(["/bin/zsh", "-c", "omlx serve"]))
        XCTAssertFalse(OMLX.isOMLX(["curl", "http://127.0.0.1:8001/api/status"]))
    }
}
