/// Synthetic record payloads for the record tests. Each builder fills a
/// zeroed payload with the attested values from the Dec 14 2026 night
/// capture (see HistoricalRecord / RealtimeRecord doc comments), so a
/// test that overrides one field is overriding one known-good value.
///
/// Frame offsets: a payload's byte 0 lands at frame offset 8 (the header
/// is 8 bytes), so `p[off - 8]` is frame offset `off`.
enum HistoricalTestBytes {
    /// A 112-byte historical record payload (frame offsets 8..119),
    /// defaulting to the golden two-RR night record's values.
    static func payload(
        recordIndex: UInt32 = 0x011A_045E,
        unixTime: UInt32 = 1_797_262_157,
        heartRate: UInt8 = 58,
        heartRateAlt: UInt8? = nil,
        rrCount: UInt8? = nil,
        rr1: UInt16 = 1027,
        rr2: UInt16 = 1008,
        motionIntensity: Float = 0.0085,
        gravity: (Float, Float, Float) = (-0.058, 1.001, 0.106),
        activity: UInt8 = 0,
        tempAux1: Int16 = 332,
        tempAux2: Int16 = 332,
        skinTemp: UInt16 = 3305,
        sleepByte: UInt8 = 0x01,
        spo2: UInt8 = 0,
        stepCounter: UInt16 = 0,
        subsecond: UInt16 = 0,
        headByte: UInt8 = 0
    ) -> [UInt8] {
        var p = [UInt8](repeatElement(0, count: 112))
        func put32(_ v: UInt32, _ off: Int) {
            for i in 0..<4 { p[off - 8 + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) }
        }
        func put16(_ v: UInt16, _ off: Int) {
            p[off - 8] = UInt8(v & 0xFF)
            p[off - 8 + 1] = UInt8(v >> 8)
        }
        func putFloat(_ v: Float, _ off: Int) { put32(v.bitPattern, off) }

        p[0] = 0x2F                                       // frame offset 8: type
        p[1] = 0x12                                       // frame offset 9: marker
        put32(recordIndex, 11)
        put32(unixTime, 15)
        put16(subsecond, 19)                              // @19-20
        p[21 - 8] = headByte                              // @21
        p[22 - 8] = heartRate
        let count = rrCount ?? (rr1 > 0 || rr2 > 0 ? 2 : 0)
        p[23 - 8] = count
        if count >= 1 { put16(rr1, 24) }
        if count >= 2 { put16(rr2, 26) }
        if count >= 3 { put16(950, 28) }
        if count >= 4 { put16(930, 30) }
        p[37 - 8] = heartRateAlt ?? heartRate             // @37 duplicates @22
        putFloat(motionIntensity, 41)
        putFloat(gravity.0, 45)
        putFloat(gravity.1, 49)
        putFloat(gravity.2, 53)
        put16(stepCounter, 57)
        p[63 - 8] = activity
        put16(UInt16(bitPattern: tempAux1), 69)
        put16(UInt16(bitPattern: tempAux2), 71)
        put16(skinTemp, 73)
        p[81 - 8] = sleepByte
        p[82 - 8] = spo2
        p[104 - 8] = 0x01                                 // the constant tail marker
        return p
    }
}

enum RealtimeTestBytes {
    /// A 76-byte real-time record payload (frame offsets 8..83),
    /// defaulting to burst 5 of the golden real-time fixture.
    static func payload(
        recordIndex: UInt32 = 0x011A_05CB,
        unixTime: UInt32 = 1_797_262_500,
        burstIndex: UInt16 = 5,
        baseCode: UInt32 = 192_456,
        deltas: [Int16]? = nil,
        motion: [UInt8] = [0, 0, 0, 0],
        rawPair: UInt16 = 0x347A
    ) -> [UInt8] {
        var p = [UInt8](repeatElement(0, count: 76))
        func put32(_ v: UInt32, _ off: Int) {
            for i in 0..<4 { p[off - 8 + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) }
        }
        func put16(_ v: UInt16, _ off: Int) {
            p[off - 8] = UInt8(v & 0xFF)
            p[off - 8 + 1] = UInt8(v >> 8)
        }
        p[0] = 0x2F                                       // frame offset 8: type
        p[1] = 0x1a                                       // frame offset 9: marker
        put32(recordIndex, 11)
        put32(unixTime, 15)
        put16(rawPair, 19)
        put16(burstIndex, 21)
        put32(baseCode, 23)
        let ds = deltas ?? [460, 426, 440, 389, 20, -822, -942, -786,
                            -570, -340, -111, -142, -211, -223, -73, -106,
                            38, 51, 167, 208, 267, 229, 291, 363]
        for (i, d) in ds.enumerated() {
            put16(UInt16(bitPattern: d), 27 + i * 2)
        }
        for i in 0..<4 { p[75 - 8 + i] = motion[i] }     // motion float @75-78
        return p
    }
}

