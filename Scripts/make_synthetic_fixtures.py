#!/usr/bin/env python3
"""Generate the synthetic fixtures that ship with the Gosling package.

The four fixtures in Sources/Gosling/Fixtures/ that carry wearer health
data (real overnight captures) live in the gitignored PrivateFixtures/
folder instead. This script writes their synthetic twins: the same
decoded field layouts, the same attested golden values the decoders are
pinned against, but built byte-by-byte here so the public tree never
depends on a wearer's night.

Run it from the package root:

    python3 Scripts/make_synthetic_fixtures.py

Every frame is assembled from fields and its CRCs computed here (the
header carries CRC-16/MODBUS over its first six bytes; the payload
carries a zlib CRC-32 in its last four), so a layout change in the
script shows up as a decode failure in the tests, not as silent drift.
Each generated fixture carries "synthetic": true so a reader can tell
the twins from the originals.
"""

import json
import os
import struct
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, os.pardir, "Sources", "Gosling", "Fixtures")

# The strap's identity, as every hello reply reported it.
STRAP = {
    "serial": "0000000000",
    "firmware": "50.44.1.0",
    "batteryPercent": None,
    "locked": False,
}


def crc16_modbus(data):
    crc = 0xFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ 0xA001 if crc & 1 else crc >> 1
    return crc


def le16(value):
    return struct.pack("<H", value & 0xFFFF)


def le32(value):
    return struct.pack("<I", value & 0xFFFFFFFF)


def frame(payload, to_strap):
    """Assemble one wire frame: 8-byte header, payload, CRC32 tail.

    The payload is [type, seq, command, params...] exactly as it sits
    from frame offset 8. Routing mirrors the wire: 00 01 app -> strap,
    01 00 strap -> app. Both CRCs are computed here.
    """
    routing = [0x00, 0x01] if to_strap else [0x01, 0x00]
    header = [0xAA, 0x01] + list(le16(len(payload) + 4)) + routing
    header += list(le16(crc16_modbus(header[:6])))
    body = bytes(payload) + le32(zlib.crc32(bytes(payload)) & 0xFFFFFFFF)
    return " ".join(f"{b:02x}" for b in header + list(body))


def put32(value):
    return struct.pack("<I", value & 0xFFFFFFFF)


def put16(value):
    return struct.pack("<H", value & 0xFFFF)


def f32(value):
    """A little-endian float's bit pattern, as the wire carries it."""
    return struct.pack("<f", value)


def historical_record_payload(
    record_index,
    unix_time,
    heart_rate,
    rr_intervals,
    motion,
    gravity,
    temp_aux,
    skin_temp,
    sleep_byte,
    spo2,
    cmd_byte=0x82,
):
    """The 112-byte historical record (frame offsets 8..119).

    Field offsets are frame offsets, per the HistoricalRecord decode:
    the marker byte @9, sub-command @10, HR byte @22 with its duplicate
    @37, RR count @23, up to four little-endian u16 RR slots from @24,
    motion f32 @41, gravity f32s @45/49/53, activity @63, aux temps
    i16 @69/71, skin temp u16 @73, sleep byte @81 (stage in bits 4-5,
    movement in bits 0-1), SpO2 @82, and the constant tail marker
    0x01 @104.
    """
    p = bytearray(112)
    p[0] = 0x2F                                          # frame offset 8: type
    p[1] = 0x12                                          # frame offset 9: marker
    p[2] = cmd_byte                                      # frame offset 10
    p[3:7] = put32(record_index)                      # @11
    p[7:11] = put32(unix_time)                        # @15
    p[14] = heart_rate                                   # @22
    count = len(rr_intervals)
    p[15] = count                                        # @23
    for i, rr in enumerate(rr_intervals):
        p[16 + i * 2: 18 + i * 2] = put16(rr)            # @24..
    p[29] = heart_rate                                   # @37 duplicates @22
    p[33:37] = f32(motion)                               # @41
    p[37:41] = f32(gravity[0])                           # @45
    p[41:45] = f32(gravity[1])                           # @49
    p[45:49] = f32(gravity[2])                           # @53
    p[55] = 0                                            # @63 activity
    p[61:63] = put16(temp_aux)                           # @69
    p[63:65] = put16(temp_aux)                           # @71
    p[65:67] = put16(skin_temp)                          # @73
    p[73] = sleep_byte                                   # @81
    p[74] = spo2                                         # @82
    p[96] = 0x01                                         # @104 tail marker
    assert len(p) == 112
    return p


