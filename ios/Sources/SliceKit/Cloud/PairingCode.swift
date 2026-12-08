//
//  PairingCode.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/cloud/PairingCode.kt`.
//  Normalizes and parses Elegoo cloud printer pairing payloads (`pcode`, `serialNo`, `pincode`)
//  from manual PIN input, pasted text, portal URLs, JSON bodies, or panel QR scans.
//

import Foundation

public struct PairingValues: Hashable, Sendable {
    public let pcode: String
    public let serialNo: String
    public let pincode: String
    public let expiresInMinutes: Int?

    public init(
        pcode: String = "",
        serialNo: String = "",
        pincode: String = "",
        expiresInMinutes: Int? = nil
    ) {
        self.pcode = pcode
        self.serialNo = serialNo
        self.pincode = pincode
        self.expiresInMinutes = expiresInMinutes
    }

    public var isComplete: Bool {
        !pcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !pincode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var printerId: String {
        let sn = serialNo.trimmingCharacters(in: .whitespacesAndNewlines)
        return sn.isEmpty ? pcode.trimmingCharacters(in: .whitespacesAndNewlines) : sn
    }

    public func orElse(_ other: PairingValues) -> PairingValues {
        PairingValues(
            pcode: pcode.isEmpty ? other.pcode : pcode,
            serialNo: serialNo.isEmpty ? other.serialNo : serialNo,
            pincode: pincode.isEmpty ? other.pincode : pincode,
            expiresInMinutes: expiresInMinutes ?? other.expiresInMinutes
        )
    }
}

public enum PairingCode {
    private static let pinKeys = ["pincode", "pin_code", "pin", "code"]
    private static let serialKeys = ["serialno", "serial_no", "serial", "sn"]
    private static let pcodeKeys = ["pcode", "p_code", "productcode", "product_code"]
    private static let maxPinLength = 8

    private static func isValidToken(_ s: String) -> Bool {
        guard s.count >= 4 && s.count <= 64 else { return false }
        return s.unicodeScalars.allSatisfy { sc in
            (sc.value >= 48 && sc.value <= 57) ||   // 0-9
            (sc.value >= 65 && sc.value <= 90) ||   // A-Z
            (sc.value >= 97 && sc.value <= 122) ||  // a-z
            sc == "_" || sc == "-"
        }
    }

    private static func isValidPinShape(_ s: String) -> Bool {
        guard s.count >= 4 && s.count <= maxPinLength else { return false }
        return s.unicodeScalars.allSatisfy { sc in
            (sc.value >= 48 && sc.value <= 57) ||   // 0-9
            (sc.value >= 65 && sc.value <= 90)      // A-Z
        }
    }

    public static func pincodeFrom(_ raw: String) -> String? { pick(raw, keys: pinKeys) }
    public static func serialFrom(_ raw: String) -> String? { pick(raw, keys: serialKeys) }
    public static func pcodeFrom(_ raw: String) -> String? { pick(raw, keys: pcodeKeys) }

    public static func normalizeSerial(_ text: String) -> String? {
        if let s = serialFrom(text) { return s }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (isValidToken(t) && !isValidPinShape(t)) ? t : nil
    }

    public static func normalizePcode(_ text: String) -> String? {
        if let p = pcodeFrom(text) { return p }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isValidToken(t) ? t : nil
    }

    public static func normalizePincode(_ text: String) -> String? {
        if let pin = pincodeFrom(text) { return pin.uppercased() }
        let upper = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return isValidPinShape(upper) ? upper : nil
    }

    public static func fromQr(_ raw: String) -> PairingValues? {
        let payload = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return nil }
        let keyed = PairingValues(
            pcode: pcodeFrom(payload) ?? "",
            serialNo: serialFrom(payload) ?? "",
            pincode: pincodeFrom(payload)?.uppercased() ?? ""
        )
        if !keyed.pcode.isEmpty || !keyed.serialNo.isEmpty || !keyed.pincode.isEmpty {
            return keyed
        }
        guard isValidToken(payload) else { return nil }
        let upper = payload.uppercased()
        if payload.contains("-") || payload.count > maxPinLength {
            return PairingValues(serialNo: payload)
        } else if isValidPinShape(upper) {
            return PairingValues(pincode: upper)
        }
        return nil
    }

    public static func typed(pincode: String, pcode: String = "", serialNo: String = "") -> PairingValues? {
        guard let pin = normalizePincode(pincode) else { return nil }
        return PairingValues(
            pcode: pcode.trimmingCharacters(in: .whitespacesAndNewlines),
            serialNo: serialNo.trimmingCharacters(in: .whitespacesAndNewlines),
            pincode: pin
        )
    }

    public static func fromApi(_ json: [String: Any], fallback: PairingValues = PairingValues()) -> PairingValues {
        guard let data = json["data"] as? [String: Any] else { return fallback }
        let expiresIn: Int? = {
            if let n = data["expiresIn"] as? NSNumber { return n.intValue }
            if let s = data["expiresIn"] as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return nil
        }()
        let pcode = (data["pcode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let serialNo = (data["serialNo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pincode = (data["pincode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return PairingValues(
            pcode: pcode.isEmpty ? fallback.pcode : pcode,
            serialNo: serialNo.isEmpty ? fallback.serialNo : serialNo,
            pincode: pincode.isEmpty ? fallback.pincode : pincode,
            expiresInMinutes: expiresIn ?? fallback.expiresInMinutes
        )
    }

    private static func pick(_ raw: String, keys: [String]) -> String? {
        let payload = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return nil }
        let keySet = Set(keys.map { $0.lowercased() })

        if payload.hasPrefix("{"),
           let data = payload.data(using: .utf8),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        {
            let objects: [[String: Any]] = [root] + ((root["data"] as? [String: Any]).map { [$0] } ?? [])
            for obj in objects {
                for (k, v) in obj where keySet.contains(k.lowercased()) {
                    if let str = v as? String {
                        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        if isValidToken(trimmed) { return trimmed }
                    }
                }
            }
        }

        let queryPart: String
        if payload.contains("://"), let qIdx = payload.firstIndex(of: "?") {
            queryPart = String(payload[payload.index(after: qIdx)...])
        } else {
            queryPart = payload
        }
        let pairs = queryPart.split(whereSeparator: { $0 == "&" || $0 == ";" || $0 == "," || $0 == "\n" })
        for pair in pairs {
            let trimmedPair = pair.trimmingCharacters(in: .whitespacesAndNewlines)
            let sep: Character = trimmedPair.contains("=") ? "=" : (trimmedPair.contains(":") ? ":" : "=")
            let parts = trimmedPair.split(separator: sep, maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0]
                .trimmingCharacters(in: CharacterSet(charactersIn: "{} \"'"))
                .lowercased()
            let val = parts[1]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"'{}"))
            if keySet.contains(key), isValidToken(val) {
                return val
            }
        }
        return nil
    }
}
