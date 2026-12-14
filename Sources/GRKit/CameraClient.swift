import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum CameraError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Couldn't reach the camera (off, asleep, Wi-Fi dropped). Retry after reconnecting.
    case unreachable(String)
    case http(status: Int, body: String)
    /// The camera answered with `errCode` ≠ 200 in its JSON.
    case camera(code: Int, message: String)
    case badResponse(String)
    /// This camera/firmware doesn't accept delete over Wi-Fi.
    case deleteUnsupported
    case cancelled

    public var isConnectivity: Bool {
        if case .unreachable = self { return true }
        return false
    }

    public var description: String {
        switch self {
        case .unreachable(let m): return "Camera not reachable (\(m))"
        case .http(let s, let b): return "HTTP \(s)\(b.isEmpty ? "" : ": \(b.prefix(120))")"
        case .camera(let c, let m): return "Camera error \(c): \(m)"
        case .badResponse(let m): return "Unexpected response: \(m)"
        case .deleteUnsupported: return "The GR IV doesn't let any app delete photos. When the card is fully imported, format it on the camera."
        case .cancelled: return "Cancelled"
        }
    }

    static func from(_ error: Error) -> CameraError {
        if let c = error as? CameraError { return c }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return .cancelled }
        return .unreachable(ns.localizedDescription)
    }
}

public enum PreviewSize: String, Sendable {
    /// ~160 px, used for the grid.
    case thumb
    /// Screen-sized JPEG, used for exposure analysis and the detail view.
    case view
    /// 1920 px (GR III naming).
    case xs
}

/// Client for the GR III / GR IV Wi-Fi HTTP API at `http://192.168.0.1/v1`.
/// Reverse-engineered by the community; see docs/CAMERA_API.md.
public final class CameraClient: @unchecked Sendable {
    public static let defaultBaseURL = URL(string: "http://192.168.0.1/v1")!

    public let baseURL: URL
    public let session: URLSession
    /// Query parameter that selects a storage. Community notes disagree
    /// (`storage` vs `storageId`); we try `storage` and fall back on a 4xx.
    public private(set) var storageParam: String = "storage"
    private let lock = NSLock()