/// Synthetic published-record payloads (markers 0x11 and 0x16), with
/// made-up-but-plausible values in the layout PublishedRecord's doc
/// comment describes.
enum PublishedTestBytes {
    /// A 228-byte filtered-ECG record payload (frame offsets 8..235; with
    /// the CRC32 the frame is the captured 240 bytes).
    /// The two padding bytes at frame offsets 0xea..0xeb stay zero,
    /// as in every captured frame.
    static func filteredEcgPayload(
        frameType: UInt8 = 0x2F,
        subCommand: UInt8 = 3,
        headWordA: UInt32 = 0x011A_0700,
        headWordB: UInt32 = 1_797_262_800,
        headWordC: UInt16 = 0,
        statusFlags: UInt16 = 0,
        statusBytes: [UInt8]? = nil,
        leadingWord: UInt16 = 0x1234,
        samples: [Int16]? = nil
    ) -> [UInt8] {
        var p = [UInt8](repeatElement(0, count: 228))
        func put32(_ v: UInt32, _ off: Int) {
            for i in 0..<4 { p[off - 8 + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) }
        }
        func put16(_ v: UInt16, _ off: Int) {
            p[off - 8] = UInt8(v & 0xFF)
            p[off - 8 + 1] = UInt8(v >> 8)
        }
        p[0] = frameType                                    // frame offset 8
        p[1] = 0x11                                         // frame offset 9: marker
        p[0xa - 8] = subCommand
        put32(headWordA, 0xb)
        put32(headWordB, 0xf)
        put16(headWordC, 0x13)
        put16(statusFlags, 0x15)
        let sb = statusBytes ?? [UInt8](repeatElement(0, count: 9))
        for (i, b) in sb.enumerated() { p[0x17 - 8 + i] = b }
        put16(leadingWord, 0x20)
        let ds = samples ?? (0..<100).map { Int16(truncatingIfNeeded: $0 * 7 - 300) }
        for (i, s) in ds.enumerated() { put16(UInt16(bitPattern: s), 0x22 + i * 2) }
        return p
    }

    /// A 176-byte revision-22 record payload (frame offsets 8..183; with
    /// the CRC32 the frame is the captured 188 bytes).
    static func revision22Payload(
        frameType: UInt8 = 0x2F,
        subCommand: UInt8 = 1,
        headWordA: UInt32 = 0x011A_0701,
        headWordB: UInt32 = 1_797_262_801,
        headWordC: UInt16 = 0x0016,
        blob: [UInt8]? = nil
    ) -> [UInt8] {
        var p = [UInt8](repeatElement(0, count: 176))
        func put32(_ v: UInt32, _ off: Int) {
            for i in 0..<4 { p[off - 8 + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) }
        }
        func put16(_ v: UInt16, _ off: Int) {
            p[off - 8] = UInt8(v & 0xFF)
            p[off - 8 + 1] = UInt8(v >> 8)
        }
        p[0] = frameType                                    // frame offset 8
        p[1] = 0x16                                         // frame offset 9: marker
        p[0xa - 8] = subCommand
        put32(headWordA, 0xb)
        put32(headWordB, 0xf)
        put16(headWordC, 0x13)
        let b = blob ?? [UInt8](repeatElement(0xAB, count: 163))
        for (i, byte) in b.enumerated() { p[0x15 - 8 + i] = byte }
        return p
    }
}

/// Synthetic raw-ECG (marker 0x10) payloads for the RawEcgRecord tests.
/// The defaults are the Dec 15 finger-on capture's first content frame
/// (sequence 4006961, sample count 245, sub-command 0x83); a test that
/// overrides one field is overriding one known-good value.
enum RawEcgTestBytes {
    /// A 1572-byte raw-ECG record payload (frame offsets 8..1579): the
    /// full 0x630-byte frame minus the 8-byte header and the CRC32.
    /// The 500-sample region packs each sample as 3 bytes, 18-bit
    /// signed [top-2][mid][low], and zero-pads past ``sampleCount``.
    static func payload(
        frameType: UInt8 = 0x2F,
        subCommand: UInt8 = 0x83,
        sequence: UInt32 = 4_006_961,
        unixTime: UInt32 = 1_797_300_084,
        headWordC: UInt16 = 29_163,
        statusFlags: UInt16 = 0,
        statusBytes: [UInt8]? = nil,
        sampleCount: UInt16 = 245,
        samples: [Int32]? = nil
    ) -> [UInt8] {
        var p = [UInt8](repeatElement(0, count: 1572))
        func put32(_ v: UInt32, _ off: Int) {
            for i in 0..<4 { p[off - 8 + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) }
        }
        func put16(_ v: UInt16, _ off: Int) {
            p[off - 8] = UInt8(v & 0xFF)
            p[off - 8 + 1] = UInt8(v >> 8)
        }
        p[0] = frameType                                    // frame offset 8
        p[1] = 0x10                                         // frame offset 9: marker
        p[0xa - 8] = subCommand
        put32(sequence, 0xb)
        put32(unixTime, 0xf)
        put16(headWordC, 0x13)
        put16(statusFlags, 0x15)
        let sb = statusBytes ?? [UInt8](repeatElement(0, count: 9))
        for (i, b) in sb.enumerated() { p[0x17 - 8 + i] = b }
        put16(sampleCount, 0x20)
        let ds = samples ?? (0..<245).map { Int32($0 * 37 % 5_000 - 2_500) }
        for (i, s) in ds.enumerated() {
            let v = UInt32(bitPattern: s) & 0x3_FFFF        // 18-bit two's complement
            p[0x22 - 8 + i * 3] = UInt8((v >> 16) & 0x03)
            p[0x23 - 8 + i * 3] = UInt8((v >> 8) & 0xFF)
            p[0x24 - 8 + i * 3] = UInt8(v & 0xFF)
        }
        return p
    }
}