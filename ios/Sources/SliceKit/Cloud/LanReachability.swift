import Foundation
import Network

/// Whether the phone can reach the selected Wi-Fi printer right now (Android `LanReachability`).
///
/// It tries the printer itself instead of asking whether the phone is on Wi-Fi: over a VPN the
/// printer answers from anywhere, and on somebody else's Wi-Fi it does not. The print monitors
/// cannot tell either, some of them keep their last values when the connection is gone.
enum LanReachability {
    static let checkSeconds: Double = 15
    static let recheckSeconds: Double = 2
    static let checkWhileAwaySeconds: Double = 5
    static let connectTimeout: Double = 4
    /// How often to look for the printer at another address.
    static let searchSeconds: Double = 60

    /// One missed answer is a hiccup, two in a row are not.
    static let misses = 2

    static func wait(afterMisses count: Int) -> Double {
        if count == 0 { return checkSeconds }
        return count < misses ? recheckSeconds : checkWhileAwaySeconds
    }

    /// The port the app needs on this printer. A saved 80 stands for the protocol's own port, except
    /// where the app really uses 80. The CC2 is asked there too, not on its MQTT broker with few places.
    static func port(of printer: ConnectedPrinter) -> Int {
        if printer.lanProtocol == .cc2Mqtt, printer.port == 1883 { return 80 }
        guard printer.port == 80 || !(1...65535).contains(printer.port) else { return printer.port }
        switch printer.lanProtocol {
        case .cc1Sdcp: return CC1LanMonitor.wsPort
        case .flashforge: return 8898
        case .crealityWs: return 9999
        case .bambuLan: return 8883
        case .anycubicLan: return 18910
        case .cc2Mqtt, .moonraker, .octoprint, .prusalink: return 80
        }
    }

    /// Opens a connection and closes it again, nothing is sent.
    static func canConnect(host: String, port: Int, timeout: Double = connectTimeout) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let (answers, answer) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let queue = DispatchQueue(label: "slicepilot.lan.reachability")
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                answer.yield(true)
            // Waiting: refused, or there is no way to this address from the network the phone is on.
            case .waiting, .failed, .cancelled:
                answer.yield(false)
            default:
                break
            }
        }
        queue.asyncAfter(deadline: .now() + timeout) { answer.yield(false) }
        conn.start(queue: queue)
        defer { conn.cancel() }
        for await reached in answers { return reached }
        return false
    }
}
