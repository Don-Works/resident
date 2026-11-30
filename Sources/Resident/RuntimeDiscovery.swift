import Foundation

/// One process walk serves all local runtimes. Known endpoints and footprints are sampled every tick.
final class RuntimeDiscovery {
    struct Snapshot {
        var omlx: [Int: pid_t] = [:]
        var llama: [Int: pid_t] = [:]
        var unmanaged: [pid_t: String] = [:]
    }

    private let scan: () -> Snapshot
    private var last: (snapshot: Snapshot, at: Date)?

    init(scan: @escaping () -> Snapshot = RuntimeDiscovery.scanProcesses) { self.scan = scan }

    func current(now: Date = Date()) -> Snapshot {
        if let last, (0..<10).contains(now.timeIntervalSince(last.at)) { return last.snapshot }
        let snapshot = scan()
        last = (snapshot, now)
        return snapshot
    }

    private static func scanProcesses() -> Snapshot {
        var result = Snapshot()
        for pid in ProcessList.all() {
            guard let args = ProcessList.arguments(of: pid) else { continue }
            if OMLX.isOMLX(args) {
                for port in ProcessList.listeningPorts(of: pid) { result.omlx[port] = pid }
            } else if LlamaServer.isLlamaServer(args) {
                for port in ProcessList.listeningPorts(of: pid) { result.llama[port] = pid }
            } else if let bytes = ProcessList.footprintBytes(of: pid), bytes >= UnmanagedRuntime.footprintFloor,
                      let name = UnmanagedRuntime.modelName(arguments: args) {
                result.unmanaged[pid] = name
            }
        }
        return result
    }
}
