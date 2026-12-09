import XCTest
@testable import Resident

final class OMLXTests: XCTestCase {
    func testAdminRequestsUseTheOwningPortAndEncodeTheModelID() {
        let activity = OMLX.adminRequest(port: 8011, key: "test-key")
        XCTAssertEqual(activity.url?.absoluteString, "http://127.0.0.1:8011/admin/api/activity")
        XCTAssertEqual(activity.httpMethod, "GET")
        XCTAssertEqual(activity.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertNil(OMLX.adminRequest(port: 8011, key: nil).value(forHTTPHeaderField: "Authorization"))

        let unload = OMLX.adminRequest(port: 8012, key: "second-key", unload: "Qwen v2#8%?")
        XCTAssertEqual(unload.url?.absoluteString, "http://127.0.0.1:8012/admin/api/models/Qwen%20v2%238%25%3F/unload")
        XCTAssertEqual(unload.httpMethod, "POST")
        XCTAssertEqual(unload.value(forHTTPHeaderField: "Authorization"), "Bearer second-key")
    }

    func testOnlyHTTP200ConfirmsAnUnload() {
        XCTAssertNil(OMLX.unloadMessage(status: 200))
        XCTAssertTrue(OMLX.unloadMessage(status: 202)?.contains("queued") == true)
        XCTAssertTrue(OMLX.unloadMessage(status: 409)?.contains("still loading") == true)
        for status in [202, 204, 302, 400, 401, 403, 404, 409, 503] {
            XCTAssertTrue(OMLX.unloadMessage(status: status)?.contains("HTTP \(status)") == true)
        }
        XCTAssertNotNil(OMLX.unloadMessage(status: nil))
    }

    func testBulkIdleReleaseSkipsOMLXAndPreservesOtherRuntimes() {
        let inventory: [String: Any] = ["models": [
            ["id": "idle", "loaded": true, "pinned": false],
            ["id": "pinned", "loaded": true, "pinned": true],
            ["id": "busy", "loaded": true, "pinned": false],
            ["id": "queued", "loaded": true, "pinned": false]
        ]]
        let activity: [String: Any] = ["total_active_requests": 1, "total_waiting_requests": 1, "models": [
            ["id": "idle", "active_requests": 0, "waiting_requests": 0],
            ["id": "pinned", "active_requests": 0, "waiting_requests": 0],
            ["id": "busy", "active_requests": 1, "waiting_requests": 0],
            ["id": "queued", "active_requests": 0, "waiting_requests": 1]
        ]]
        let models = OMLX.parse(status: ["active_requests": 1, "waiting_requests": 1], models: inventory,
                                runtime: "oMLX:8011", activity: activity, adminAvailable: true)
        XCTAssertEqual(models.map(\.activity), [.idle, .idle, .generating, .queued])
        XCTAssertEqual(models.filter { $0.isPinned == true }.map(\.identifier), ["pinned"])
        XCTAssertTrue(models.allSatisfy(\.supportsRelease))
        XCTAssertTrue(models.filter(\.supportsIdleRelease).isEmpty)

        for runtime in ["Ollama", "LM Studio", "llama.cpp:8002"] {
            var model = models[0]
            model.omlxAdminAvailable = nil
            model.runtime = runtime
            XCTAssertEqual(model.supportsIdleRelease, runtime != "llama.cpp:8002")
            model.activity = .generating
            XCTAssertFalse(model.supportsIdleRelease)
        }
    }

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
