# BedRemote — BLE Protocol Reference

This document describes the binary protocol used to communicate with Sleep Number FlexFit 2/3 and 360 adjustable bases over Bluetooth Low Energy. Everything here was discovered through BLE packet capture and reverse-engineering of the official Sleep IQ app. None of this comes from Sleep Number documentation.

> **Warning:** Sending unexpected commands to the bed can cause malfunction and may require a factory reset. Stick to the confirmed commands listed here and do not experiment with unknown function codes.

---

## BLE Transport

The bed exposes a single custom GATT service with two characteristics:

| Role | UUID suffix | Direction |
|------|-------------|-----------|
| RX (write) | `...FEE2` | Phone → Bed |
| TX (notify) | `...FEE1` | Bed → Phone |

Full service UUID: `FFFFD1FD-388D-938B-344A-939D1F6EFEE0`

BLE ATT MTU is 20 bytes. Longer frames are split into 20-byte chunks and written sequentially to the RX characteristic without response. The receiver reassembles them.

---

## MCR Frame Format

Every command and response is an MCR frame:

```
[16 16] [cmd] [func] [src_hi src_lo] [dst_hi dst_lo] [bed_hi bed_lo] [len_hi len_lo] [payload...] [crc_hi crc_lo]
```

| Field | Bytes | Notes |
|-------|-------|-------|
| Sync | 2 | Always `0x10 0x10` |
| Cmd | 1 | Channel selector — see table below |
| Func | 1 | Function code |
| Source | 2 | Zeroed (`00 00`) in outgoing frames from the app |
| Destination | 2 | Zeroed (`00 00`) in outgoing frames |
| Bed address | 2 | Device-specific; discovered at connect time |
| Length | 2 | Big-endian byte count of the payload |
| Payload | variable | Function-specific content |
| CRC | 2 | Fletcher-16 checksum over everything from Cmd through end of payload |

### Channel (Cmd byte)

| Cmd | Channel |
|-----|---------|
| `0x02` | Pump / air system |
| `0x42` | Foundation (head and foot actuators) |
| `0x72` | Device management |

### Side values

| Value | Bed side |
|-------|----------|
| `0x00` | Left side (MCR left = physical right when standing at foot of bed) |
| `0x01` | Right side (MCR right = physical left) |
| `0x0F` | Both sides |

---

## Confirmed Commands

These are the commands used in BedRemote today. All have been verified on FlexFit 2/3 and 360 hardware.

### Foundation (Cmd `0x42`)

#### ForceIdle — stop all foundation motion immediately
- **Func:** `2`
- **Payload:** none
- **Notes:** Fire-and-forget. Send this to stop the motor at any time.

#### SetPosition — move to absolute position
- **Func:** `17`
- **Payload (4 bytes):** `[head, 0x00, foot, 0x00]`
- **Range:** 0–100 (percent of full travel)
- **Notes:** Used by preset moves. By itself the bed moves to the target position. Works best combined with a motor-start command and keepalive polling (see the motion sequence below).

#### SetPositionTarget — held-motion direction frame
- **Func:** `17`
- **Payload (12 bytes, head raise/lower):** `[head_target, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]`
- **Payload (12 bytes, foot raise/lower):** `[0xFF, 0xFF, foot_target, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]`
- **head_target:** `0x64` (100) to raise, `0x00` to lower
- **Notes:** This is the frame sent while holding a raise/lower button. Works together with MotorStart and keepalive polling.

#### ReadFoundationStatus / keepalive poll
- **Func:** `18`
- **Keepalive byte:** `0x20` (important — other values do not sustain motion)
- **Response payload:** `[flags, leftHead, rightHead, leftFoot, rightFoot, ...]`
- **Notes:** Send this every ~800 ms while the motor is running to keep motion alive. The response gives current positions. A flags byte in the `0x62` family with zeroed positions indicates a lost-positioning fault (see Fault Detection below).

#### ActivatePreset
- **Func:** `21`
- **Payload (2 bytes):** `[preset_id, 0x00]`
- **Preset IDs:**

