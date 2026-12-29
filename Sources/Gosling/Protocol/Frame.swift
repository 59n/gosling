/// A 5.0 BLE frame, exactly as it travels the wire.
///
/// # Frame layout (decoded from the session logs)
///
/// ```
/// offset  size  field
/// 0       1     SOF = 0xAA
/// 1       1     Revision = 0x01 (the 5.0 / MG generation)
/// 2-3     2     Length (LE u16): bytes from offset 8 to end of packet, incl. CRC32
/// 4-5     2     Routing: 00 01 = app -> strap, 01 00 = strap -> app
/// 6-7     2     Header CRC16/MODBUS over bytes 0-5, stored LE
/// --- header ends (8 bytes) ---
/// 8       1     Type: 0x23 COMMAND, 0x24 RESPONSE, or a strap push:
///               0x2F data, 0x30 event, 0x31 history event, 0x32 console log
/// 9       1     Sequence: incrementing counter (0x00-0xFF, wraps)
/// 10      1     Command code (0x91 hello, 0x8D name, ...)
/// 11+     N     Parameters
/// last4   4     CRC32 (zlib) over bytes 8..end-4, stored LE
/// ```
///
/// The strap rejects payloads whose type+seq+code+params block is not aligned
/// to a 4-byte boundary ("error = 4"), so ``Frame/build(command:params:seq:)`` zero-pads.
///
/// Every response the firmware builds is: 0x24, strap seq, cmd code, ECHOED
/// REQUEST SEQ, RESULT byte, body. ``Response`` unpacks that shape.
public struct Frame: Equatable, Sendable {
    /// Start-of-frame byte. Every strap frame begins with it.
    public static let startOfFrame: UInt8 = 0xAA

    /// The frame's revision byte. 0x01 is the 5.0/MG generation.
    public static let revision: UInt8 = 0x01

    /// Which side sent the frame.
    public enum Routing: UInt16, Sendable {
        /// Written by the app to the strap (wire bytes 00 01).
        case appToStrap = 0x0100
        /// Sent by the strap to the app (wire bytes 01 00).
        case strapToApp = 0x0001
    }

    /// The payload's type byte (offset 8).
    ///
    /// Commands and responses are the request/reply pair. The other seven are
    /// the strap's spontaneous pushes: it floods notifications of these types
    /// after certain commands (a historical sync, a reboot), and a few arrive
    /// with no provocation at all. The table is checked against every
    /// notification in our session logs.
    public enum Kind: UInt8, Sendable {
        /// A command, sent app -> strap.
        case command = 0x23
        /// A reply, sent strap -> app.
        case response = 0x24
        /// A sensor data packet, pushed in bursts during a historical sync
        /// (0x2F: ~50 packets per burst on the data channel).
        case data = 0x2F
        /// A live sensor sample (0x28, REALTIME_DATA): timestamp, sub-second stamp, heart rate, R-R count and
        /// up to N R-R intervals. The strap pushes these while realtime HR is
        /// armed. A second live source: heart rate arrives by default, with
        /// nothing armed, on the standard 0x2A37 characteristic
        /// (``Strap/onHeartRate``). The drain's 0x2F packets are history only.
        case realtimeData = 0x28
        /// A live RAW sensor sample (0x2B, "REALTIME_RAW_DATA"): the IMU flood
        /// on our straps (revision 21). See ``RealtimeRawSample``.
        case realtimeRawData = 0x2B
        /// A live step sample (0x29, new in fw 50.44): the IMU's pedometer
        /// count rebroadcast at 1 Hz while ``Strap/toggleLiveSteps(on:)``
        /// is armed. 36-byte packets on the sensor-data characteristic.
        case liveSteps = 0x29
        /// A spontaneous event. Observed in every capture we have: the strap
        /// pushes these with no command asking for them. ``EventPacket``
        /// unpacks the shape seen in 15 captured frames.
        case event = 0x30
        /// A historical-sync bookkeeping event (0x31):
        /// metadata type 1 = burst start, 2 = burst end (carries the
        /// sector:offset the app must ACK), 3 = all data sent.
        case historyEvent = 0x31
        /// A console log line, ASCII text (0x32). It arrives on
        /// ``Channel/sensorData``.
        case consoleLog = 0x32
    }

