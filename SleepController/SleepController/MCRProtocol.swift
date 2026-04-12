import Foundation
import CoreBluetooth

// MARK: - BLE UUIDs

enum BLEUUID {
    static let service = CBUUID(string: "FFFFD1FD-388D-938B-344A-939D1F6EFEE0")
    static let txChar  = CBUUID(string: "FFFFD1FD-388D-938B-344A-939D1F6EFEE1") // Notify (bed → us)
    static let rxChar  = CBUUID(string: "FFFFD1FD-388D-938B-344A-939D1F6EFEE2") // Write  (us → bed)
}

// MARK: - MCR Constants

enum MCR {
    static let sync: [UInt8] = [0x16, 0x16]
    static let tracedSourceAddress: UInt16 = 0xE244

    // Command types (byte 0 of header)
    static let cmdPump: UInt8       = 0x02
    static let cmdFoundation: UInt8 = 0x42
    static let cmdSmartOutlet: UInt8 = 0x92
    static let cmdDeviceMgmt: UInt8 = 0x72

    // Status bytes (byte 5 of header)
    static let statusPump: UInt8       = 0x02
    static let statusFoundation: UInt8 = 0x42
    static let statusSmartOutlet: UInt8 = 0x02

    // Function codes
    static let funcInit: UInt8         = 0
    static let funcForceIdle: UInt8    = 2
    static let funcFoundationPos: UInt8 = 5
    static let funcSet: UInt8          = 17
    static let funcRead: UInt8         = 18
    static let funcFoundationStatus: UInt8 = 18  // Foundation func=18 (positions/features) — different from pump func=18
    static let funcOutlet: UInt8       = 19
    static let funcPreset: UInt8       = 21
    static let funcPresence: UInt8     = 24
    static let funcMotor: UInt8       = 25
    static let funcChamberTypes: UInt8 = 97

    // Side selectors (upper nibble of byte 9)
    static let sideLeft: UInt8  = 0
    static let sideRight: UInt8 = 1
    static let sideBoth: UInt8  = 0x0F
}

// MARK: - Preset enum

enum BedPreset: Int, CaseIterable, Identifiable {
    case favorite = 1
    case read     = 2
    case watchTV  = 3
    case flat     = 4
    case zeroG    = 5
    case snore    = 6

    var id: Int { rawValue }

    var name: String {
        switch self {
        case .favorite: return "Favorite"
        case .read:     return "Read"
        case .watchTV:  return "Watch TV"
        case .flat:     return "Flat"
        case .zeroG:    return "Zero G"
        case .snore:    return "Snore"
        }
    }

    var icon: String {
        switch self {
        case .favorite: return "star.fill"
        case .read:     return "book.fill"
        case .watchTV:  return "tv.fill"
        case .flat:     return "bed.double.fill"
        case .zeroG:    return "figure.yoga"
        case .snore:    return "zzz"
        }
    }

    var isWholeBed: Bool {
        switch self {
        case .flat, .snore: return false // per-side
        case .favorite, .read, .watchTV, .zeroG: return true // whole bed
        }
    }

    /// Approximate head/foot positions for this preset (used for optimistic tracking
    /// since func=5 position readback returns zeros on most firmware versions).
    var estimatedPosition: (head: Int, foot: Int) {
        switch self {
        case .flat:     return (0, 0)
        case .favorite: return (40, 0)
        case .read:     return (70, 10)
        case .watchTV:  return (35, 20)
        case .zeroG:    return (40, 40)
        case .snore:    return (20, 0)
        }
    }
}

// MARK: - Bed Side

enum BedSide: Int, CaseIterable, Identifiable, Codable {
    case left = 0
    case right = 1

    var id: Int { rawValue }
    var mcrValue: UInt8 { UInt8(rawValue) }
    var name: String { self == .left ? "Left" : "Right" }
}

// MARK: - Bed Status

