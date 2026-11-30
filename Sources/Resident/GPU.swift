import Foundation
import IOKit

/// GPU utilisation and resident GPU memory, read from the accelerator's own
/// `PerformanceStatistics` dictionary in the IO registry. This needs no privileges,
/// unlike `powermetrics`, and costs about a millisecond.
enum GPU {
    struct Snapshot {
        /// Fraction of the time the device was busy since the driver last sampled.
        var deviceUtilisation: Double
        var rendererUtilisation: Double
        /// Bytes the GPU driver currently has allocated. On a unified-memory Mac this
        /// is where model weights and the KV cache live, so it is the figure that tracks
        /// loaded models. It drifts down as buffers are released; it is not a high-water
        /// mark.
        var allocatedMemory: Int
        /// Bytes mapped for work at the instant of sampling. This collapses to a
        /// gigabyte or two between requests and climbs towards `allocatedMemory` during
        /// generation, so it measures activity, not residency.
        var inUseMemory: Int
        /// The driver reset the GPU. During inference this means a hung kernel.
        var recoveryCount: Int
    }

    static func read() -> Snapshot? {
        let matching = IOServiceMatching("AGXAccelerator")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = statistics(of: service) else { continue }
            return Snapshot(
                deviceUtilisation: percent(stats["Device Utilization %"]),
                rendererUtilisation: percent(stats["Renderer Utilization %"]),
                allocatedMemory: integer(stats["Alloc system memory"]),
                inUseMemory: integer(stats["In use system memory"]),
                recoveryCount: integer(stats["recoveryCount"])
            )
        }
        return nil
    }

    /// Metal clients publish cumulative nanoseconds. A shared server has one process reading.
    static func processTimes(for pids: Set<pid_t>) -> [pid_t: [UInt64: UInt64]] {
        guard !pids.isEmpty else { return [:] }
        let gpu = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard gpu != 0 else { return [:] }
        defer { IOObjectRelease(gpu) }

        var clients: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(gpu, kIOServicePlane, &clients) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(clients) }
        var times: [pid_t: [UInt64: UInt64]] = [:]
        while case let client = IOIteratorNext(clients), client != 0 {
            defer { IOObjectRelease(client) }
            guard IOObjectConformsTo(client, "AGXDeviceUserClient") != 0,
                  let creator = property("IOUserClientCreator", of: client) as? String,
                  creator.hasPrefix("pid "), let comma = creator.firstIndex(of: ","),
                  let pid = pid_t(creator[creator.index(creator.startIndex, offsetBy: 4)..<comma]),
                  pids.contains(pid),
                  let usage = property("AppUsage", of: client) as? [[String: Any]] else { continue }
            let counters = usage.filter { $0["API"] as? String == "Metal" }
                .compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.uint64Value }
            var id: UInt64 = 0
            if !counters.isEmpty, IORegistryEntryGetRegistryEntryID(client, &id) == KERN_SUCCESS {
                times[pid, default: [:]][id] = counters.reduce(0, +)
            }
        }
        return times
    }

    struct ProcessUsage {
        private var previous: [pid_t: [UInt64: UInt64]] = [:]
        private var sampledAt: TimeInterval?

        mutating func update(_ times: [pid_t: [UInt64: UInt64]], at now: TimeInterval) -> [pid_t: Double] {
            defer {
                previous = times
                sampledAt = now
            }
            guard let sampledAt, now > sampledAt else { return [:] }
            var result: [pid_t: Double] = [:]
            for (pid, clients) in times {
                guard let before = previous[pid], before.keys == clients.keys,
                      clients.allSatisfy({ $0.value >= before[$0.key, default: 0] }) else { continue }
                let nanos = clients.reduce(0.0) { $0 + Double($1.value - before[$1.key, default: 0]) }
                result[pid] = nanos / (1_000_000_000 * (now - sampledAt))
            }
            return result
        }
    }

    private static func property(_ key: String, of service: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func statistics(of service: io_registry_entry_t) -> [String: Any]? {
        property("PerformanceStatistics", of: service) as? [String: Any]
    }

    private static func percent(_ value: Any?) -> Double {
        guard let number = value as? NSNumber else { return 0 }
        return min(max(number.doubleValue / 100, 0), 1)
    }

    private static func integer(_ value: Any?) -> Int {
        (value as? NSNumber)?.intValue ?? 0
    }
}
