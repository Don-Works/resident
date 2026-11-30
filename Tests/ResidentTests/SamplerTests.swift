import XCTest
@testable import Resident

final class SamplerTests: XCTestCase {
    private final class Runtime: ModelRuntime {
        let name = "test"
        var readStarted: Double = 0
        func loadedModels(detailed: Bool) -> [LoadedModel]? {
            readStarted = Date().timeIntervalSince1970
            return []
        }
        func unload(_ model: LoadedModel) -> String? { nil }
    }

    func testFreshnessIncludesTimeSpentCollectingTheSample() {
        let runtime = Runtime()
        let sample = Sampler(runtimes: [runtime]).take()
        XCTAssertLessThanOrEqual(sample.ts, runtime.readStarted)
    }

    func testProcessGPURequiresTwoComparableSamples() {
        var history = GPU.ProcessUsage()
        let first: [pid_t: [UInt64: UInt64]] = [42: [7: 100_000_000]]
        XCTAssertTrue(history.update(first, at: 1).isEmpty)
        XCTAssertEqual(history.update([42: [7: 600_000_000]], at: 2)[42], 0.5)
        XCTAssertNil(history.update([42: [8: 800_000_000]], at: 3)[42])
        XCTAssertNil(history.update([42: [8: 10]], at: 4)[42])
        XCTAssertEqual(history.update([42: [8: 10]], at: 5)[42], 0)
        XCTAssertTrue(history.update([:], at: 6).isEmpty)
    }
}