def realtime_record_payload(
    record_index, unix_time, burst_index, base_code, deltas, motion, subsecond
):
    """The 76-byte real-time record (frame offsets 8..83).

    The optical PPG burst: sub-second stamp u16 @19 (32,768ths), burst index u16 @21, base
    code u32 @23, then 24 little-endian i16 AC-coupled deltas from @27,
    and the motion intensity @75-78, a little-endian float32 (the same
    value as the historical record's @41; byte 78 is not heart rate).
    """
    p = bytearray(76)
    p[0] = 0x2F
    p[1] = 0x1A
    p[2] = 0x80                                          # frame offset 10
    p[3:7] = put32(record_index)
    p[7:11] = put32(unix_time)
    p[11:13] = put16(subsecond)
    p[13:15] = put16(burst_index)
    p[15:19] = put32(base_code)
    for i, delta in enumerate(deltas):
        p[19 + i * 2: 21 + i * 2] = put16(delta & 0xFFFF)
    p[67:71] = struct.pack("<f", motion)
    assert len(p) == 76
    return p


def raw_ecg_payload(sub_command, sequence, unix_time, head_word_c, sample_count, samples):
    """The 1572-byte raw-ECG record payload (marker 0x10).

    Head fields at frame offsets: sub-command @0xa, sequence @0xb,
    unix seconds @0xf, head word C @0x13. The 500-sample region packs
    each sample as three bytes, 18-bit signed [top-2][mid][low],
    zero-padded past sample_count; the 46-byte tail (@0x5fe..0x62b)
    ships raw.
    """
    p = bytearray(1572)
    p[0] = 0x2F                                          # frame offset 8: type
    p[1] = 0x10                                          # frame offset 9: marker
    p[2] = sub_command                                   # @0xa
    p[3:7] = put32(sequence)                             # @0xb
    p[7:11] = put32(unix_time)                           # @0xf
    p[11:13] = put16(head_word_c)                        # @0x13
    p[24:26] = put16(sample_count)                       # @0x20
    for i, sample in enumerate(samples):
        v = sample & 0x3_FFFF                            # 18-bit two's complement
        p[26 + i * 3] = (v >> 16) & 0x03
        p[27 + i * 3] = (v >> 8) & 0xFF
        p[28 + i * 3] = v & 0xFF
    assert len(p) == 1572
    return p


def filtered_ecg_payload(sub_command, head_word_a, head_word_b, samples):
    """The 228-byte filtered-ECG record payload (marker 0x11).

    Same head shape as the raw record (sub-command @0xa, head words
    @0xb/@0xf, head word C @0x13, status flags @0x15, nine status
    bytes @0x17, leading word @0x20), then 100 little-endian i16
    samples and two zero padding bytes, matching the capture's wire
    length (len field 0xe8 = 232 = payload + CRC).
    """
    p = bytearray(228)
    p[0] = 0x2F
    p[1] = 0x11
    p[2] = sub_command
    p[3:7] = put32(head_word_a)
    p[7:11] = put32(head_word_b)
    # Head word C, status flags and status bytes stay zero.
    p[24:26] = put16(0x1234)                             # @0x20 leading word
    for i, sample in enumerate(samples):
        p[26 + i * 2: 28 + i * 2] = put16(sample & 0xFFFF)
    assert len(p) == 228
    return p


def write_fixture(name, session, events):
    fixture = {
        "session": session,
        "strap": STRAP,
        "synthetic": True,
        "events": events,
    }
    path = os.path.join(FIXTURES, name + ".json")
    with open(path, "w") as f:
        json.dump(fixture, f, indent=2)
        f.write("\n")
    print(f"wrote {os.path.relpath(path)}")