| ID | Name |
|----|------|
| 1 | Favorite |
| 2 | Read |
| 3 | Watch TV |
| 4 | Flat |
| 5 | Zero-G |
| 6 | Snore |

#### MotorStart
- **Func:** `25`
- **Payload (3 bytes):** `[0x01, 0x01, 0xFF]`
- **Notes:** Starts the foundation motor. Must be followed by a SetPositionTarget frame and then regular keepalive polls or the motor stops within about one second.

---

### Pump / Air System (Cmd `0x02`)

#### Init handshake
- **Func:** `0`
- **Payload:** `[0x00 × 8]`
- **Notes:** Sent once at connect time.

#### PumpForceIdle
- **Func:** `2`
- **Payload:** none

#### ReadPumpStatus
- **Func:** `18`
- **Payload:** none
- **Response:** Returns pump flags plus left/right Sleep Number setpoints and pumping flags. Does not return raw pressure data.

---

## Motion Sequence — How to Move the Bed

This is the complete sequence BedRemote uses for sustained head or foot movement:

1. **Send MotorStart** (`0x42/25`, payload `[01 01 FF]`) — wait for response.
2. **Send SetPositionTarget** (`0x42/17`, 12-byte payload with target direction) — wait for response.
3. **Poll every ~800 ms:** send ReadFoundationStatus (`0x42/18`) with keepalive byte `0x20`.
   - Read the position bytes from the response.
   - Stop polling when the position reaches the target.
4. **Send ForceIdle** (`0x42/2`) — fire-and-forget, no need to wait for a response.

**Key timing facts:**
- BLE round-trip (send + get response) is approximately 400 ms end-to-end.
- The 800 ms poll interval matches the timing used by the official Sleep IQ app.
- The bed will auto-stop if it receives no keepalive poll for more than about 2–3 seconds.
- Do not block between axes when moving multiple axes sequentially. Send ForceIdle as fire-and-forget and start the next motor+target sequence immediately.

---

## Fault Detection and Recovery

The bed can enter a lost-positioning state after a power interruption or if the motor fails to reach a limit switch during calibration. In this state, `ReadFoundationStatus` returns a `0x62` flags byte with zeroed position values.

**Fault signatures (treat as lost-positioning):**
- `62 00 00 00 00 00 00 00 00 00 00 00 00 00 00`
- `62 00 00 00 00 00 00 00 00 00 00 00 00 00 40`

**Not a fault (normal status on this hardware):**
- `42 ...` family — these appear during normal operation and do not indicate a fault.

**Recovery procedure:**
1. Send ActivatePreset Flat (`0x42/21`, payload `[04 00]`) to side `0x00`.
2. Send ActivatePreset Flat to side `0x01`.
3. Allow the bed to complete its return-to-flat / recalibration run uninterrupted.
4. Recovery is confirmed when `ReadFoundationStatus` returns `63 00 00 00 00 00 00 00 00 01 01 01 01 00 40` or similar with non-zero position bytes.

---

## Observed / Partially Decoded Commands

The following have been seen in packet captures but are not used by BedRemote today.

| Func | Channel | Notes |
|------|---------|-------|
| `3` | `0x42` | Foundation capability flags. Two different responses observed on left vs right side. Not used — risk of unwanted side effects. |
| `5` | `0x42` | Position read. Results were inconsistent in testing. |
| `22` | `0x02` | Returned stored preset-related data. Meaning not fully decoded. |
| `24` | `0x02` | Presence sensor. Always returned `00` in controlled tests on firmware `0.1.4d4` — not reliable. |
| `26` | `0x42` | Foundation capability block. Payload not decoded. |
| `34` | `0x02` | 15-byte system status block. Remained static between empty and occupied states. |
| `37` | `0x42` | Foundation system status. Returned `01 64 64 05 04 00 00` regardless of fault state in testing. |
| `97` | `0x02` | Chamber type / configuration. Stable response `01 00 01 00`. |

---

## Source Code Reference

- `SleepController/MCRProtocol.swift` — frame builder and parser
- `SleepController/BLEManager.swift` — connection management, sendAndWait, startNudge/stopNudge, motion control loops
- `SleepController/BedControlView.swift` — UI layer that calls the motion functions
