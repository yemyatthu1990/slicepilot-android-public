//
//  WebRtcCamera.swift
//
//  Cameras that only speak WebRTC (`WebRtcCamera.kt`): the SPARKX i7 and the K2 family have no MJPEG
//  stream on 8080, they answer one offer posted to `http://<ip>:8000/call/webrtc_local`.
//
//  The iPhone's own web view does the WebRTC part, so the app needs no media library of its own. The
//  offer is posted from here rather than from the page: the printer sends no CORS headers, and the web
//  view hides the phone's address behind an mDNS name the printer cannot look up.
//

import Foundation
import Network
import UIKit
import WebKit

@MainActor
public final class WebRtcCamera {
    private enum PageEvent: Sendable {
        case offer(String)
        case playing
        case failed(String)
    }

    /// `WKUserContentController` keeps its handlers alive, so this must not hold the camera.
    private final class Bridge: NSObject, WKScriptMessageHandler {
        let events: AsyncStream<PageEvent>.Continuation

        init(events: AsyncStream<PageEvent>.Continuation) {
            self.events = events
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            let text = body["text"] as? String ?? ""
            switch type {
            case "offer": events.yield(.offer(text))
            case "playing": events.yield(.playing)
            case "failed": events.yield(.failed(text))
            default: break
            }
        }
    }

    private static let bridgeName = "SlicePilot"
    nonisolated private static let defaultPort = 8000

    private var web: WKWebView?

    public init() {}

    nonisolated public static func url(host: String) -> String {
        "webrtc://\(host):\(defaultPort)/call/webrtc_local"
    }

    nonisolated public static func isWebRtcURL(_ url: String) -> Bool {
        url.lowercased().hasPrefix("webrtc://")
    }

    /// Shows the camera behind `url` until it drops or fails (throws) or the task is cancelled (returns).
    /// `onView` gets the view to put on screen, `onPlaying` follows with the first picture.
    public func play(url: String, onView: (UIView) -> Void, onPlaying: () -> Void) async throws {
        guard let target = URL(string: "http://" + url.dropFirst("webrtc://".count)), let host = target.host else {
            throw CameraStreamError.invalidURL(url)
        }
        // Most printers tried here have nothing on this port: find out before starting a web view.
        try await Self.checkPort(host: host, port: target.port ?? Self.defaultPort)
        if Task.isCancelled { return }

        let (stream, events) = AsyncStream.makeStream(of: PageEvent.self)
        let view = Self.makeWebView(bridge: Bridge(events: events))
        web = view
        defer {
            events.finish()
            release(view)
        }
        onView(view)
        view.loadHTMLString(Self.page, baseURL: URL(string: "https://camera.slicepilot.invalid/"))

        // Ends the wait below if the page never gets that far; a late one changes nothing.
        func deadline(_ seconds: Double, _ message: String) -> Task<Void, Never> {
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { events.yield(.failed(message)) }
            }
        }
        var timer = deadline(10, "no offer from the web view")
        defer { timer.cancel() }
        var playing = false