def synthetic_historical_record():
    # The golden two-RR night record's values: HR 58 (duplicated @37),
    # RR 1027/1008 ms, still-night motion, 33.2 C aux temps, 33.05 C
    # skin temp, sleep byte 0x01 (awake, movement bit set).
    night = historical_record_payload(
        record_index=0x011A_0474,
        unix_time=1_797_262_157,
        heart_rate=58,
        rr_intervals=[1027, 1008],
        motion=0.0085,
        gravity=(-0.058, 1.001, 0.106),
        temp_aux=332,
        skin_temp=3305,
        sleep_byte=0x01,
        spo2=0,
    )
    # The no-beat record: HR byte 0 and RR count 0 mean "no beat
    # detected that second", which decodes to nil heart rate. Its
    # sleep byte 0x00 is awake with the movement bit clear.
    no_beat = historical_record_payload(
        record_index=0x011A_0475,
        unix_time=1_797_262_158,
        heart_rate=0,
        rr_intervals=[],
        motion=0.0085,
        gravity=(-0.058, 1.001, 0.106),
        temp_aux=332,
        skin_temp=3305,
        sleep_byte=0x00,
        spo2=0,
    )
    write_fixture(
        "synthetic-historical-record",
        "synthetic twin of the Dec 14 night capture",
        [
            {
                "direction": "rx",
                "cmd": "0x2f",
                "frame": frame(night, to_strap=False),
                "note": "night record WITH heartbeats: HR 58 (duplicated @37), RR 1027/1008 ms, gravity ~1.0 g, aux temps 33.2 C, skin temp 33.05 C, sleep byte 0x01 (awake, movement bit set).",
            },
            {
                "direction": "rx",
                "cmd": "0x2f",
                "frame": frame(no_beat, to_strap=False),
                "note": "no-beat record: HR byte 0 and RR count 0 decode to nil heart rate, sleep byte 0x00 is awake with the movement bit clear.",
            },
        ],
    )


# The 24 AC-coupled deltas of the golden burst-5 pulse: rise, fall to
# -942 (the trough), recovery.
BURST5_DELTAS = [460, 426, 440, 389, 20, -822, -942, -786,
                 -570, -340, -111, -142, -211, -223, -73, -106,
                 38, 51, 167, 208, 267, 229, 291, 363]
# Burst 1 of the golden capture, with its own sub-second stamp at @19-20
# (0x4000 where burst 5 carries 0x347A).
BURST1_DELTAS = [1080, 524, 61, 687, 1546, 1296, 1520, -343, -342,
                 -342, -250, -244, -242, -1406, -378, -896, -198,
                 -77, -13, -77, -230, -14, -77, -262]


def synthetic_realtime_ppg():
    burst5 = realtime_record_payload(
        record_index=0x011A_05CB,
        unix_time=1_797_262_500,
        burst_index=5,
        base_code=192_456,
        deltas=BURST5_DELTAS,
        motion=0.01,
        subsecond=0x347A,
    )
    burst1 = realtime_record_payload(
        record_index=0x011A_05CB - 100,  # 100 s earlier
        unix_time=1_797_262_400,
        burst_index=1,
        base_code=364_286,
        deltas=BURST1_DELTAS,
        motion=0.02,
        subsecond=0x4000,
    )
    write_fixture(
        "synthetic-realtime-ppg",
        "synthetic twin of the Dec 14 night optical bursts",
        [
            {
                "direction": "rx",
                "cmd": "0x2f",
                "frame": frame(burst5, to_strap=False),
                "note": "real-time PPG burst 5: base code 192456, 24 AC-coupled deltas, motion 0.01 at @75-78, sub-second stamp @19-20 = 0x347A (0.41 s).",
            },
            {
                "direction": "rx",
                "cmd": "0x2f",
                "frame": frame(burst1, to_strap=False),
                "note": "real-time PPG burst 1: sub-second stamp @19-20 = 0x4000 (0.50 s).",
            },
        ],
    )


SLEEP_AWAKE = 0x00   # stage 0 (awake), movement bit clear
SLEEP_STILL = 0x10   # stage 1 (still)
SLEEP_ASLEEP = 0x20  # stage 2 (asleep)
SLEEP_UP = 0x30      # stage 3 (up)


