import Foundation

/// oMLX reports loaded models individually, but its public activity count is server-wide.
/// Every running oMLX server is read, not only the default port: a second instance (a
/// benchmark, a scratch server) holds memory just the same.
final class OMLX: ModelRuntime {
    let name = "oMLX"
    private let ports: [Int]
    private let discovery: RuntimeDiscovery
    private var retryActivityAfter: [Int: Date] = [:]

    init(ports: [Int] = [8001], discovery: RuntimeDiscovery) {
        self.ports = ports
        self.discovery = discovery
    }

    /// oMLX renames its process `omlx-server`; launched another way it still says `omlx serve`.
    static func isOMLX(_ arguments: [String]) -> Bool {
        if arguments.first.map({ ($0 as NSString).lastPathComponent == "omlx-server" }) == true {
            return true
        }
        return zip(arguments, arguments.dropFirst()).contains {
            ($0.0 as NSString).lastPathComponent == "omlx" && $0.1 == "serve"
        }
    }

    func loadedModels(detailed: Bool) -> [LoadedModel]? {
        let owners = discovery.current().omlx
        let endpoints = liveStatuses(ports: Set(ports).union(owners.keys))
        guard !endpoints.isEmpty else { return nil }
        return endpoints.flatMap { port, status -> [LoadedModel] in
            guard let models = Probe.json("http://127.0.0.1:\(port)/v1/models/status", timeout: 0.4)
                    as? [String: Any] else { return [] }
            let busy = (status["active_requests"] as? Int ?? 0) > 0 || (status["waiting_requests"] as? Int ?? 0) > 0
            let hasMultiple = (status["loaded_models"] as? [String])?.count != 1
            let detail = busy && hasMultiple ? modelActivity(port: port) : nil
            return Self.parse(status: status, models: models, runtime: "\(name):\(port)", activity: detail, pid: owners[port])
        }
    }

    private func modelActivity(port: Int) -> [String: Any]? {
        let now = Date()
        if let retry = retryActivityAfter[port], now < retry { return nil }
        let response = Probe.json("http://127.0.0.1:\(port)/admin/api/activity", timeout: 0.4) as? [String: Any]
        let detail = response?["active_models"] as? [String: Any]
        // Older servers and protected dashboards may never offer this reading.
        if detail == nil { retryActivityAfter[port] = now.addingTimeInterval(300) }
        return detail
    }

    private func liveStatuses(ports: Set<Int>) -> [(port: Int, status: [String: Any])] {
        return ports.sorted().compactMap { port in
            guard let status = Probe.json("http://127.0.0.1:\(port)/api/status", timeout: 0.4)
                    as? [String: Any],
                  status["models_loaded"] != nil, status["active_requests"] != nil else { return nil }
            return (port, status)
        }
    }

    static func parse(status: [String: Any], models: [String: Any], runtime: String,
                      activity: [String: Any]? = nil, pid: pid_t? = nil) -> [LoadedModel] {
        guard let rows = models["models"] as? [[String: Any]] else { return [] }
        let active = status["active_requests"] as? Int
        let waiting = status["waiting_requests"] as? Int ?? 0
        let details = activity?["models"] as? [[String: Any]] ?? []
        let residentIDs = Set(rows.compactMap { row in
            row["loaded"] as? Bool == true && row["is_loading"] as? Bool != true ? row["id"] as? String : nil
        })
        let measuredIDs = Set(details.compactMap { row -> String? in
            guard let running = row["active_requests"] as? Int, running >= 0,
                  let queued = row["waiting_requests"] as? Int, queued >= 0 else { return nil }
            return row["id"] as? String
        })
        // These snapshots are separate HTTP reads. Fall back if requests crossed a sample boundary.
        let consistent = residentIDs.isSubset(of: measuredIDs) && active != nil
            && activity?["total_active_requests"] as? Int == active
            && (activity?["total_waiting_requests"] as? Int ?? 0) == waiting
        let soleResident = (status["loaded_models"] as? [String]).flatMap { ids in
            ids.count == 1 && residentIDs == Set(ids) ? ids[0] : nil
        }
        return rows.compactMap { row in
            let loading = row["is_loading"] as? Bool == true
            guard row["loaded"] as? Bool == true || loading,
                  let id = row["id"] as? String else { return nil }
            let actual = row["actual_size"] as? Int
            let detail = consistent ? details.first { $0["id"] as? String == id } : nil
            let running = detail?["active_requests"] as? Int ?? (id == soleResident ? active : nil)
            let queued = detail?["waiting_requests"] as? Int ?? (id == soleResident ? waiting : nil)
            let state: LoadedModel.Activity
            if loading { state = .loading }
            else if let running, running > 0 { state = .generating }
            else if let queued, queued > 0 { state = .queued }
            else if (running == 0 && queued == 0) || (active == 0 && waiting == 0) { state = .idle }
            else { state = .loaded }
            return LoadedModel(runtime: runtime, identifier: id,
                displayName: row["model_alias"] as? String ?? id,
                sizeBytes: actual ?? row["estimated_size"] as? Int ?? 0,
                quantisation: nil, parameters: nil, architecture: row["config_model_type"] as? String,
                kind: row["model_type"] as? String,
                contextLength: row["max_context_window"] as? Int,
                maxContextLength: row["model_context_length"] as? Int,
                activity: state, timeToLive: nil, pid: pid,
                sizeIsApproximate: true, inFlight: running ?? 0,
                runtimeInFlight: consistent || id == soleResident ? nil : active, lastAccess: row["last_access"] as? Double)
        }
    }

    func unload(_ model: LoadedModel) -> String? {
        "release this model through oMLX; Resident only reads its status"
    }
}
