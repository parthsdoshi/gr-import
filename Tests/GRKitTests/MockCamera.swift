import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import GRKit

/// Runs mock-camera/mock_camera.pl on a free localhost port for one test.
final class MockCamera {
    let process = Process()
    let port: Int
    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)/v1")! }
    var controlURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    init(model: String = "gr4", photos: Int = 6) throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("mock-camera/mock_camera.pl")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["perl", script.path, "--port", "0", "--model", model, "--photos", String(photos)]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        // First line: "PORT <n>"
        var line = Data()
        let h = out.fileHandleForReading
        while true {
            let b = h.readData(ofLength: 1)
            if b.isEmpty || b == Data([0x0A]) { break }
            line.append(b)
        }
        let text = String(decoding: line, as: UTF8.self)
        guard text.hasPrefix("PORT "), let p = Int(text.dropFirst(5)) else {
            process.terminate()
            throw NSError(domain: "MockCamera", code: 1, userInfo: [NSLocalizedDescriptionKey: "mock didn't start: \(text)"])
        }
        port = p
    }

    deinit {
        if process.isRunning { process.terminate() }
    }

    func configure(_ patch: [String: Any]) throws {
        _ = try request("_mock/config", method: "POST", body: JSONSerialization.data(withJSONObject: patch))
    }

    func sleep(seconds: Double) throws {
        _ = try request("_mock/sleep?seconds=\(seconds)", method: "POST")
    }

    func stats() throws -> [String: Any] {
        let d = try request("_mock/stats")
        let obj = try JSONSerialization.jsonObject(with: d) as? [String: Any]
        return obj?["stats"] as? [String: Any] ?? [:]
    }

    func effect() throws -> String? {
        let d = try request("_mock/stats")
        return (try JSONSerialization.jsonObject(with: d) as? [String: Any])?["effect"] as? String
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) throws -> Data {
        var req = URLRequest(url: URL(string: "\(controlURL.absoluteString)/\(path)")!)
        req.httpMethod = method
        req.httpBody = body
        let sem = DispatchSemaphore(value: 0)
        var result: Result<Data, Error> = .failure(NSError(domain: "MockCamera", code: 2))
        URLSession.shared.dataTask(with: req) { d, _, e in
            result = e.map { .failure($0) } ?? .success(d ?? Data())
            sem.signal()
        }.resume()
        sem.wait()
        return try result.get()
    }
}

/// Photo library stand-in: copies files to a folder and records each save.
final class FolderSink: PhotoLibrarySink, @unchecked Sendable {
    let dir: URL
    private let lock = NSLock()
    private(set) var saves: [ShotFiles] = []
    var failNext = 0

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func save(_ shot: ShotFiles) async throws -> String {
        lock.lock()
        if failNext > 0 { failNext -= 1; lock.unlock(); throw NSError(domain: "Photos", code: 3) }
        saves.append(shot)
        lock.unlock()
        for url in [shot.jpeg, shot.raw, shot.movie].compactMap({ $0 }) {
            let dest = dir.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: url, to: dest)
        }
        return "asset:\(shot.shotID)"
    }

    var savedShotIDs: [String] { lock.lock(); defer { lock.unlock() }; return saves.map(\.shotID) }
}

func tempDir(_ name: String = "t") -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

/// Mirror of the mock's deterministic file content, to verify downloads byte-for-byte.
func expectedBytes(dir: String, name: String, size: Int) -> Data {
    let magic: [UInt8] = name.hasSuffix("DNG") ? [0x49, 0x49, 0x2A, 0x00] : [0xFF, 0xD8, 0xFF, 0xE1]
    let seed = "\(dir)/\(name)/".unicodeScalars.map { UInt8((Int($0.value) * 7 + 3) % 256) }
    var out = Data(magic)
    while out.count < size { out.append(contentsOf: seed) }
    return out.prefix(size)
}