    /// The result byte of a response: the second parameter byte, right
    /// after the echoed sequence number.
    ///
    /// A byte outside these four values decodes as ``failure``.
    public enum Result: UInt8, Sendable {
        /// `0x00`: the strap took the command and could not carry it out.
        case failure = 0
        /// `0x01`: done. The response body, if any, is the answer.
        case success = 1
        /// `0x02`: an interim "not yet". The real answer follows as a
        /// second response with the same echoed sequence number. The
        /// hello (`0x91`) and GET_DATA_RANGE (`0x22`) are answered this
        /// way in 626 of 628 captures, so a client must wait for the
        /// second reply rather than treat this one as the answer.
        case pending = 2
        /// `0x03`: the strap does not know this command. The 4.0's
        /// haptics command (79) gets this from a 5.0 or MG.
        case unsupported = 3
    }

    /// The raw bytes exactly as they arrived over BLE.
    public let raw: [UInt8]

    /// The revision byte (offset 1).
    public let revision: UInt8

    /// The routing (offsets 4-5): who sent this frame.
    public let routing: Routing

    /// The payload type (offset 8): command or response.
    public let kind: Kind

    /// The sender's sequence counter (offset 9).
    public let seq: UInt8

    /// The command code (offset 10), e.g. 0x91 hello.
    public let command: UInt8

    /// Everything after the command code (offset 11+), before the CRC32.
    public let params: [UInt8]

    /// Parses a frame from raw bytes. Returns nil when the frame is too short,
    /// the SOF is wrong, a CRC fails, or the stored length disagrees with the
    /// actual length. The strap silently ignores malformed frames; so does this.
    public init?(_ data: some Sequence<UInt8>) {
        let bytes = Array(data)
        guard bytes.count >= 12, bytes[0] == Frame.startOfFrame else { return nil }
        guard Frame.crc16Modbus(bytes[0...5]) == Frame.le16(bytes, 6) else { return nil }
        guard let routing = Routing(rawValue: Frame.le16(bytes, 4)) else { return nil }
        let storedLength = Frame.le16(bytes, 2)
        guard Int(storedLength) == bytes.count - 8 else { return nil }
        guard let kind = Kind(rawValue: bytes[8]) else { return nil }
        let payloadEnd = bytes.count - 4
        guard payloadEnd >= 11 else { return nil }
        guard Frame.crc32(Array(bytes[8..<payloadEnd])) == Frame.le32(bytes, bytes.count - 4) else { return nil }
        self.raw = bytes
        self.revision = bytes[1]
        self.routing = routing
        self.kind = kind
        self.seq = bytes[9]
        self.command = bytes[10]
        self.params = Array(bytes[11..<payloadEnd])
    }

    /// Whether bytes are one whole frame with both checksums right, whatever
    /// its type or routing. Tells an intact frame of an unknown type (0x36
    /// occurs in our captures) from one damaged on the way.
    static func checksumsHold(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 12, bytes[0] == startOfFrame,
              crc16Modbus(Array(bytes[0...5])) == le16(bytes, 6),
              Int(le16(bytes, 2)) == bytes.count - 8 else { return false }
        return crc32(Array(bytes[8..<(bytes.count - 4)])) == le32(bytes, bytes.count - 4)
    }

    /// If this frame is a response, its echoed request seq, result byte and
    /// body (the firmware prefixes every reply with those two bytes).
    public var response: Response? {
        guard kind == .response, params.count >= 2 else { return nil }
        return Response(echoedSeq: params[0], result: Result(rawValue: params[1]) ?? .failure, body: Array(params[2...]))
    }

    /// If this frame is a spontaneous event (type 0x30), its parsed shape.
    public var event: EventPacket? {
        guard kind == .event else { return nil }
        return EventPacket(frame: self)
    }

    /// If this frame is a historical-sync bookkeeping event (type 0x31),
    /// its parsed shape.
    public var historyEvent: HistoryEvent? {
        guard kind == .historyEvent else { return nil }
        return HistoryEvent(frame: self)
    }

    /// If this frame is a sensor data packet (type 0x2F), its parsed
    /// shape: ``DataPacket/historical(_:)`` for the 124-byte diary
    /// record, ``DataPacket/realTime(_:)`` for the 88-byte PPG waveform.
    public var dataPacket: DataPacket? {
        guard kind == .data else { return nil }
        return DataPacket(frame: self)
    }

    /// If this frame is a live realtime sample (type 0x28), its parsed shape.
    /// They arrive only after ``Strap/armRealtimeHR()``; the default live
    /// heart rate is ``Strap/onHeartRate``, from the standard 0x2A37.
    public var realtimeSample: RealtimeSample? {
        guard kind == .realtimeData else { return nil }
        return RealtimeSample(frame: self)
    }