struct BedStatus: Equatable {
    var leftFirmness: Int = 0
    var rightFirmness: Int = 0
    var leftPumping: Bool = false
    var rightPumping: Bool = false
    var pumpOn: Bool = false

    var leftHeadPosition: Int = 0
    var leftFootPosition: Int = 0
    var rightHeadPosition: Int = 0
    var rightFootPosition: Int = 0

    var leftPresent: Bool = false
    var rightPresent: Bool = false
}

// MARK: - MCR Frame Builder

struct MCRFrame {

    /// Fletcher-style CRC over header + payload
    static func crc(_ data: [UInt8]) -> UInt16 {
        var s: UInt32 = 0
        var r: UInt32 = 0
        for b in data {
            s += UInt32(b)
            r += s
        }
        return UInt16(r & 0xFFFF)
    }

    /// Derive MCR bed address from BLE MAC string (last 2 octets)
    static func bedAddress(fromMAC mac: String) -> UInt16 {
        let parts = mac.uppercased()
            .replacingOccurrences(of: "-", with: ":")
            .split(separator: ":")
        guard parts.count >= 2,
              let high = UInt8(parts[parts.count - 2], radix: 16),
              let low = UInt8(parts[parts.count - 1], radix: 16) else {
            return 0
        }
        return (UInt16(high) << 8) | UInt16(low)
    }

    /// Build an MCR frame ready to write to RX characteristic
    static func build(
        cmd: UInt8,
        sub: UInt16,
        status: UInt8,
        funcCode: UInt8,
        side: UInt8,
        payload: [UInt8] = [],
        sourceAddress: UInt16 = 0x0000,
        sideByteOverride: UInt8? = nil
    ) -> Data {
        let header: [UInt8] = [
            cmd,
            UInt8((sourceAddress >> 8) & 0xFF), UInt8(sourceAddress & 0xFF),
            UInt8((sub >> 8) & 0xFF), UInt8(sub & 0xFF),   // sub-address
            status,
            UInt8((sourceAddress >> 8) & 0xFF), UInt8(sourceAddress & 0xFF),
            funcCode,
            sideByteOverride ?? ((side << 4) | UInt8(payload.count & 0x0F))
        ]
        let body = header + payload
        let c = crc(body)
        let frame = MCR.sync + body + [UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]
        return Data(frame)
    }

    // MARK: - Convenience builders

    static func initHandshake() -> Data {
        build(cmd: MCR.cmdPump, sub: 0x0000, status: MCR.statusPump,
              funcCode: MCR.funcInit, side: 0,
              payload: [0, 0, 0, 0, 0, 0, 0, 0])
    }

    static func readPumpStatus(bedAddr: UInt16) -> Data {
        build(cmd: MCR.cmdPump, sub: bedAddr, status: MCR.statusPump,
              funcCode: MCR.funcRead, side: MCR.sideBoth)
    }