        for await event in stream {
            if Task.isCancelled { return }
            switch event {
            case .offer(let sdp):
                timer.cancel()
                let answer = try await Self.exchange(target: target, host: host, offer: sdp)
                if Task.isCancelled { return }
                guard let quoted = try? JSONEncoder().encode(answer), let js = String(data: quoted, encoding: .utf8) else {
                    throw CameraStreamError.eofNoFrames
                }
                _ = try? await view.evaluateJavaScript("answer(\(js));true")
                timer = deadline(15, "no video after the answer")
            case .playing:
                timer.cancel()
                playing = true
                onPlaying()
            case .failed(let message):
                print("WebRtcCamera: \(message)")
                if playing { throw CameraStreamError.connectionFailed(String(localized: "Camera stream disconnected.")) }
                throw CameraStreamError.eofNoFrames
            }
        }
    }

    /// The picture on screen right now as JPEG, or nil when there is none.
    public func capture() async -> Data? {
        guard let web, let text = try? await web.evaluateJavaScript("capture()") as? String,
              let comma = text.range(of: "base64,")
        else { return nil }
        return Data(base64Encoded: String(text[comma.upperBound...]))
    }

    private func release(_ view: WKWebView) {
        if web === view { web = nil }
        // The printer serves one viewer at a time, so hang up instead of leaving it to time out.
        view.evaluateJavaScript("hangUp();true") { _, _ in
            view.configuration.userContentController.removeAllScriptMessageHandlers()
            view.removeFromSuperview()
        }
    }

    private static func makeWebView(bridge: Bridge) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(bridge, name: bridgeName)
        let view = WKWebView(frame: .zero, configuration: config)
        // Pinch and double tap belong to the camera screen around it.
        view.isUserInteractionEnabled = false
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.accessibilityElementsHidden = true
        return view
    }

    // MARK: - Talking to the printer

    nonisolated private static func checkPort(host: String, port: Int) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw CameraStreamError.invalidURL(host)
        }
        let options = NWProtocolTCP.Options()
        options.connectionTimeout = 3
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: nil, tcp: options))
        defer { connection.cancel() }
        let (states, feed) = AsyncStream.makeStream(of: Bool.self)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: feed.yield(true)
            case .waiting, .failed: feed.yield(false)
            case .cancelled: feed.finish()
            default: break
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
        for await open in states {
            if open { return }
            break
        }
        throw CameraStreamError.connectionFailed(String(localized: "Couldn't load camera stream."))
    }

    nonisolated static func exchange(target: URL, host: String, offer: String) async throws -> String {
        let sdp = rewriteOffer(offer, localIP: localAddress(toward: host))
        var req = URLRequest(url: target, timeoutInterval: 12)
        req.httpMethod = "POST"
        // Creality's own page sends exactly this content type.
        req.setValue("plain/text", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(encodeOffer(sdp).utf8)
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw CameraStreamError.httpError(code, "") }
        guard let answer = decodeAnswer(data) else { throw CameraStreamError.eofNoFrames }
        return answer
    }

    /// The phone's address on the network the printer is on.
    nonisolated private static func localAddress(toward host: String) -> String? {
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = in_port_t(defaultPort).bigEndian
        guard inet_pton(AF_INET, host, &remote.sin_addr) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let connected = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard named == 0 else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &text, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        let address = String(cString: text)
        return isUsableIPv4(address) ? address : nil
    }

    nonisolated private static func isUsableIPv4(_ address: String) -> Bool {
        var parsed = in_addr()
        return inet_pton(AF_INET, address, &parsed) == 1 && address != "0.0.0.0"
            && !address.hasPrefix("169.254.") && !address.hasPrefix("127.")
    }

    /// Puts `localIP` where the web view wrote an address the printer cannot reach (an `xxxx.local`
    /// name above all), and keeps CRLF: the K1C's camera service dies on bare LF. H.264 formats
    /// numbered below 96 are left out: the SPARKX i7's service cannot handle them.
    nonisolated static func rewriteOffer(_ sdp: String, localIP: String?) -> String {
        let lines = sdp.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n").map(String.init)
        func format(_ line: String, _ attribute: String) -> (number: String, rest: String)? {
            guard line.hasPrefix(attribute) else { return nil }
            let parts = line.dropFirst(attribute.count).split(separator: " ", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
        var low = Set(lines.compactMap { line -> String? in
            guard let f = format(line, "a=rtpmap:"), f.rest.uppercased().hasPrefix("H264/"),
                  let number = Int(f.number), number < 96 else { return nil }
            return f.number
        })
        low.formUnion(lines.compactMap { line -> String? in
            guard let f = format(line, "a=fmtp:"), f.rest.hasPrefix("apt="),
                  low.contains(f.rest.dropFirst(4).trimmingCharacters(in: .whitespaces)) else { return nil }
            return f.number
        })
        return lines
            .filter { line in
                !["a=rtpmap:", "a=fmtp:", "a=rtcp-fb:"].contains { format(line, $0).map { low.contains($0.number) } ?? false }
            }
            .map { line -> String in
                var fields = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
                if line.hasPrefix("m=") {
                    return fields.enumerated().filter { $0.offset < 3 || !low.contains($0.element) }.map(\.element)
                        .joined(separator: " ")
                }
                guard let localIP, line.hasPrefix("a=candidate:"), fields.count >= 6, !isUsableIPv4(fields[4]) else {
                    return line
                }
                fields[4] = localIP
                return fields.joined(separator: " ")
            }
            .map { $0 + "\r\n" }
            .joined()
    }

    nonisolated static func encodeOffer(_ sdp: String) -> String {
        let json = (try? JSONSerialization.data(withJSONObject: ["type": "offer", "sdp": sdp])) ?? Data()
        return json.base64EncodedString()
    }

    /// The SDP in the printer's reply: base64 around `{"type":"answer","sdp":...}`.
    nonisolated static func decodeAnswer(_ body: Data) -> String? {
        let text = (String(data: body, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        let json = text.hasPrefix("{") ? Data(text.utf8) : Data(base64Encoded: text, options: .ignoreUnknownCharacters)
        guard let json, let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let sdp = obj["sdp"] as? String, sdp.hasPrefix("v=")
        else { return nil }
        return sdp
    }

    /// Kept the same as `WebRtcCamera.kt`.
    private static let page = """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
        <style>
        html,body{margin:0;height:100%;background:#000;overflow:hidden}
        video{width:100%;height:100%;object-fit:contain;opacity:0;pointer-events:none}
        </style></head><body><video id="v" aria-hidden="true" autoplay muted playsinline></video><script>
        var v=document.getElementById('v'),pc=null,shown=false,over=false,bytes=-1,quiet=0,lost=0,frames=0,drawn=false,stuck=0,tries=0;
        function send(t,p){
          if(window.SlicePilot)SlicePilot.post(t,p||'');
          else webkit.messageHandlers.SlicePilot.postMessage({type:t,text:p||''});
        }
        function fail(m){if(over)return;over=true;send('failed',String(m));}
        function play(){var p=v.play();if(p&&p.catch)p.catch(function(){});}
        function picture(){
          if(shown||over||!v.videoWidth)return;
          shown=true;v.style.opacity=1;send('playing');
        }
        // Moved to another window (full screen), the iPhone's web view can stop drawing while the video goes on.
        function redraw(more){
          var n=v.getVideoPlaybackQuality().totalVideoFrames,s=v.srcObject;
          if(n>frames){tries=0;if(frames>0)drawn=true;}
          stuck=drawn&&more&&n===frames&&!document.hidden?stuck+1:0;frames=n;
          if(stuck>=2){
            stuck=0;if(++tries>4)return fail('picture stopped');
            v.srcObject=null;v.srcObject=s;play();
          }
        }
        function watch(){
          if(over||!pc)return;
          picture();
          pc.getStats().then(function(all){
            var now=0;
            all.forEach(function(r){if(r.type==='inbound-rtp')now+=r.bytesReceived||0;});
            if(shown)redraw(now>bytes);
            quiet=now>bytes?0:quiet+1;bytes=now;
            if(shown&&quiet>=8)fail('video stopped');
          }).catch(function(){});
          var s=pc.iceConnectionState;
          lost=s==='disconnected'?lost+1:0;
          if(s==='failed'||s==='closed'||lost>=5)fail('connection '+s);
        }
        async function start(){
          try{
            pc=new RTCPeerConnection({iceServers:[]});
            pc.ontrack=function(e){v.srcObject=(e.streams&&e.streams[0])||new MediaStream([e.track]);play();};
            pc.addTransceiver('video',{direction:'sendrecv'});
            await pc.setLocalDescription(await pc.createOffer());
            await new Promise(function(done){
              if(pc.iceGatheringState==='complete')return done();
              pc.addEventListener('icegatheringstatechange',function(){if(pc.iceGatheringState==='complete')done();});
              setTimeout(done,3000);
            });
            send('offer',pc.localDescription.sdp);
          }catch(e){fail(e);}
        }
        function answer(sdp){
          pc.setRemoteDescription({type:'answer',sdp:sdp}).then(function(){setInterval(watch,1000);},fail);
        }
        function capture(){
          if(!v.videoWidth)return '';
          var c=document.createElement('canvas');c.width=v.videoWidth;c.height=v.videoHeight;
          c.getContext('2d').drawImage(v,0,0);
          return c.toDataURL('image/jpeg',0.92);
        }
        function hangUp(){over=true;if(pc)pc.close();v.srcObject=null;}
        v.addEventListener('loadeddata',picture);v.addEventListener('playing',picture);v.addEventListener('resize',picture);
        document.addEventListener('visibilitychange',function(){if(!document.hidden)play();});
        start();
        </script></body></html>
        """
}
