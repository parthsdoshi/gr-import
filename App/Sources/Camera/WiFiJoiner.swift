import Foundation
import GRKit
import NetworkExtension

/// Joins the camera's access point with NEHotspotConfiguration.
///
/// `joinOnce = false` so the phone stays on the camera's network while the app is in the
/// background (jeph/gr-photo research/protocol/connection-lifecycle.md, "iOS"). The camera's AP
/// shows up about 16 s after the Bluetooth WLAN-on write, so a join is retried for up to a minute.
enum WiFiJoiner {
    enum JoinError: LocalizedError {
        case denied, failed(String)
        var errorDescription: String? {
            switch self {
            case .denied: return "You declined joining the camera's Wi-Fi."
            case .failed(let m): return "Couldn't join the camera's Wi-Fi: \(m)"
            }
        }
    }

    static func join(ssid: String, passphrase: String, timeout: TimeInterval = 60) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var last = "timed out"
        while Date() < deadline {
            let cfg = passphrase.isEmpty
                ? NEHotspotConfiguration(ssid: ssid)
                : NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
            cfg.joinOnce = false
            do {
                try await NEHotspotConfigurationManager.shared.apply(cfg)
                return
            } catch {
                let ns = error as NSError
                if ns.domain == NEHotspotConfigurationErrorDomain {
                    switch NEHotspotConfigurationError(rawValue: ns.code) {
                    case .alreadyAssociated?: return
                    case .userDenied?: throw JoinError.denied
                    case .applicationIsNotInForeground?:
                        // iOS only applies configurations for an app on screen (an engine
                        // reconnect in the background); retrying for a minute can't help. The
                        // saved configuration (joinOnce = false) still lets iOS rejoin by itself.
                        throw JoinError.failed(ns.localizedDescription)
                    default: break
                    }
                }
                last = ns.localizedDescription
            }
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
        throw JoinError.failed(last)
    }

    static func leave(ssid: String) {
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }
}

/// GRKit's `CameraLink` for the app: Bluetooth wake → Wi-Fi on → join → wait for the camera to
/// answer. The engine calls it whenever downloads lose the camera (it fell asleep, or the phone
/// left its Wi-Fi), and resumes the queue when it returns true.
final class BluetoothWiFiLink: CameraLink, @unchecked Sendable {
    weak var model: AppModel?

    init(model: AppModel) { self.model = model }

    func reconnect() async -> Bool {
        guard let model else { return false }
        return await model.reconnectForEngine()
    }
}