    static func readFoundationPositions(bedAddr: UInt16) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcFoundationPos, side: MCR.sideBoth)
    }

    static func readPresence(bedAddr: UInt16, side: UInt8) -> Data {
        build(cmd: MCR.cmdPump, sub: bedAddr, status: MCR.statusPump,
              funcCode: MCR.funcPresence, side: side)
    }

    static func forceIdle(bedAddr: UInt16) -> Data {
        build(cmd: MCR.cmdPump, sub: bedAddr, status: MCR.statusPump,
              funcCode: MCR.funcForceIdle, side: 0)
    }

    static func foundationForceIdle(bedAddr: UInt16) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcForceIdle, side: 0)
    }

    static func tracedFoundationForceIdle(bedAddr: UInt16) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcForceIdle, side: 0,
              sourceAddress: MCR.tracedSourceAddress)
    }

    static func setFirmness(bedAddr: UInt16, side: UInt8, value: UInt8) -> Data {
        build(cmd: MCR.cmdPump, sub: bedAddr, status: MCR.statusPump,
              funcCode: MCR.funcSet, side: side,
              payload: [0x00, value])
    }

    static func activatePreset(bedAddr: UInt16, side: UInt8, preset: UInt8) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcPreset, side: side,
              payload: [preset, 0x00])
    }

    static func setPosition(bedAddr: UInt16, side: UInt8, head: UInt8, foot: UInt8) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcSet, side: side,
              payload: [head, 0, foot, 0])
    }

    static func readFoundationStatus(bedAddr: UInt16, side: UInt8 = MCR.sideBoth) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcFoundationStatus, side: side)
    }

    static func tracedFoundationStatusKeepalive(bedAddr: UInt16) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcFoundationStatus, side: 0,
              sourceAddress: MCR.tracedSourceAddress,
              sideByteOverride: 0x20)
    }

    static func foundationStatusKeepalive(bedAddr: UInt16, side: UInt8) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcFoundationStatus, side: side,
              sideByteOverride: UInt8((Int(side) + 2) << 4))
    }

    /// Start motor (func 25). Always [01, 01, FF]. Direction set by setPositionTarget.
    static func motorStart(bedAddr: UInt16, side: UInt8) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcMotor, side: side,
              payload: [0x01, 0x01, 0xFF])
    }

    static func tracedMotorStart(bedAddr: UInt16, side: UInt8) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcMotor, side: side,
              payload: [0x01, 0x01, 0xFF],
              sourceAddress: MCR.tracedSourceAddress)
    }

    /// Set target position (func 17, 12-byte payload matching app format).
    /// head: 0x64=max raise, 0x00=flat. Remaining bytes 0xFF = don't change.
    static func setPositionTarget(bedAddr: UInt16, side: UInt8, head: UInt8) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcSet, side: side,
              payload: [head, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    }

    static func setFootTarget(bedAddr: UInt16, side: UInt8, foot: UInt8) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcSet, side: side,
              payload: [0xFF, 0xFF, foot, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    }

    static func tracedSetPositionTarget(bedAddr: UInt16, side: UInt8, head: UInt8) -> Data {
        build(cmd: MCR.cmdFoundation, sub: bedAddr, status: MCR.statusFoundation,
              funcCode: MCR.funcSet, side: side,
              payload: [head, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
              sourceAddress: MCR.tracedSourceAddress)
    }

    // Probe: build any cmd/status/func/side/payload combination
    static func probe(cmd: UInt8, sub: UInt16, status: UInt8, funcCode: UInt8, side: UInt8, payload: [UInt8] = []) -> Data {
        build(cmd: cmd, sub: sub, status: status, funcCode: funcCode, side: side, payload: payload)
    }
}

// MARK: - MCR Response Parser

struct MCRParser {

    /// Extract bed address from init handshake response
    static func parseBedAddress(from data: Data) -> UInt16? {
        guard data.count >= 6, data[0] == 0x16, data[1] == 0x16 else { return nil }
        let addr = (UInt16(data[3]) << 8) | UInt16(data[4])
        return addr != 0 ? addr : nil
    }

    /// Parse pump status response (func=18, cmd=0x02)
    static func parsePumpStatus(from data: Data) -> (leftSN: Int, rightSN: Int, leftPumping: Bool, rightPumping: Bool, pumpOn: Bool)? {
        guard data.count >= 17, data[0] == 0x16, data[1] == 0x16 else { return nil }
        let funcByte = data[10] & 0x7F
        let plen = data[11] & 0x0F
        guard funcByte == MCR.funcRead, plen >= 5 else { return nil }
        return (
            leftSN: Int(data[13]),
            rightSN: Int(data[14]),
            leftPumping: data[15] != 0,
            rightPumping: data[16] != 0,
            pumpOn: data[12] != 0
        )
    }

