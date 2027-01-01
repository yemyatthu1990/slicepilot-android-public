//
//  LanDiscovery.swift
//
//  "Scan for printers": what the app can find by itself on the network this device is on.
//  - Elegoo CC2 / CC1: `LanPrinterClient.discoverAll`
//  - Anycubic LAN Mode: `AnycubicLan.discover`
//  - Klipper / Moonraker / COSMOS: Bonjour (`LanPrintManager.kt` `discoverMoonrakerNsd`)
//
//  An iPhone drops every UDP broadcast and multicast of an app that is not signed with Apple's
//  `com.apple.developer.networking.multicast` entitlement (the simulator lets them through), so nothing here
//  may depend on one: printers are asked address by address instead.
//

import dnssd
import Foundation
import Network

struct LanScan: Sendable {
    var printers: [DiscoveredPrinter]
    /// iOS keeps the app off the local network, so no printer could answer.
    var accessDenied: Bool
}

enum LanDiscovery {
    static func scan(timeoutSeconds: TimeInterval = 2.5) async -> LanScan {
        async let elegoo = LanPrinterClient.discoverAll()
        async let anycubic = AnycubicLan.discover(timeoutSeconds: timeoutSeconds)
        async let bonjour = browseMoonraker(timeoutSeconds: timeoutSeconds)
        let moonraker = await bonjour
        return LanScan(
            printers: await elegoo + anycubic + moonraker.printers,
            accessDenied: moonraker.accessDenied
        )
    }

    /// Where a saved printer answers now, nil when that is its saved address or it does not answer. Routers give out new
    /// addresses. Only for printers that name their serial number, and only in the network of the saved address: nobody
    /// wants their network searched because a visitor opened the app.
    static func newAddress(of printer: ConnectedPrinter) async -> String? {
        guard let ip = printer.ip, let dot = ip.lastIndex(of: "."),
              localSubnetHosts(widest: 22).contains(where: { $0.hasPrefix(ip[...dot]) })
        else { return nil }
        let found: [DiscoveredPrinter]
        switch printer.lanProtocol {
        case .cc2Mqtt, .cc1Sdcp: found = await LanPrinterClient.discoverAll(until: printer.id)
        case .anycubicLan: found = await AnycubicLan.discover()
        default: return nil
        }
        return found.first { $0.id == printer.id && $0.lanMode && $0.ip != ip }?.ip
    }

    /// Browses `_moonraker._tcp` and printer-named `_http._tcp` services (both listed in Info.plist) and confirms
    /// each with `GET /server/info`. A browser is also the one place where iOS says that the app may not use the
    /// local network: it reports ready first, then waits with `PolicyDenied`.
    private static func browseMoonraker(timeoutSeconds: TimeInterval) async -> LanScan {
        let queue = DispatchQueue(label: "slicepilot.lan.bonjour")
        let services = LockedBox<Set<NWEndpoint>>([])
        let deniedTypes = LockedBox<Set<String>>([])
        let browsers = ["_moonraker._tcp", "_http._tcp"].map { type in
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: NWParameters())
            browser.browseResultsChangedHandler = { results, _ in
                let printers = results.map(\.endpoint).filter { type == "_moonraker._tcp" || isPrinterNamed($0) }
                services.update { $0.formUnion(printers) }
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    deniedTypes.update { $0.remove(type) }
                case .waiting(.dns(let code)) where Int(code) == kDNSServiceErr_PolicyDenied:
                    deniedTypes.update { $0.insert(type) }
                default:
                    break
                }
            }
            browser.start(queue: queue)
            return browser
        }
        try? await Task.sleep(for: .seconds(timeoutSeconds))
        browsers.forEach { $0.cancel() }

        let printers = await withTaskGroup(of: DiscoveredPrinter?.self) { group in
            for service in services.get() {
                group.addTask {
                    guard case .hostPort(.ipv4(let address), let port)? = await connect(to: service, timeout: 2) else { return nil }
                    let host = address.rawValue.map(String.init).joined(separator: ".")
                    // The usual ports are left to the probe, so the printer gets the id it has when typed in by address.
                    let rawHost = [80, 7125].contains(port.rawValue) ? host : "\(host):\(port.rawValue)"
                    return try? await LanPrinterClient.probeMoonraker(rawHost: rawHost)
                }
            }
            var found: [String: DiscoveredPrinter] = [:]
            for await printer in group { if let printer { found[printer.id] = printer } }
            return Array(found.values)
        }
        return LanScan(printers: printers, accessDenied: !deniedTypes.get().isEmpty)
    }

    private static func isPrinterNamed(_ endpoint: NWEndpoint) -> Bool {
        guard case .service(let name, _, _, _) = endpoint else { return false }
        return ["cosmos", "centauri", "moonraker", "klipper", "fluidd", "mainsail"]
            .contains { name.localizedCaseInsensitiveContains($0) }
    }

    /// Opens a TCP connection and closes it again. Returns the address that answered, nil when none did in time.
    static func connect(to endpoint: NWEndpoint, timeout: TimeInterval) async -> NWEndpoint? {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let conn = NWConnection(to: endpoint, using: parameters)
        let finished = LockedBox(false)
        return await withCheckedContinuation { cont in
            let finish: @Sendable (NWEndpoint?) -> Void = { answer in
                if finished.get() { return }
                finished.set(true)
                conn.stateUpdateHandler = nil
                conn.cancel()
                cont.resume(returning: answer)
            }
            let q = DispatchQueue(label: "slicepilot.lan.connect")
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(conn.currentPath?.remoteEndpoint ?? endpoint)
                case .failed, .cancelled, .waiting: finish(nil)
                default: break
                }
            }
            conn.start(queue: q)
            q.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    /// Every other address of the networks this device is on (Wi-Fi, Ethernet, its own hotspot; private IPv4 only).
    /// Of a network larger than `/widest` only the block around the device itself: mesh routers often hand out a /22.
    static func localSubnetHosts(widest: Int = 24) -> [String] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }
        func ipv4(_ addr: UnsafeMutablePointer<sockaddr>) -> UInt32 {
            addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        }
        var hosts: [String] = []
        var seen = Set<UInt32>()
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            // Broadcast-capable leaves out loopback, cellular and VPN, whatever the interface is called.
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET), let netmask = ifa.ifa_netmask,
                  ifa.ifa_flags & UInt32(IFF_UP) != 0, ifa.ifa_flags & UInt32(IFF_BROADCAST) != 0
            else { continue }
            let ip = ipv4(addr)
            let a = ip >> 24, b = (ip >> 16) & 0xFF
            guard a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) else { continue }
            let mask = max(ipv4(netmask), UInt32.max << UInt32(32 - widest))
            let net = ip & mask, last = net | ~mask
            guard last - net > 1, seen.insert(net).inserted else { continue }
            for v in (net + 1)..<last where v != ip {
                hosts.append("\(v >> 24).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)")
            }
        }
        return hosts
    }
}