    /// If this frame is a raw realtime record (type 0x2B), its parsed shape.
    /// These arrive only while the raw stream is armed (``Strap/armRawStream(members:)``).
    public var realtimeRawSample: RealtimeRawSample? {
        guard kind == .realtimeRawData else { return nil }
        return RealtimeRawSample(frame: self)
    }

    /// If this frame is a live step sample (type 0x29), its parsed shape.
    /// These arrive at 1 Hz only while live steps is armed
    /// (``Strap/toggleLiveSteps(on:)``).
    public var liveStepsSample: LiveStepsSample? {
        guard kind == .liveSteps else { return nil }
        return LiveStepsSample(frame: self)
    }

    /// Builds a fully framed COMMAND packet (app -> strap), CRCs and all.
    ///
    /// The payload (type + seq + code + params) is zero-padded to a 4-byte
    /// boundary, because the strap firmware rejects unaligned payloads.
    public static func build(command: UInt8, params: [UInt8] = [], seq: UInt8 = 0) -> [UInt8] {
        var payload: [UInt8] = [Kind.command.rawValue, seq, command]
        payload += params
        let pad = (4 - payload.count % 4) % 4
        payload += repeatElement(0x00, count: pad)
        var frame: [UInt8] = [startOfFrame, revision]
        frame += le16Bytes(UInt16(payload.count + 4))
        frame += le16Bytes(routing: .appToStrap)
        frame += le16Bytes(Frame.crc16Modbus(Array(frame[0...5])))
        frame += payload
        frame += le32Bytes(crc32(payload))
        return frame
    }

    // MARK: - CRCs

    /// CRC-16/MODBUS (reflected poly 0xA001, init 0xFFFF) over the frame
    /// header's first six bytes, stored little-endian at offsets 6-7.
    public static func crc16Modbus(_ bytes: some Sequence<UInt8>) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1 != 0) ? (crc >> 1) ^ 0xA001 : crc >> 1
            }
        }
        return crc
    }

    /// CRC-32 (zlib: init 0xFFFFFFFF, reflected, final XOR) over a payload,
    /// stored little-endian in the frame's last four bytes.
    public static func crc32(_ bytes: some Sequence<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1 != 0) ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    static func le16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    static func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(le16(bytes, offset)) | UInt32(le16(bytes, offset + 2)) << 16
    }

    static func le16Bytes(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }

    static func le16Bytes(routing: Routing) -> [UInt8] { le16Bytes(routing.rawValue) }

    static func le32Bytes(_ value: UInt32) -> [UInt8] {
        le16Bytes(UInt16(value & 0xFFFF)) + le16Bytes(UInt16(value >> 16))
    }
}

/// A parsed RESPONSE frame: the firmware's reply shape, unpacked.
///
/// Every reply the strap builds carries the request's sequence number echoed
/// back (so the app can match reply to request) and a result byte, then the
/// command's body.
public struct Response: Equatable, Sendable {
    /// The request's sequence number, echoed by the strap.
    public let echoedSeq: UInt8

    /// The result byte: failure, success, pending or unsupported.
    public let result: Frame.Result

    /// The command's body, after the echoed seq and result byte.
    public let body: [UInt8]

    /// Reads one byte from the body at `offset`, or nil if short.
    public func byte(_ offset: Int) -> UInt8? {
        offset < body.count ? body[offset] : nil
    }

    /// Reads a little-endian u16 from the body at `offset`, or nil if short.
    public func le16(_ offset: Int) -> UInt16? {
        guard offset + 1 < body.count else { return nil }
        return UInt16(body[offset]) | UInt16(body[offset + 1]) << 8
    }

    /// Reads a little-endian u32 from the body at `offset`, or nil if short.
    public func le32(_ offset: Int) -> UInt32? {
        guard offset + 3 < body.count else { return nil }
        return UInt32(body[offset]) | UInt32(body[offset + 1]) << 8
            | UInt32(body[offset + 2]) << 16 | UInt32(body[offset + 3]) << 24
    }

    /// Reads `length` bytes from the body at `offset`, or nil if short.
    public func bytes(_ offset: Int, _ length: Int) -> [UInt8]? {
        guard offset + length <= body.count else { return nil }
        return Array(body[offset..<offset + length])
    }
}
