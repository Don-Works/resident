import Foundation
import LocalAuthentication
import Security
import os

/// oMLX reports loaded models individually, but its public activity count is server-wide.
/// Every running oMLX server is read, not only the default port: a second instance (a
/// benchmark, a scratch server) holds memory just the same.
final class OMLX: ModelRuntime {
    let name = "oMLX"
    private let ports: [Int]
    private let discovery: RuntimeDiscovery
    private var retryActivityAfter: [Int: (date: Date, authenticated: Bool)] = [:]
    private var protectedStatusPorts: Set<Int> = []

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
        return endpoints.flatMap { port, status, key -> [LoadedModel] in
            guard let models = statusJSON(port: port, path: "/v1/models/status", key: key) else { return [] }
            let busy = (status["active_requests"] as? Int ?? 0) > 0 || (status["waiting_requests"] as? Int ?? 0) > 0
            let hasMultiple = (status["loaded_models"] as? [String])?.count != 1
            let detail = busy && hasMultiple ? modelActivity(port: port, key: key) : nil
            return Self.parse(status: status, models: models, runtime: "\(name):\(port)",
                              activity: detail, pid: owners[port], adminAvailable: key != nil)
        }
    }

    private func modelActivity(port: Int, key: String?) -> [String: Any]? {
        let now = Date()
        if let retry = retryActivityAfter[port], retry.authenticated == (key != nil), now < retry.date { return nil }
        let response = Self.send(Self.adminRequest(port: port, key: key))?.json
        let detail = response?["active_models"] as? [String: Any]
        // Older servers and protected dashboards may never offer this reading.
        if detail == nil { retryActivityAfter[port] = (now.addingTimeInterval(300), key != nil) }
        return detail
    }

    private func liveStatuses(ports: Set<Int>) -> [(port: Int, status: [String: Any], key: String?)] {
        return ports.sorted().compactMap { port in
            let key = Self.adminKey(port: port)
            guard let status = statusJSON(port: port, path: "/api/status", key: key),
                  status["models_loaded"] != nil, status["active_requests"] != nil else { return nil }
            return (port, status, key)
        }
    }

    private func statusJSON(port: Int, path: String, key: String?) -> [String: Any]? {
        if let key, protectedStatusPorts.contains(port) {
            if let status = Self.send(Self.request(port: port, path: path, key: key))?.json { return status }
            protectedStatusPorts.remove(port)
        } else {
            if let status = Probe.json("http://127.0.0.1:\(port)\(path)", timeout: 0.4) as? [String: Any] {
                return status
            }
            guard let key, let status = Self.send(Self.request(port: port, path: path, key: key))?.json else { return nil }
            protectedStatusPorts.insert(port)
            return status
        }
        return Probe.json("http://127.0.0.1:\(port)\(path)", timeout: 0.4) as? [String: Any]
    }

    static func parse(status: [String: Any], models: [String: Any], runtime: String,
                      activity: [String: Any]? = nil, pid: pid_t? = nil,
                      adminAvailable: Bool = false) -> [LoadedModel] {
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
                runtimeInFlight: consistent || id == soleResident ? nil : active,
                lastAccess: row["last_access"] as? Double, isPinned: row["pinned"] as? Bool,
                omlxAdminAvailable: adminAvailable ? true : nil)
        }
    }

    func unload(_ model: LoadedModel) -> String? {
        guard model.isOMLX, let port = Int(model.runtime.dropFirst("oMLX:".count)),
              (1...65535).contains(port) else { return "oMLX port is unavailable" }
        guard let key = Self.adminKey(port: port) else {
            return "Resident only reads this server's status without a Keychain API key (resident / omlx:\(port))"
        }
        let request = Self.adminRequest(port: port, key: key, unload: model.identifier)
        return Self.unloadMessage(status: Self.send(request)?.status)
    }

    static func unloadMessage(status: Int?) -> String? {
        guard let status else { return "oMLX did not confirm the unload" }
        switch status {
        case 200: return nil
        case 202: return "oMLX queued the unload (HTTP 202). Memory release is pending"
        case 400: return "oMLX reports the model is not loaded (HTTP 400)"
        case 401, 403: return "oMLX denied admin access (HTTP \(status))"
        case 404: return "oMLX could not find the model or unload endpoint (HTTP 404)"
        case 409: return "oMLX reports the model is still loading (HTTP 409)"
        case 503: return "oMLX is unavailable for unload (HTTP 503)"
        default: return "oMLX did not confirm the unload (HTTP \(status))"
        }
    }

    static func adminRequest(port: Int, key: String?, unload id: String? = nil) -> URLRequest {
        var path = "/admin/api/activity"
        if let id {
            let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            let encodedID = id.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
            path = "/admin/api/models/\(encodedID)/unload"
        }
        return request(port: port, path: path, key: key, method: id == nil ? "GET" : "POST",
                       timeout: id == nil ? 0.4 : 5)
    }

    private static func request(port: Int, path: String, key: String?, method: String = "GET",
                                timeout: TimeInterval = 0.4) -> URLRequest {
        let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private static func adminKey(port: Int) -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "resident",
            kSecAttrAccount as String: "omlx:\(port)",
            kSecReturnData as String: true,
            kSecUseAuthenticationContext as String: context
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8),
              !key.isEmpty, key.rangeOfCharacter(from: .newlines) == nil else { return nil }
        return key
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private struct AdminReply {
        let status: Int
        let body: Data

        var json: [String: Any]? {
            guard status == 200 else { return nil }
            return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        }
    }

    private static let adminSession = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

    private static func send(_ request: URLRequest) -> AdminReply? {
        let result = OSAllocatedUnfairLock<AdminReply?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        let task = adminSession.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                result.withLock { $0 = AdminReply(status: http.statusCode, body: data ?? Data()) }
            }
            done.signal()
        }
        task.resume()
        guard done.wait(timeout: .now() + request.timeoutInterval + 0.5) == .success else {
            task.cancel()
            return nil
        }
        return result.withLock { $0 }
    }
}