    /// Parse presence response (func=24)
    static func parsePresence(from data: Data) -> Bool? {
        guard data.count >= 15, data[0] == 0x16, data[1] == 0x16 else { return nil }
        let funcByte = data[10] & 0x7F
        let plen = data[11] & 0x0F
        guard funcByte == MCR.funcPresence, plen >= 1 else { return nil }
        return data[12] != 0
    }

    /// Parse foundation positions response (func=5) — may span multiple notifications
    static func parseFoundationPositions(from notifications: [Data]) -> (rHead: Int, rFoot: Int, lHead: Int, lFoot: Int)? {
        // Combine all notification bytes
        var allBytes = Data()
        for n in notifications {
            allBytes.append(n)
        }
        guard allBytes.count >= 20, allBytes[0] == 0x16, allBytes[1] == 0x16 else { return nil }
        let funcByte = allBytes[10] & 0x7F
        guard funcByte == MCR.funcFoundationPos else { return nil }

        // Payload starts at index 12, may continue in subsequent notifications
        var payload = Data()
        // First notification payload
        let firstPayloadStart = 12
        if allBytes.count > firstPayloadStart {
            payload.append(contentsOf: allBytes[firstPayloadStart...])
        }
        // Append continuation data from subsequent notifications
        for i in 1..<notifications.count {
            payload.append(notifications[i])
        }

        guard payload.count >= 8 else { return nil }
        return (
            rHead: Int(payload[0]),
            rFoot: Int(payload[2]),
            lHead: Int(payload[4]),
            lFoot: Int(payload[6])
        )
    }

    /// Parse foundation status response (func=18, cmd=0x42) — returns raw payload for analysis
    static func parseFoundationStatus(from notifications: [Data]) -> [UInt8]? {
        var allBytes = Data()
        for n in notifications { allBytes.append(n) }
        guard allBytes.count >= 12, allBytes[0] == 0x16, allBytes[1] == 0x16 else { return nil }
        let funcByte = allBytes[10] & 0x7F
        let cmdByte = allBytes[2]
        // Foundation responses have cmd=0x41 (response prefix for foundation)
        guard funcByte == MCR.funcFoundationStatus,
              cmdByte == 0x41 || cmdByte == 0x42 else { return nil }
        let plen = Int(allBytes[11] & 0x0F)
        guard plen > 0 else { return nil }
        var payload = [UInt8]()
        let firstStart = 12
        let firstEnd = min(allBytes.count, firstStart + plen)
        for i in firstStart..<firstEnd {
            payload.append(allBytes[i])
        }
        let remaining = plen - payload.count
        if remaining > 0 {
            for i in 1..<notifications.count {
                for b in notifications[i] {
                    payload.append(b)
                    if payload.count >= plen { break }
                }
                if payload.count >= plen { break }
            }
        }
        return payload.isEmpty ? nil : payload
    }

    /// Decode any MCR notification into a debug string
    static func decodeNotification(_ data: Data) -> String {
        guard data.count >= 12, data[0] == 0x16, data[1] == 0x16 else {
            return "Non-MCR: \(data.map { String(format: "%02x", $0) }.joined(separator: " "))"
        }
        let cmd = data[2]
        let target = (UInt16(data[3]) << 8) | UInt16(data[4])
        let status = data[7]
        let funcByte = data[10]
        let isResp = (funcByte & 0x80) != 0
        let funcNum = funcByte & 0x7F
        let sidePlen = data[11]
        let side = (sidePlen >> 4) & 0x0F
        let plen = Int(sidePlen & 0x0F)
        var payload = [UInt8]()
        for i in 12..<min(data.count, 12 + plen) {
            payload.append(data[i])
        }
        let payStr = payload.map { String(format: "%02x", $0) }.joined(separator: " ")
        return "cmd=0x\(String(format: "%02X", cmd)) func=\(funcNum)\(isResp ? "(R)" : "") side=\(side) plen=\(plen) [\(payStr)]"
    }
}