    public init(baseURL: URL = CameraClient.defaultBaseURL, configuration: URLSessionConfiguration? = nil) {
        self.baseURL = baseURL
        let cfg = configuration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 10
            c.timeoutIntervalForResource = 60 * 60
            c.httpMaximumConnectionsPerHost = 4
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            #if os(iOS)
            // The camera's network has no internet; don't wait for "a better path".
            c.waitsForConnectivity = false
            c.allowsCellularAccess = false
            #endif
            return c
        }()
        self.session = URLSession(configuration: cfg)
    }

    // MARK: URLs

    public func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        // No trailing slash: the camera 404s on it.
        return comps.url!
    }

    @discardableResult
    func setStorageParam(_ name: String) -> String {
        lock.lock(); defer { lock.unlock() }
        let old = storageParam
        storageParam = name
        return old
    }

    func storageQuery(_ s: StorageSlot?) -> [URLQueryItem] {
        guard let s else { return [] }
        lock.lock(); defer { lock.unlock() }
        return [URLQueryItem(name: storageParam, value: s.rawValue)]
    }

    public func fileURL(_ f: CameraFile) -> URL {
        url("photos/\(f.path)", query: storageQuery(f.storage))
    }

    public func previewURL(_ f: CameraFile, size: PreviewSize) -> URL {
        url("photos/\(f.path)", query: storageQuery(f.storage) + [URLQueryItem(name: "size", value: size.rawValue)])
    }

    // MARK: Requests

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { cont in
            let task = session.dataTask(with: request) { data, response, error in
                if let error { cont.resume(throwing: CameraError.from(error)); return }
                guard let http = response as? HTTPURLResponse else {
                    cont.resume(throwing: CameraError.badResponse("no HTTP response")); return
                }
                cont.resume(returning: (data ?? Data(), http))
            }
            task.resume()
        }
    }

    func getJSON<T: Decodable>(_ type: T.Type, _ url: URL) async throws -> T {
        let (data, http) = try await send(URLRequest(url: url))
        guard (200..<300).contains(http.statusCode) else {
            throw CameraError.http(status: http.statusCode, body: String(decoding: data.prefix(300), as: UTF8.self))
        }
        try Self.checkErrCode(data)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw CameraError.badResponse("\(T.self): \(error)")
        }
    }

    static func checkErrCode(_ data: Data) throws {
        struct Envelope: Decodable { var errCode: Int?; var errMsg: String? }
        if let e = try? JSONDecoder().decode(Envelope.self, from: data), let code = e.errCode, code != 200 {
            throw CameraError.camera(code: code, message: e.errMsg ?? "")
        }
    }

    // MARK: API

    /// `GET /v1/ping`: true when the camera answers.
    public func ping() async -> Bool {
        var req = URLRequest(url: url("ping"))
        req.timeoutInterval = 3
        guard let (_, http) = try? await send(req) else { return false }
        return http.statusCode == 200
    }

    public func props() async throws -> CameraProps {
        try await getJSON(CameraProps.self, url("props"))
    }

    /// Lists one storage (or the only one when `storage` is nil).
    public func listFiles(storage: StorageSlot? = nil) async throws -> [CameraFile] {
        do {
            return try await listFilesOnce(storage: storage)
        } catch CameraError.http(let status, _) where storage != nil && (400..<500).contains(status) {
            // Try the other parameter spelling once and remember it if it works.
            let other = storageParam == "storage" ? "storageId" : "storage"
            let previous = setStorageParam(other)
            do { return try await listFilesOnce(storage: storage) } catch {
                setStorageParam(previous)
                throw error
            }
        }
    }

    private func listFilesOnce(storage: StorageSlot?) async throws -> [CameraFile] {
        let r = try await getJSON(PhotoListResponse.self, url("photos", query: storageQuery(storage)))
        var out: [CameraFile] = []
        for d in r.dirs ?? [] {
            for f in d.files { out.append(CameraFile(storage: storage, dir: d.name, name: f)) }
        }
        for s in r.storages ?? [] {
            let slot = s.name.map(StorageSlot.init(rawValue:)) ?? storage
            for d in s.dirs ?? [] {
                for f in d.files { out.append(CameraFile(storage: slot, dir: d.name, name: f)) }
            }
        }
        return out
    }

    /// Lists every storage the camera reports (GR IV: internal + SD), or the only one.
    public func listAllFiles(props: CameraProps? = nil) async throws -> [CameraFile] {
        var p = props
        if p == nil { p = try? await self.props() }
        let slots = p?.storageSlots ?? []
        if slots.isEmpty { return try await listFiles(storage: nil) }
        var all: [CameraFile] = []
        for s in slots { all += try await listFiles(storage: s) }
        return all
    }

    public func info(_ f: CameraFile) async throws -> PhotoInfo {
        try await getJSON(PhotoInfo.self, url("photos/\(f.path)/info", query: storageQuery(f.storage)))
    }

    public func preview(_ f: CameraFile, size: PreviewSize) async throws -> Data {
        let (data, http) = try await send(URLRequest(url: previewURL(f, size: size)))
        guard http.statusCode == 200 else { throw CameraError.http(status: http.statusCode, body: "") }
        return data
    }

    /// Switches the camera's *current* Image Control (`effect`), e.g. "col_vivid".
    /// This is the live setting, not a Custom slot and not a USER mode. In U1–U3
    /// the camera forgets it when the dial moves unless you save the USER mode on the camera.
    @discardableResult
    public func setImageControl(_ effect: String) async throws -> Data {
        try await putForm("params/camera", ["effect": effect])
    }

    public func putForm(_ path: String, _ fields: [String: String]) async throws -> Data {
        var req = URLRequest(url: url(path))
        req.httpMethod = "PUT"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formEncode(fields).data(using: .utf8)
        let (data, http) = try await send(req)
        guard (200..<300).contains(http.statusCode) else {
            throw CameraError.http(status: http.statusCode, body: String(decoding: data.prefix(300), as: UTF8.self))
        }
        try Self.checkErrCode(data)
        return data
    }

    static func formEncode(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.sorted { $0.key < $1.key }.map { k, v in
            "\(k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&")
    }

    /// Deletes one file over Wi-Fi. GR III 2.20 and GR IV 1.20 firmware register photo routes for GET
    /// only, so today this always ends in `.deleteUnsupported` (404/405/501). It stays so a future
    /// firmware that adds a delete works without an app change.
    /// The app only calls it after the file is verified in Photos and the user confirmed.
    public func delete(_ f: CameraFile) async throws {
        var req = URLRequest(url: fileURL(f))
        req.httpMethod = "DELETE"
        let (data, http) = try await send(req)
        switch http.statusCode {
        case 200..<300:
            try Self.checkErrCode(data)
        case 404, 405, 501:
            throw CameraError.deleteUnsupported
        default:
            throw CameraError.http(status: http.statusCode, body: String(decoding: data.prefix(300), as: UTF8.self))
        }
    }

    /// Turns the camera's Wi-Fi off (it goes back to Bluetooth standby).
    public func finishWLAN() async {
        var req = URLRequest(url: url("device/wlan/finish"))
        req.httpMethod = "POST"
        _ = try? await send(req)
    }
}