def synthetic_sleep_stages():
    # Six records against the wearer's written-down lights-out: awake
    # and still in bed, then asleep after lights-out, then the morning
    # "up" blip. All still (< 0.05 motion), all carrying heartbeats.
    schedule = [
        (1_797_305_100, SLEEP_AWAKE, 59, 0, "in bed awake before lights-out"),
        (1_797_305_772, SLEEP_STILL, 59, 0, "in bed, still"),
        (1_797_310_635, SLEEP_ASLEEP, 59, 20, "asleep after lights-out; SpO2 byte 20, a status code and not a percentage"),
        (1_797_310_665, SLEEP_ASLEEP, 59, 100, "asleep; SpO2 100 percent"),
        (1_797_312_300, SLEEP_ASLEEP, 59, 0, "mid-night"),
        (1_797_323_580, SLEEP_UP, 59, 0, "the morning up blip"),
    ]
    events = []
    for i, (unix_time, sleep_byte, hr, spo2, note) in enumerate(schedule):
        payload = historical_record_payload(
            record_index=0x011A_0600 + unix_time - schedule[0][0],
            unix_time=unix_time,
            heart_rate=hr,
            rr_intervals=[1027, 1008],
            motion=0.0103,
            gravity=(0.0, 1.0, 0.0),
            temp_aux=332,
            skin_temp=3305,
            sleep_byte=sleep_byte,
            spo2=spo2,
            cmd_byte=0x80,
        )
        events.append({
            "direction": "rx",
            "cmd": "0x2f",
            "frame": frame(payload, to_strap=False),
            "note": note,
        })
    write_fixture(
        "synthetic-sleep-stages",
        "synthetic twin of the Dec 15 overnight sleep-stage capture",
        events,
    )


def synthetic_ecg():
    # The hello exchange, then the finger-on ECG capture's shapes: a
    # zero-sample 0x10 frame (the AFE buffer had not filled), a content
    # 0x10 frame (245 samples, mid-buffer catch), and a 0x11
    # filtered-ECG frame.
    # Payload is [0x23, 0x00, 0x91, 0x03]; the frame() helper computes the
    # CRC32 tail itself (the captured hello's 2d 35 90 62), so the payload
    # must NOT carry CRC bytes.
    hello_cmd = frame([0x23, 0x00, 0x91, 0x03], to_strap=True)

    # The hello reply, byte-shaped like the capture's: echoed seq,
    # result success, then the strap's identity block (firmware u32,
    # uptime, serial, version hash, signature, build tail).
    serial = b"0000000000"
    # The firmware's version hash, then the strap signature. The signature
    # is unique to one strap, so it is zeroed like the serial.
    version_hash = b"2ae1cf7e8609b7cbe4ab5db9"
    signature = b"0" * 30
    reply_params = (
        [0x00, 0x01]                                     # echoed seq, success
        + [0x03, 0xBC, 0x01, 0x00, 0x00, 0x00,
           0x37, 0xA1, 0x20, 0x6B, 0xEB, 0x11, 0x00, 0x00]  # firmware/uptime block
        + list(serial) + [0x00] + list(version_hash + signature)
        + [0x0D] + [0x00] * 11
        + [0x32, 0x2C, 0x01] + [0x00] * 4
        + [0x0C] + [0x00] * 3 + [0x01] + [0x00] * 8
    )
    hello_reply = frame([0x24, 0x1D, 0x91] + reply_params, to_strap=False)

    zero_frame = raw_ecg_payload(
        sub_command=0x83,
        sequence=4_006_905,
        unix_time=1_797_300_084,
        head_word_c=21_626,
        sample_count=0,
        samples=[],
    )
    content_samples = [20591, 76328, 88115, 88159, 86061] + [0] * 240
    content_frame = raw_ecg_payload(
        sub_command=0x83,
        sequence=4_006_961,
        unix_time=1_797_300_140,
        head_word_c=29_163,
        sample_count=245,
        samples=content_samples,
    )
    filtered_frame = filtered_ecg_payload(
        sub_command=0x80,
        head_word_a=4_006_905,
        head_word_b=1_797_300_084,
        samples=[0] * 100,
    )
    write_fixture(
        "synthetic-ecg",
        "synthetic twin of the Dec 15 finger-on ECG capture",
        [
            {"direction": "tx", "cmd": "0x91", "frame": hello_cmd, "note": "hello"},
            {"direction": "rx", "cmd": None, "frame": hello_reply, "note": "hello reply"},
            {
                "direction": "rx",
                "cmd": None,
                "frame": frame(zero_frame, to_strap=False),
                "note": "raw ECG frame with an empty sample region: the AFE buffer had not filled yet",
            },
            {
                "direction": "rx",
                "cmd": None,
                "frame": frame(content_frame, to_strap=False),
                "note": "raw ECG content frame: 245 samples, zero padding past the count",
            },
            {
                "direction": "rx",
                "cmd": None,
                "frame": frame(filtered_frame, to_strap=False),
                "note": "filtered-ECG frame (marker 0x11): head, zero status block, 100 zero samples",
            },
        ],
    )


if __name__ == "__main__":
    synthetic_historical_record()
    synthetic_realtime_ppg()
    synthetic_sleep_stages()
    synthetic_ecg()