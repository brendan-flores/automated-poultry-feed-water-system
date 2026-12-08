# CoopControl — Local-First Command Architecture

## Second-Pass Review and Corrected Specification

**Status:** Review draft for architecture review (ChatGPT / project owner). This is a specification, not an implementation task and not an instruction to begin coding.

**Date:** 2026-12-08

**Baseline reviewed:** `docs/investigation/local-first-command-architecture.md` (the "original report"), the current working tree (including uncommitted local-monitoring work), the installed Arduino-ESP32 3.3.12 / ESP-IDF 5.5.5 headers and libraries, the ESP-IDF 5.5.x NVS sources, and the built partition and firmware artifacts.

**Scope discipline:** No firmware source, Flutter source, Supabase migration/schema, `platformio.ini`, or partition configuration was modified. No device was flashed or erased. The only repository change produced by this review is this document. A `platformio run` was executed to measure the current image; it changed only build output under `.pio/`.

### Evidence standard

This review separates four kinds of statement:

| Kind | How it is marked | Example |
|---|---|---|
| **Verified** | "verified", plus a file/line, header, artifact, or upstream source | `Preferences.putBytes()` returns `0` on failure (`Preferences.cpp` lines 285-301) |
| **Derived** | "calculated", or a stated assumption with the arithmetic shown | 2,272 B = 32 B header + 2,048 B records + 192 B high-water |
| **Recommended** | "must", "should", "recommended", or a normative table | Use direct `nvs_*` calls for the journal |
| **Owner decision** | "owner decision", or a `D-xx` reference to Section 15 | D-01 partition layout |

Where a sentence could be read more than one way, the surrounding section states which kind it is. No recommendation in this document has been implemented. Where the original report is correct, this review says so; where it is wrong or unsupported, it is corrected directly.

---

## 1. Executive Summary

The original report reached the right high-level conclusion: the product has no working local command path, the cloud command path is unauthorised and non-functional, and the existing journal cannot safely support locally originated commands. Journal v2 is still the correct first firmware foundation.

The original Journal v2 specification, however, is **not safe to implement as written**. The defects are not cosmetic:

1. The CRC excludes header bytes 16-31, which contain the slot count, grant count, flags, and the key high-water count. Corrupting or flipping those bytes can change how many records and high-water entries the firmware trusts.
2. The "request fingerprint" is a CRC32 of the raw body only. It does not bind the command ID, application key, sequence, transport path, or device. It is an accidental-error check, not a duplicate-request identity.
3. The A/B algorithm silently falls back to an older snapshot, and starts empty if both snapshots are invalid. Either path can lose the newest command ID and regress the sequence high-water, which re-opens replay of a command that was already admitted.
4. A status `GET` clears the local acknowledgement obligation, and a retention TTL can also auto-acknowledge. A status read is not proof that the application received and recorded the terminal result.
5. The reboot policy is ambiguous in places and the e-stop design conflates authorisation with persistence. The current firmware journals `EXECUTING` before calling `emergencyStop()`, and reports an unjournaled stop with `executed=true`, which can be read as durable success.
6. Advisory offline grant expiry is unsafe on a device with no battery-backed RTC. A power cycle resets `time()` to the epoch, so expiry can be bypassed by removing power; sequence numbers do not solve expiry or revocation.
7. `Preferences.putBytes()` returns only `0` or `len`; it discards the `esp_err_t`. The proposed distinct handling of `ESP_ERR_NVS_REMOVE_FAILED` versus other failures is impossible through `Preferences`.
8. The transport rules allow a status reconciliation for a local command to consult Supabase, even though a local-only command has no cloud row. That contradicts the "one command, one transport" rule.
9. The proposed partition layout is valid on paper, but it leaves the journal in the shared 20 KB NVS partition alongside PHY/Wi-Fi data. The capacity is marginal under real NVS page and garbage-collection behaviour, and the actual flash chip has not been identified because no board is connected.

The corrected design keeps the staged direction but changes the journal contract, recovery behaviour, acknowledgement protocol, e-stop ordering, clock policy, enrollment model, transport state machine, and Stage 1 scope. The most important new rule is:

> **A journal that cannot prove its own newest committed generation is not allowed to admit ordinary commands.** It enters an explicit command-admission lockout, preserves authenticated e-stop and serial `s`, and requires an explicit recovery action that also rotates application grants.

That rule is what turns A/B storage from "two copies that usually work" into an auditable replay-prevention system.

### 1.1 Corrections at a glance

| Area | Original report | Corrected requirement |
|---|---|---|
| CRC | CRC32 over `[0..11]` and `[32..total)` | CRC-32/ISO-HDLC over the entire snapshot with the CRC field zeroed; known-answer test; explicit little-endian serialisation |
| Request identity | CRC32 of raw body | Full SHA-256 over the canonical signed request, including ID, key, sequence, timestamp, method, path, and body hash |
| Record | 128 B, no command type, 36-byte text UUID, no grant serial or clock flag | 128 B fixed record with binary UUID, 16-byte key ID, 32-byte fingerprint, type, origin, state, result, flags, sequence, grant serial, timestamps, reason code/text |
| Sequence high-water | 8 x 12 B, no lifecycle | 8 x 24 B entries with key ID, high-water, grant serial; tombstones retained; exhaustion and rotation rules defined |
| A/B recovery | Higher valid snapshot; empty start if both invalid | Two snapshots plus a commit head; boot requires head and a valid snapshot at or above it; otherwise lockout, never silent fallback |
| NVS access | `Preferences.putBytes()` | Direct `nvs_*` calls so `REMOVE_FAILED`, `NOT_ENOUGH_SPACE`, and commit failures are distinguishable |
| Local ack | GET or TTL clears obligation | Explicit authenticated `POST /v1/commands/{id}/ack`; GET never mutates; unacked terminal records are never evicted |
| Reboot | QUEUED -> not executed; EXECUTING -> uncertain (stated, but contradicted by "fresh 202" wording) | Same rule, made normative and exhaustive; a retry that may have persisted is never freshly admitted |
| E-stop | Bypass admission, stop even if journal fails | Authenticate first, stop before journaling, dedicated priority path, `durable:false` when not recorded, serial `s` independent |
| Clock/expiry | Advisory expiry when unsynced | Fail closed for ordinary actuating commands when time is not trusted; e-stop exception defined; owner approval required |
| Enrollment | Two mechanisms mentioned | One physical enrollment ceremony binding account, device public key, and app grant; separate cloud JWT and grant-signing roots |
| Transport | Local primary; reconcile via cloud | Local-only commands never create or consult a cloud row; ambiguous sends reconcile only on the selected transport |
| Partition | 1.875 MB A/B slots, 128 KB SPIFFS | Layout is arithmetically valid; verify flash ID first, and prefer a dedicated 128 KB NVS journal partition instead of unused SPIFFS |
| Stage 1 | "Zero new endpoints, zero crypto, zero behaviour change" | Journal trust state, lockout/recovery, direct NVS, head record, explicit ack model, and partition prerequisite are part of Stage 1 |

### 1.2 What must be decided before Stage 1 is scheduled

The corrected design exposes four owner decisions that gate Stage 1 scheduling: partition/journal storage (D-01), clock policy (D-02), recovery semantics and grant rotation (D-03), and e-stop behaviour when grant validity is uncertain (D-04). A fifth decision, device-key protection (D-05), must be recorded before any device identity is generated or production enrollment begins. All are listed with options in Section 15. Stage 1 can be specified now; it should not be assigned until D-01 through D-04 are recorded.

---

## 2. Verified Flaws in the Original Specification

This section lists defects found by re-reading the original report against the current tree and the installed framework. "Verified" means the code or source text was inspected. "Impact" states why the defect matters.

### 2.1 Summary table

| ID | Original claim / omission | Finding | Evidence | Impact |
|---|---|---|---|---|
| F-01 | CRC32 covers `[0..11]` and `[32..total)` with the CRC field zeroed | Header bytes 16-31 (slot count, grant count, flags, high-water count, reserved) are not covered | Original report §8.2, lines 364-397 | Corrupted metadata can change parsing/trust without CRC failure |
| F-02 | Body fingerprint is CRC32 of the raw body | Not a security identity; does not bind ID, key, sequence, timestamp, method, path, or device | Original report §8.2, line 392; §7.5 | Duplicate-ID validation can be forged or confused; wrong retry semantics |
| F-03 | 128 B record with 36-byte text UUID and reason | No command type, grant serial, clock-state flag, ack timestamps, or explicit serialisation rules | Original report §8.2, lines 381-393 | Cannot reliably report or diagnose after reboot; no acks bound to the exact request/grant |
| F-04 | 4 grants but 8 high-water entries; 8-byte key ID | Relationship is unexplained; no tombstone, rotation, replacement, or exhaustion policy | Original report §8.2, line 395 | Replay protection can silently reset on key rotation or table pressure |
| F-05 | If neither snapshot is valid, start empty; if one is valid, use it | Silent fallback can lose the newest committed admission and regress the sequence high-water | Original report §8.3, line 402; §9.2 line 481 | Replay of an already-admitted command; duplicate prevention is no longer trustworthy |
| F-06 | Generation alone selects the active snapshot | Cannot distinguish "newest was never committed" from "newest committed snapshot was lost/corrupt" | Original report §8.3 | Without a separate commit marker, fallback is undetectable |
| F-07 | "If NVS reports `ESP_ERR_NVS_REMOVE_FAILED`, ... keep in RAM unverified" | `Preferences.putBytes()` returns `0` for both `nvs_set_blob` and `nvs_commit` errors and exposes no error code | `Preferences.cpp` lines 285-301 (verified) | The specified differentiated handling cannot be implemented through Preferences |
| F-08 | Local ack clears when the app retrieves a terminal status via GET | A GET is not proof of receipt; proxies can retry it; the app can crash after reading; no key/result binding | Original report §8.5, line 430 | Terminal result can be discarded before the app records it |
| F-09 | Local retention TTL also makes a record acked/evictable | TTL auto-ack loses the delivery obligation without application acknowledgement | Original report §8.5, line 430 | App offline beyond retention sees "unknown", not the real terminal result; operationally unsafe |
| F-10 | QUEUED reboot -> NOT_EXECUTED, but a retry after failed admission may get "a fresh 202" | Contradictory admission semantics; a retry that may have persisted could be re-admitted | Original report §8.3, line 404; §9.1, line 462; §9.3, line 494 | Potential duplicate execution after an ambiguous NVS failure |
| F-11 | E-stop bypasses admission and executes even when persistence fails | Authorisation and persistence are conflated; current code journals before stopping; unjournaled stop reports `executed=true` | `main.cpp` `handleQueuedCommand` (verified, current lines 954-1005); original §9.3 | A stop can be delayed by NVS; a client can read an unjournaled stop as durable success |
| F-12 | Advisory grant expiry when NTP is unsynced | No battery RTC; `time()` resets to the epoch; NTP is unauthenticated; power cycling bypasses expiry | `main.cpp` `configTime` at setup/loop; `time_synced` checks; sdkconfig; original U-02 | Expired or revoked credentials can remain usable indefinitely offline |
| F-13 | If a 202 is not received but the request may have arrived, "reconcile (GET then cloud)" | A local-only command has no Supabase row; cloud lookup is undefined and violates one-transport | Original report §6.2, line 226; §9.1 | The app can create or consult a phantom cloud command, or switch transports after bytes were sent |
| F-14 | 2,176 B blob fits in one 4 KB NVS page; two blobs use two pages, "leaving room" | Arithmetic is close but ignores 2-entry blob overhead, head, grants, namespace entries, one reserved GC page, and PHY/Wi-Fi NVS use | `nvs.h`, IDF 5.5.5 `nvs_constants.h`, `nvs_pagemanager.cpp` (verified); original §12.5 | Marginal capacity and fragmentation; safety-critical writes can fail when the partition is full |
| F-15 | Migration is "lossless and reversible by firmware rollback" | Once v2 admits commands, the retained v1 blob is stale; rolling back loses v2 history | Original report §8.1, §8.4 | Rollback can replay or lose commands; the claim is false |
| F-16 | "Crypto is already in the image", so signing support is only glue | True for mbedTLS symbols, but firmware uses `setInsecure()` and the publishable/anon key; flash/NVS encryption is off | `firmware.map` symbols; `main.cpp` `setInsecure()`; sdkconfig `CONFIG_SECURE_FLASH_ENC_ENABLED` not set | A device JWT or device private key is not protected against LAN MITM or physical flash read |

### 2.2 The most serious defects, explained

#### F-05/F-06: A/B without a commit head is not replay-safe

The original boot rule is "choose the valid snapshot with the higher generation". That is correct only while both snapshots are intact. If the newest snapshot is corrupted, the older one is still valid, so the firmware would silently select older state. The lost state can include:

- the most recently admitted command ID;
- the sequence high-water for an application key;
- the fact that an e-stop was journaled but not yet acknowledged.

A lost high-water means the device can accept a replayed request with a sequence number that was already used. The old command ID may be gone, so the duplicate check cannot catch it. The physical result can be a second feed or a second pump action.

The original report acknowledges the risk in the reboot matrix ("newest possibly lost", "all prior IDs unknown; sequence hwm lost") but then treats it as a documented limitation. For a command journal that is supposed to be the replay-prevention authority, that is not acceptable. The correction is a third, small commit record (the "head") that records the generation, slot, and CRC of the newest committed snapshot. If the head is missing or points to invalid data, the device cannot prove the newest generation and must lock ordinary admission.

#### F-08/F-09: a status read is not an acknowledgement

The original design says `local_delivery_pending` clears when the app retrieves a terminal status, or when the retention TTL expires. Both are unsound:

- HTTP GET is idempotent and can be retried by the client, a proxy, or an operator tool. A successful response proves that bytes were written to a socket, not that the application parsed, persisted, and displayed the result.
- The app can crash after reading the response but before committing its outbox state.
- The GET is not bound to the application key that issued the command. A different authorised key could read the status and clear another app's obligation.
- A TTL cannot distinguish "the app is offline" from "the app received and recorded the result". It converts an unknown delivery into an implicit success.

The corrected protocol uses an explicit, signed, idempotent acknowledgement bound to the command ID, the application key, and the exact terminal result. GET remains a read-only query.

#### F-11: e-stop authorization and durability are different questions

The current firmware does this (verified):

1. Allocates a journal slot.
2. Writes the record as `JOURNAL_EXECUTING`.
3. If that NVS write fails, it still calls `emergencyStop()`, sets `executed = 1`, and sends a result with `executed=true` and a reason saying "not durably recorded".
4. Only after the journal write succeeds does it call `executeCommandType()`; for `emergency_stop`, that calls `emergencyStop()`.

That ordering makes the physical stop wait for NVS. It also reports a successful execution for a record that may not exist after reboot. The reason text says it is not durable, but any client that keys off `executed` can misread it.

The corrected design separates:

- **Authorisation:** signature, known application key, grant validity under the selected clock policy, permission, revocation. No valid authorisation means no network-triggered stop.
- **Persistence:** best-effort durable record after the stop. If it fails, the response says `durable:false` and never `202 accepted`.
- **Safety:** the stop itself is executed before the journal write, through a dedicated priority path, so NVS latency cannot delay it.

Serial `s` remains an independent, unauthenticated local stop.

#### F-12: advisory expiry is a power-cycle bypass

The ESP32 has no battery-backed RTC in this design. `time()` is meaningful only after NTP sync. After a power loss, `time()` is at the epoch until NTP succeeds. An "advisory" policy that ignores expiry when the clock is unsynced means an attacker (or an ordinary power interruption) can make an expired grant valid again by removing power. NTP is also unauthenticated on the LAN, so a local attacker can shift time.

Sequence numbers protect against replay of an old signed request. They do not prove that a grant is still valid, and they do not propagate revocation. Expiry, revocation, and anti-replay are three different mechanisms.

#### F-14: the 20 KB NVS partition is marginal, not comfortable

The verified NVS geometry is:

- page size 4096 B;
- 32 B per entry, 126 entries per page (64 B page header + bitmap);
- a blob consumes 2 overhead entries plus 1 entry per 32 bytes;
- `available_entries` reserves one full page for garbage collection;
- a partition must retain at least one free page at all times;
- a multi-page blob may span pages, but it consumes whole pages and increases fragmentation.

For a 2,272 B snapshot: 71 data entries + 2 overhead = 73 entries. Two snapshots = 146 entries. A 24 B head = 3 entries. Four grants at roughly 120-160 B each = 6-7 entries each, about 28. Namespaces and Wi-Fi/PHY data consume more. On a 20 KB partition there are 630 total entries; `available_entries` reports 504 because one page is reserved. Roughly 180 entries are live, leaving about 324 available. That fits at rest, but every snapshot update needs a contiguous run (or a multi-page chunk sequence) and garbage collection needs somewhere to copy live entries. Under fragmentation this is not a comfortable margin for the only record that prevents duplicate actuation.

The correction is to put the journal in a dedicated NVS partition, preferably the unused 128 KB SPIFFS region, rather than sharing the 20 KB default NVS with PHY calibration and Wi-Fi state.

---

## 3. Corrected Journal v2 Structure

### 3.1 Design rules

1. **No compiler-dependent layout.** Every field is written and read at a fixed offset with an explicit little-endian encoding. No `memcpy` of a C struct, no `#pragma pack` assumption, no padding bytes that are not explicitly defined.
2. **Full-snapshot integrity.** One CRC covers the entire snapshot, including header metadata, records, high-water table, reserved bytes, and padding.
3. **No partial trust.** If the snapshot CRC or any invariant fails, the whole snapshot is invalid. The firmware never uses individual records from a snapshot that failed validation.
4. **Single writer.** Only `loopTask` mutates the journal. HTTP handlers and the cloud task communicate through queues; they never open the NVS journal handle.
5. **Explicit trust state.** Journal state is `VIRGIN`, `TRUSTED`, or `LOCKED`. Only `TRUSTED` admits ordinary commands.
6. **Bounded size.** The snapshot is a fixed 2,272 B. The format version, record size, and record count are in the header and must match exactly.
7. **No command body storage.** Commands in this firmware are parameterless (`feed_now`, `emergency_stop`, `reset_faults`, `tare_scale`). The SHA-256 request fingerprint binds the exact request; replaying the full body is unnecessary because the journal is not a deferred-execution queue and never re-executes after reboot.
8. **Monotonic facts survive eviction.** The sequence high-water table is part of the snapshot and is independent of record slots. Evicting a record never erases its key's high-water.

### 3.2 Snapshot layout

| Region | Offset | Size | Contents |
|---|---:|---:|---|
| Header | 0 | 32 B | Magic, version, sizes, generation, CRC, high-water count, flags |
| Records | 32 | 2,048 B | 16 records x 128 B |
| High-water table | 2,080 | 192 B | 8 entries x 24 B |
| **Total** | | **2,272 B** | Fixed for format version 2 |

The snapshot is stored as one NVS blob under a slot key. A/B snapshots plus a separate head record are used; see Section 5.

### 3.3 Header (32 B)

All multi-byte integers are little-endian.

| Offset | Size | Field | Requirement |
|---:|---:|---|---|
| 0 | 4 | `magic` | ASCII `CCJ2` (`0x43 0x43 0x4A 0x32`) |
| 4 | 2 | `format_version` | `2`; any other value is invalid |
| 6 | 2 | `header_size` | `32` |
| 8 | 2 | `total_size` | `2272`; must equal the format constant |
| 10 | 1 | `record_size` | `128` |
| 11 | 1 | `record_count` | `16` |
| 12 | 8 | `generation` | Unsigned 64-bit; strictly increases on every successful snapshot write; never zero; never wraps |
| 20 | 4 | `crc32` | CRC-32/ISO-HDLC over the entire 2,272 B snapshot with this field zeroed; see Section 4 |
| 24 | 1 | `hwm_count` | Number of valid high-water entries, `0..8` |
| 25 | 1 | `flags` | bit 0: migrated from v1; bits 1-7 reserved, zero |
| 26 | 1 | `hwm_capacity` | `8` |
| 27 | 1 | `reserved0` | Zero |
| 28 | 4 | `reserved1` | Zero |

`hwm_count` and `hwm_capacity` are covered by the CRC. A value outside the defined range invalidates the snapshot.

### 3.4 Record (128 B)

An empty slot has an all-zero `command_id`. A non-empty slot must have a non-zero ID, a valid type/origin/state/result combination, and zero reserved bytes.

| Offset | Size | Field | Notes |
|---:|---:|---|---|
| 0 | 16 | `command_id` | UUID as 16 raw bytes, RFC 4122 network order. Canonical lowercase text is parsed on input; binary is stored. All-zero means empty. |
| 16 | 16 | `key_id` | Application grant key that signed the request. Non-zero for local commands and for cloud commands that carry an app-signed envelope. Zero only for migrated v1 cloud records with no app signature. |
| 32 | 32 | `request_fingerprint` | SHA-256 of the canonical signed request; see Section 4.3. Zero is not allowed for a non-empty record. |
| 64 | 1 | `command_type` | 1 `feed_now`, 2 `emergency_stop`, 3 `reset_faults`, 4 `tare_scale` |
| 65 | 1 | `origin` | 1 local, 2 cloud |
| 66 | 1 | `state` | 1 queued, 2 executing, 3 result |
| 67 | 1 | `result` | 0 none, 1 accepted, 2 rejected, 3 not_executed, 4 uncertain |
| 68 | 2 | `flags` | bit 0 e-stop; bit 1 clock synced at admission; bit 2 local ack pending; bit 3 cloud ack pending; bit 4 uncertain already reported; bits 5-15 zero |
| 70 | 2 | `reason_code` | Enum; 0 none; see 3.4.1 |
| 72 | 4 | `sequence` | Application key sequence. Populated for any app-signed command (local or cloud); zero only for migrated/legacy cloud records. |
| 76 | 4 | `grant_serial` | Serial of the grant that authorised the command. Populated for app-signed commands on either transport; zero only for migrated/legacy records. |
| 80 | 4 | `admitted_at` | UTC epoch seconds, 0 if the clock was untrusted at admission |
| 84 | 4 | `result_at` | UTC epoch seconds, 0 if unknown/untrusted |
| 88 | 4 | `ack_at` | UTC epoch seconds of the last obligation-clearing ack, 0 if none |
| 92 | 4 | `grant_expires_at` | Grant `not_after` at admission, 0 if no grant applies |
| 96 | 4 | `reserved0` | Zero |
| 100 | 28 | `reason_text` | ASCII, NUL-padded; truncated at 27 characters plus NUL; never parsed for control flow |

#### 3.4.1 Reason codes

The code is authoritative; the text is diagnostic only.

| Code | Name | Meaning |
|---:|---|---|
| 0 | `none` | No terminal reason recorded |
| 1 | `accepted` | Accepted by the firmware state machine |
| 2 | `unsupported_type` | Command type not supported |
| 3 | `precondition_failed` | State machine rejected the command (e.g., fault, already feeding) |
| 4 | `journal_full` | No slot available; command not admitted |
| 5 | `nvs_write_failed` | Persistence failed; command not durably admitted |
| 6 | `reboot_before_start` | Boot found `queued`; no physical action started |
| 7 | `reboot_during_execution` | Boot found `executing`; outcome cannot be proven |
| 8 | `result_persist_failed` | Result computed but not durably stored |
| 9 | `estop_executed_unjournaled` | Stop executed but not durably recorded |
| 10 | `grant_expired` | Authorisation rejected under trusted time |
| 11 | `grant_revoked` | Grant revoked |
| 12 | `sequence_replay` | Sequence not greater than high-water |
| 13 | `id_mismatch` | Same ID with a different fingerprint |
| 14 | `clock_untrusted` | Actuating command rejected because time is not trusted |
| 15 | `operator_cleared` | Record cleared by explicit recovery |

### 3.5 High-water entry (24 B)

| Offset | Size | Field | Notes |
|---:|---:|---|---|
| 0 | 16 | `key_id` | Same derivation as the record |
| 16 | 4 | `high_water` | Highest accepted sequence for this key; unsigned 32-bit |
| 20 | 4 | `grant_serial` | Serial of the newest grant for this key; used to reject stale grants |

Rules:

- A high-water entry is created when a key first admits a command. It is never removed by record eviction.
- A key with no high-water entry has high-water 0. Sequence 0 is never valid for a new app-signed command; the first sequence must be at least 1.
- `sequence > high_water` is required for a new command ID. `sequence == high_water` is accepted only when the same ID and fingerprint already exist in a record (a retry). `sequence < high_water` is rejected, including if the record was evicted.
- The high-water is updated in the same snapshot write as the `queued` admission. There is no separate high-water key that can get out of sync.
- The high-water is per key, not per origin. A command signed by the same key cannot reuse a sequence on either transport. This is what prevents a captured local request from being replayed through the cloud path, or vice versa.
- Grant installation for an existing `key_id` must carry a `grant_serial` greater than the stored serial. The high-water is preserved. Grant installation for a new `key_id` adds an entry.
- If the table is full, a new key cannot be granted until an operator explicitly removes an older tombstone. Removing a tombstone is a security action: it must be done only when the corresponding private key is believed destroyed, and it must be logged. Silent eviction of high-water entries is forbidden.
- `0xFFFFFFFF` is reserved. A key that reaches it must be rotated (new key pair and grant) before the next command. Wraparound is never allowed. At one command per second this is more than 136 years, so it is a correctness rule, not an operational limit.

### 3.6 Slot classes and quotas

The 16 records are partitioned so that one origin or one traffic pattern cannot starve another, and so that e-stop storage is never consumed by ordinary commands.

| Class | Slots | Who may use it | Eviction |
|---|---:|---|---|
| E-stop reserved | 12-15 (4) | Emergency stop only; an e-stop may fall back to a free shared slot | Only after its ack obligation is cleared, or by explicit operator recovery |
| Cloud reserved | 10-11 (2) | Cloud-origin commands only | Only after verified Supabase PATCH |
| Shared ordinary | 0-9 (10) | Local or cloud ordinary commands; e-stop may fall back here | After the record's origin-specific obligation is cleared |

Consequences:

- A flood of local commands can fill 0-9 and cause `429 journal_full` for further local commands, but cannot consume slots 10-11 or 12-15.
- A flood of cloud commands can fill 10-11 and up to 10 shared slots, but cannot consume e-stop slots.
- If the reserved e-stop slots are full, an e-stop may use a free shared slot. If no slot is free at all, a further e-stop executes unjournaled and reports `durable:false`. It is never dropped for lack of storage.
- An acknowledged record becomes evictable in place; no compaction or moving of live records is required.

The quota split is a starting point. Changing it is an owner decision (D-06); changing the record count or slot map requires a new format version.

### 3.7 Why 16 records and not 32

A 32-record snapshot would be 4,320 B, which is larger than one NVS chunk (`126 - 1` entries x 32 B = 4,000 B) and would require multi-page storage and more garbage collection. It also doubles the live-entry footprint in a 20 KB partition. Sixteen records keeps the snapshot at 2,272 B and gives a meaningful dedup/ack window. If a dedicated 128 KB journal partition is approved, the record count can be revisited; 24 records (3,296 B) is the practical upper bound before multi-page pressure becomes routine. It must not be changed without a format version bump and migration.

### 3.8 Migration from v1

The current v1 blob is the `journal` key in namespace `coopcmd`, containing 16 entries of the current `JournalEntry` layout (107 B each, 1,712 B total; verified from the current source). Migration is one-way:

1. On boot, if no v2 head and no v2 snapshot exists, and the v1 key exists with exactly 1,712 B, decode v1 entries by field, never by numeric enum value. If any v2 snapshot exists without a head, do not migrate; lock out (Section 5.4).
2. Map `EXECUTING` -> `executing` (then the normal boot rule converts it to `uncertain`), `RESULT_PENDING_ACK` -> `result` with the stored result, `ACKNOWLEDGED` -> `result` with both obligations clear, `OUTCOME_UNCERTAIN` -> `result` with `uncertain` and the appropriate obligation.
3. Set `origin = cloud` for all migrated entries; set `cloud_ack_pending` for unacknowledged ones; set `local_ack_pending = 0`.
4. Preserve IDs, results, and reasons. Set key/sequence/grant fields to zero for migrated entries. High-water starts empty because no app-signed command exists yet.
5. Write snapshot A, verify; write snapshot B, verify; write the head, verify. Only then mark migration complete.
6. Keep the v1 key for one successful v2 boot as a diagnostic fallback, then remove it. It must not be used after v2 has admitted a command.

**Rollback warning:** the original report's claim that migration is "reversible by firmware rollback" is false. Once v2 admits commands, the retained v1 blob is stale. Rolling back to v1 firmware loses every v2 admission and can re-open replay. Rollback is only safe before the first v2 admission. This must be stated in the recovery runbook.

---

## 4. Corrected CRC and Request Fingerprint

### 4.1 CRC algorithm

Use **CRC-32/ISO-HDLC** (the common "CRC-32" used by Ethernet, gzip, and PNG):

| Parameter | Value |
|---|---|
| Width | 32 |
| Polynomial | `0x04C11DB7` (reflected form `0xEDB88320`) |
| Initial value | `0xFFFFFFFF` |
| Input reflection (`refin`) | true |
| Output reflection (`refout`) | true |
| Final XOR (`xorout`) | `0xFFFFFFFF` |
| Check value for ASCII `123456789` | `0xCBF43926` |

The check value is a mandatory known-answer test. A CRC implementation that does not produce `0xCBF43926` for `123456789` is not this algorithm.

The ESP32 ROM header (`esp_rom_crc.h`) documents that its CRC routines require explicit `~` handling around the call for the standard parameter conventions. The safe requirement is:

- Either implement the table-driven CRC explicitly; or
- Wrap the ROM call exactly as its header documents and prove it with the check value.

Do not assume that `esp_rom_crc32_le(0, buf, len)` is CRC-32/ISO-HDLC. Verify the check value before using it in the journal.

### 4.2 Coverage and serialisation

The CRC covers **the entire snapshot, byte 0 through byte 2,271**, with the four CRC bytes at offsets 20-23 treated as zero during computation.

Verification procedure:

1. Save the stored CRC.
2. Copy or map the snapshot with bytes 20-23 set to zero.
3. Compute CRC-32/ISO-HDLC over all 2,272 bytes.
4. Compare with the stored CRC.
5. Reject the snapshot if it differs, if `total_size != 2272`, if `format_version != 2`, or if any field invariant fails.

Specification rules:

- All multi-byte fields are little-endian.
- Reserved bytes are written as zero and are covered by the CRC.
- String fields are NUL-padded; the padding is covered.
- No C struct is written directly. A serialiser writes each field at its documented offset.
- The CRC is recomputed after every mutation, before the write.
- The CRC is an integrity check against torn writes and accidental corruption. It is not an authenticity check. A local attacker who can rewrite flash can recompute it; authenticity comes from the signed request and from physical security.

### 4.3 Request fingerprint

The persistent fingerprint is a **full SHA-256** over the canonical signed request. It is stored in 32 bytes. It is not a CRC and not a truncated hash.

The canonical request preimage is:

```text
CCREQ1\n
<device_id>\n
<key_id_hex_lowercase>\n
<sequence_decimal>\n
<created_at_utc_iso8601>\n
<method_uppercase>\n
<path_and_query>\n
<body_sha256_hex_lowercase>
```

Rules:

- `device_id` is the canonical device identifier bound at enrollment.
- `key_id_hex_lowercase` is the 16-byte key ID encoded as 32 lowercase hex characters.
- `sequence_decimal` has no leading zeros and no sign.
- `created_at_utc_iso8601` is the exact string sent in the request; it is not normalised after signing.
- `method` and `path_and_query` are the exact HTTP method and path used for the signature. For a local command, `POST` and `/v1/commands`.
- `body_sha256_hex_lowercase` is the SHA-256 of the exact request body bytes.
- The signature is computed over this same preimage, appended with the signature algorithm identifier if the protocol uses one. The fingerprint is the SHA-256 of the preimage without the signature.
- A retry must resend the **byte-identical** canonical request, including the same `created_at` and `sequence`. If any byte changes, the fingerprint changes and the device returns `409 id_body_mismatch`.
- The signature covers the preimage; the fingerprint binds the stored record to that exact request. Neither replaces the other.

Why full SHA-256 rather than a truncated digest: storage is not the constraint at 16 records (512 B for the fingerprint table), and a 128-bit truncation invites a needless debate about collision strength. A full digest is simpler to specify, simpler to test, and simpler to audit. If a future format needs space, a 16-byte truncation is defensible at a 128-bit security level, but it must be a versioned change with a documented rationale.

Duplicate rules:

- Same ID, same fingerprint: return the stored state/result; never re-execute.
- Same ID, different fingerprint: `409 id_body_mismatch`; the existing record is not modified.
- New ID, `sequence > high_water`: admit.
- New ID, `sequence <= high_water`: `409 sequence_replay`; do not admit.
- Evicted ID, `sequence <= high_water`: reject as replay; the device cannot prove whether it executed, so the response is `unknown_after_eviction`, not success.

### 4.4 Canonicalisation examples and tests

Required tests:

- CRC check value: `123456789` -> `0xCBF43926`.
- CRC coverage: for each of the 2,272 bytes, flip one bit and verify the snapshot is rejected. This is 18,176 cases; run it in the host test.
- CRC field zeroing: changing bytes 20-23 alone must not change the computed CRC after the field is zeroed, but the stored value must match the recomputation.
- Fingerprint stability: re-encoding the same request with the same fields yields the same digest.
- Fingerprint sensitivity: changing one byte of the ID, key, sequence, timestamp, method, path, or body changes the digest.
- SHA-256 check value: `SHA-256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad`.

---

## 5. Corrected A/B and NVS Recovery Algorithm

### 5.1 What was verified about NVS

The following is verified from the installed headers and the ESP-IDF 5.5.x source (NVS constants checked at v5.5.5):

- A blob consumes 2 overhead entries plus one entry per 32 bytes (`nvs.h`, `nvs_set_blob` documentation).
- The maximum blob is 508,000 B or 97.6% of the partition minus 4,000 B, whichever is lower (`nvs.h`).
- `ESP_ERR_NVS_REMOVE_FAILED` means the new value was written but the old-value removal failed; the update completes after re-initialisation if flash does not fail again (`nvs.h`).
- NVS page size is `SPI_FLASH_SEC_SIZE` (4,096 B); entry size is 32 B; there are 126 entries per page; a blob chunk can be at most 4,000 B (`nvs_constants.h`, IDF 5.5.5).
- A read-write NVS partition must have at least one free page at init, otherwise `nvs_flash_init` returns `ESP_ERR_NVS_NO_FREE_PAGES` (`nvs_pagemanager.cpp`).
- Garbage collection copies live entries from a source page into a free page, then erases the source. It needs a free page and does not guarantee contiguity (`nvs_pagemanager.cpp`).
- `nvs_get_stats().available_entries` already subtracts one page of reserved entries (`nvs_pagemanager.cpp`).
- A multi-page blob is written as chunks, with the new index written last; the previous version remains readable until the new index is committed. On boot, duplicate index entries are resolved and orphan chunks are erased (`nvs_storage.cpp`).
- Therefore, a single-key blob update is crash-consistent at the API level: after power loss the key reads as either the old value or the new value, not a torn value. This is **per-key** consistency. NVS does not provide atomicity across multiple keys.
- `Preferences::putBytes()` calls `nvs_set_blob()` then `nvs_commit()` and returns `len` only if both succeed; otherwise it returns `0` and logs an error. It exposes no `esp_err_t` and performs no readback (`Preferences.cpp`, lines 285-301).
- `Preferences::getBytes()` returns `0` on error and cannot distinguish "missing" from "corrupt/error".
- `Preferences::freeEntries()` calls `nvs_get_stats(NULL, ...)`, which reports the default `nvs` partition, not a custom partition.

Consequences for the design:

1. The journal must use the NVS API directly, not `Preferences`, so it can see `ESP_ERR_NVS_REMOVE_FAILED`, `ESP_ERR_NVS_NOT_ENOUGH_SPACE`, and commit errors.
2. Readback is required after every write. Readback plus CRC is the only way to know what the device will read after reboot.
3. A/B plus a head is required. Per-key atomicity protects an individual write; it does not tell the firmware whether a newer committed snapshot has been lost.

### 5.2 The commit head

The journal uses three NVS keys in namespace `ccj2` on a dedicated `journal` partition:

| Key | Contents |
|---|---|
| `snap_a` | Full 2,272 B snapshot |
| `snap_b` | Full 2,272 B snapshot |
| `head` | 24 B commit record |

Head layout (24 B, little-endian):

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | magic `CCH2` |
| 4 | 2 | version `1` |
| 6 | 1 | slot (`0` = A, `1` = B) |
| 7 | 1 | reserved zero |
| 8 | 8 | generation |
| 16 | 4 | snapshot CRC32 (the value stored in the snapshot header) |
| 20 | 4 | head CRC32 over bytes 0-19 |

The head is a third key, not a third snapshot. It records the newest **committed admission** generation. It is small (one data entry plus overhead), so its wear cost is low.

### 5.3 Write protocol

The journal is single-writer (`loopTask`). All transitions follow this sequence:

**Admission (`queued`):**

1. Build the new snapshot in RAM from the current trusted snapshot: allocate the record, set state `queued`, set the high-water, clear obligations, assign `generation = max_written_gen + 1` (see the generation-floor rule below).
2. Serialise all 2,272 bytes and compute the CRC.
3. Write to the inactive slot with `nvs_set_blob` + `nvs_commit`.
4. Read back the exact length and bytes; verify magic, version, sizes, CRC, and the record/high-water invariants.
5. If any step fails: the admission is **not** durable. Respond `503` with `retry_same_id: true`; do not send `202`; do not execute.
6. Write the head with `{generation, slot, crc}`; commit; read back; verify its CRC and fields.
7. If the head write fails: the admission is not durably committed. Respond `503` with `retry_same_id: true`. A later retry with the same ID must resolve as duplicate if the snapshot/head actually persisted, or as a fresh admission only if neither persisted. It must never be blindly executed.
8. Only after the head readback verifies: respond `202` (ordinary) and enqueue the execution step.

**Generation floor and failed-head cleanup.** The device tracks `max_written_gen`, the highest generation it has ever successfully written to either slot, initialised at boot to the maximum of the valid snapshot generations and `head_gen`. Every new snapshot uses `max_written_gen + 1`, so an orphan can never outrank a later legitimate write. If the snapshot write succeeds but its readback/verification or the head write fails, the admission is not accepted and is not executed. The device overwrites that slot with a valid snapshot of the last trusted state at `max_written_gen + 1` (a rollback marker). If the cleanup write also fails, the orphan may be adopted at boot as `queued` and is recovered as `not_executed`; it is never executed. Either way, the client received `503`, not `202`.

**Executing (`executing`):**

1. Build the next snapshot: state `executing`, generation + 1.
2. Write to the inactive slot; read back; verify.
3. If it fails: do **not** actuate. The durable state remains `queued` (or the previous state). Report `not_executed`/`nvs_write_failed` as far as the journal allows.
4. If it succeeds: call `executeCommandType()`.

No head write is required for `executing`, `result`, or `ack` transitions. The head's only security purpose is to bound the newest committed **admission** generation (because admission changes the replay high-water). A valid snapshot with a generation greater than the head is a real, fully written transition; the boot rule may safely adopt it as described below. This keeps the write cost to one head per admitted command.

**Result (`result`):**

1. Build the next snapshot: state `result`, set `result`, `reason_code`, `result_at`, and the origin's ack-pending flag.
2. Write/readback/verify.
3. If it fails: keep the result in RAM with a `result_unpersisted` marker, report it with `durable_result:false`, and do not claim a durable terminal state. After reboot, the durable state is still `executing`, which recovers as `uncertain`.

**Ack:**

1. Verify the ack (Section 6).
2. Clear the appropriate ack flag in the snapshot, set `ack_at`, generation + 1.
3. Write/readback/verify.
4. If it fails: return `503 ack_not_persisted`; the obligation remains; the app retries the ack.

### 5.4 Boot algorithm

At boot, before any command is admitted or executed:

1. Initialise the journal NVS partition with `nvs_flash_init_partition("journal")`. If it fails, set `journal_trust = LOCKED`; do not erase it.
2. Read `head`. If present and its CRC is valid, record `head_gen`, `head_slot`, `head_crc`.
3. Read both snapshots. For each, validate:
   - exact length 2,272;
   - magic/version/sizes/record counts;
   - CRC over all bytes with the CRC field zeroed;
   - every non-empty record has a known type/origin/state/result combination, a non-zero fingerprint, zero reserved bytes, and a plausible high-water relationship;
   - high-water entries have unique key IDs, `hwm_count <= 8`, and no entry with an invalid key ID.
4. Determine the newest valid generation `max_gen` among the valid snapshots.
5. Decide:

| Condition | Result | Action |
|---|---|---|
| No head, no snapshots, no v1 key | `VIRGIN` | Write an initial empty snapshot A and B and a head; then `TRUSTED` |
| No head, no snapshots, v1 key present | migration | Run v1 migration (Section 3.8); only after a verified head does the journal become `TRUSTED` |
| No head, snapshots exist (with or without a v1 key) | `LOCKED` | A v2 write may have admitted a command; do not migrate over it and do not trust it without a head |
| Head invalid (bad CRC) | `LOCKED` | Do not trust any snapshot; require recovery |
| Head valid, `max_gen < head_gen` | `LOCKED` | The newest committed generation is missing or corrupt; do not fall back |
| Head valid, `max_gen == head_gen`, no valid snapshot matches the head slot/CRC | `LOCKED` | The newest committed admission is not reproducible; do not guess |
| Head valid, `max_gen >= head_gen` | `TRUSTED` | Adopt the highest valid generation. The head need not match a current slot: executing/result transitions legitimately overwrite the admission slot while preserving its high-water |
| Both snapshots invalid, head valid | `LOCKED` | Do not start empty |
| Two valid snapshots share the same generation | `LOCKED` | Generations must be unique; ordering is ambiguous |
| Generation would overflow (`max_written_gen == UINT64_MAX`) | `LOCKED` | Require recovery/format change |

The key distinction is: **a valid snapshot with a higher generation is not the danger; a missing generation at or above the head is.** The former is a completed transition; the latter means the firmware can no longer prove its newest committed state.

### 5.5 One invalid, both invalid, init failure, newest lost

| Case | Behaviour | Rationale |
|---|---|---|
| One snapshot invalid, the other valid with generation >= `head_gen` | `TRUSTED`; use the valid snapshot; the invalid slot is the next write target | Interrupted writes can leave one slot invalid; the surviving generation still proves or exceeds the head |
| One snapshot invalid, the other valid with generation < `head_gen` | `LOCKED` | The newest committed generation is not readable; an older snapshot may be missing admissions/high-water |
| Both snapshots invalid | `LOCKED` | Starting empty would reset replay history; forbidden |
| Head missing/invalid, snapshots exist | `LOCKED` | Cannot prove which generation was committed |
| Journal NVS init failure | `LOCKED` | Cannot read the journal; no ordinary admission |
| Newest committed snapshot lost after a successful admission | `LOCKED` | Do not fall back; require explicit recovery |
| Generation rollover | `LOCKED` | A wrap would make ordering ambiguous; require format/recovery |

### 5.6 What lockout means

When `journal_trust = LOCKED`:

- **Ordinary command admission is refused**: local and cloud ordinary commands receive `503 journal_recovery_required`. No record is written, no actuator is touched, and no `202` is sent.
- **Status reads** return `503 journal_unavailable` rather than `404`; the device cannot prove that a record is absent.
- **Authenticated e-stop is still allowed** if the grant store is available: it stops the actuators, attempts a best-effort record, and reports `durable:false` if it cannot persist. See Section 8.
- **Serial `s` remains available** and independent of the journal and grants.
- **Health/telemetry** remain available and report `journal_trust: "locked"` and the reason code.
- **Cloud reconciliation** does not run for records it cannot trust; it reports the lockout to the backend instead of inventing results.

### 5.7 Recovery

Recovery is an explicit operator action, not an automatic boot behaviour. The exact UI/channel is an owner decision (D-03), but the security requirements are:

1. Require a physically present, authenticated owner action (serial command plus confirmation, or a pairing-window action). A cloud-only action is not sufficient because the device may be offline or the cloud account may be compromised.
2. Erase the journal partition with `nvs_flash_erase_partition("journal")`, then reinitialise it. This destroys all records and high-water entries.
3. Because the high-water is destroyed, **revoke all application grants and require re-enrollment with new application keys** before ordinary commands are enabled again. Otherwise a previously issued request with a sequence at or below the old high-water could be replayed.
4. Log the event with a monotonically increasing recovery counter stored outside the erased journal (for example in the grant store or a separate diagnostic namespace). The counter is evidence that replay history was reset.
5. Do not silently reuse the old grants after a journal erase. If the owner insists on keeping them, the UI must state that the replay window is reset and that old signed requests may be accepted again; the recommended default is to rotate.

A "reset journal only" mode can exist for bench diagnostics, but it must leave the device in `LOCKED` for ordinary admission until grants are rotated.

### 5.8 Capacity and wear

Using the verified geometry:

| Item | Entries |
|---|---:|
| Snapshot (2,272 B) | 71 data + 2 overhead = 73 |
| Two snapshots | 146 |
| Head (24 B) | 1 data + 2 overhead = 3 |
| Four grants (~120-160 B each) | ~24-28 |
| Namespaces / small keys | ~3 |
| **Live total** | **~176-180** |
| 20 KB partition total | 630 |
| Reserved by `available_entries` | 126 |
| Available for data | 504 |
| Free after live set | ~324-328 |

This fits at rest. It is not a comfortable safety margin because snapshot updates are 73-entry allocations and garbage collection must relocate live entries; fragmentation can cause `ESP_ERR_NVS_NOT_ENOUGH_SPACE` even when total free entries look sufficient. PHY calibration and Wi-Fi state may consume additional entries; `WiFi.persistent(false)` disables Wi-Fi credential persistence but does not necessarily disable PHY calibration storage (`CONFIG_ESP_PHY_CALIBRATION_AND_DATA_STORAGE=y` is enabled). The exact current usage is not verifiable without a connected board and a runtime `nvs_get_stats` call.

Wear estimate: an admission writes one snapshot plus one head; executing, result, and ack each write one snapshot. That is about four snapshot writes (9 KB) plus one head per command, plus NVS garbage-collection copies. At 20 KB total and 100,000 erase cycles per sector, the partition's lifetime write budget is on the order of 2 GB before GC amplification; at 10 KB per command that is roughly 100,000-200,000 commands before amplification, and still tens of thousands with 2-4x GC amplification. At typical farm rates this is years, not months. Wear is not the primary constraint; capacity, fragmentation, and recoverability are.

### 5.9 Recommended storage layout

For a safety-critical journal, use a **dedicated NVS partition** rather than the shared 20 KB `nvs`:

- Replace the unused 128 KB SPIFFS partition at `0x3D0000` (in the proposed layout) with a `data, nvs` partition labelled `journal` (32 pages, 4,032 entries, 3,906 available).
- Keep the default `nvs` at 20 KB for Wi-Fi/PHY and any Arduino preferences.
- If a filesystem is required later, split the region (for example, 64 KB journal + 64 KB filesystem) or add external storage; do not put the journal back into the shared partition.
- The journal partition must be erased once when it is first created over the old SPIFFS region. `nvs_flash_init_partition()` will not treat arbitrary SPIFFS data as a valid NVS partition. Do this as an explicit provisioning step, not by silently erasing on every boot.
- `Preferences::begin("ccj2", false, "journal")` is supported by the installed core (`nvs_flash_init_partition` + `nvs_open_from_partition`), but the journal should call the NVS API directly for error detail.

This is a partition-table change and therefore requires owner approval and a USB reflash. It must not be applied until the physical flash capacity is confirmed (Section 12).

---

## 6. Corrected Command Acknowledgement Lifecycle

### 6.1 Why the original GET-based acknowledgement is unsafe

The original report allowed `local_delivery_pending` to clear when the app retrieved a terminal status with `GET /v1/commands/{id}`, or when a retention TTL expired. Neither event is an acknowledgement:

- **A GET is not proof of receipt.** The response may be buffered or retried by an HTTP client/proxy; the app may crash after reading the socket but before writing its outbox; the user may never see the result.
- **A GET is not bound to the command's key.** Any authorised key that can read the record could clear another key's delivery obligation.
- **A GET can be replayed.** It is idempotent by design, so it cannot carry a one-time receipt semantic.
- **A TTL is not a delivery event.** It converts "unknown" into "acked" solely because time passed. If the phone was offline for the retention period, the terminal result is discarded and the app can only see `unknown_after_eviction`.
- **Queued/executing records must never become evictable.** A status query on a non-terminal record must not clear anything.

The correction is an explicit, authenticated, idempotent acknowledgement that names the command ID and the exact terminal result. GET remains a read-only query.

### 6.2 Required end-to-end sequence

| Step | Actor | Action | Durable effect |
|---:|---|---|---|
| 1 | Flutter | Create a canonical UUID, persist the command in a local outbox, sign the canonical request, submit it on the selected transport | Outbox item exists before the request is sent |
| 2 | ESP32 | Validate signature/grant/sequence, write `queued` snapshot, write and verify the head, return `202` | Command ID + fingerprint + high-water are durable |
| 3 | Flutter | Poll `GET /v1/commands/{id}` (or reconnect and query) | None |
| 4 | ESP32 | Report the stored terminal state/result, or `queued`/`executing`/`uncertain`/`not_executed` | None; GET never mutates |
| 5 | Flutter | Parse, persist, and display the terminal result in its outbox/history | App has recorded the result |
| 6 | Flutter | Send `POST /v1/commands/{id}/ack` signed by the same application key, naming the exact result and `result_at` | Acknowledgement request |
| 7 | ESP32 | Verify key/ID/result binding, clear the local ack obligation, persist the new snapshot, return `200` | Record becomes evictable when slots are needed |

Step 5 is the part the device cannot observe. That is why step 6 must be explicit.

### 6.3 `POST /v1/commands/{id}/ack` contract

**Authentication:** the request is signed with the same application key that issued the command. Required headers:

```text
X-Device-ID: <canonical device id>
X-Key-ID: <32 lowercase hex characters>
X-Timestamp: <ISO-8601 UTC>
X-Signature: <base64 of raw r||s, 64 bytes>
Content-Type: application/json
```

**Body (small, bounded):**

```json
{
  "id": "6f1c2f4e-6c1f-4c47-9a0e-2f0f0b1a9c11",
  "result": "accepted",
  "result_at": 1765200000
}
```

`result` must be one of `accepted`, `rejected`, `not_executed`, `uncertain`. `result_at` must equal the stored value, including `0` when the device had no trusted clock.

**Canonical ack preimage:**

```text
CCACK1\n
<device_id>\n
<key_id_hex_lowercase>\n
<command_id_canonical>\n
<result>\n
<result_at_decimal>\n
<timestamp_utc_iso8601>
```

The `X-Timestamp` header value is part of the preimage. If time is trusted, reject an ack timestamped more than 300 s in the future; an old timestamp is accepted because the ack is idempotent and non-actuating. If time is untrusted, freshness cannot be checked; the ack only clears an obligation for a matching terminal result, so a delayed ack cannot actuate anything. An ack retry may use a fresh timestamp and signature; it remains idempotent because it names the same ID and result. The signature is ECDSA P-256 over SHA-256 of the preimage, encoded as raw `r||s` (64 bytes), base64. DER signatures are rejected.

**Device checks, in order:**

1. Signature is valid for the public key identified by `X-Key-ID`.
2. If the clock is trusted, `X-Timestamp` is not more than 300 s in the future; older timestamps are accepted. If untrusted, skip the freshness check.
3. `X-Key-ID` equals the record's `key_id`; otherwise `403 key_mismatch`.
4. The record exists and has `origin = local`; a cloud-origin record is not acknowledged this way (`409 not_local`).
5. The record state is `result` (terminal); `queued` or `executing` returns `409 not_terminal` and clears nothing.
6. `result` and `result_at` match the stored terminal result exactly; otherwise `409 result_mismatch`.
7. If the record is already acknowledged, return `200` idempotently.
8. Clear `local_ack_pending`, set `ack_at`, write/readback/verify the snapshot, and return `200`.

**Allowed when the grant is expired or revoked:** an acknowledgement does not actuate anything. It is safe to accept a valid signature from the record's key even if the grant has since expired or been revoked, provided the device still has the public key to verify it. This lets a phone that has been offline clean up its obligations. It must not be allowed from a different key. If the grant record has been deleted entirely, the device cannot verify the signature; grant tombstones must be retained until no unacknowledged record references them.

**Responses:**

| Code | Meaning |
|---:|---|
| 200 | Acknowledged, or already acknowledged |
| 400 | Malformed body |
| 401 | Bad signature |
| 403 | Key mismatch / not the record's key |
| 404 | Unknown ID (never infer success) |
| 409 | `not_terminal`, `not_local`, or `result_mismatch` |
| 503 | Journal unavailable or ack write failed; retry the same ack |

### 6.4 Retention and eviction rules

These rules replace the original report's "GET or TTL clears" language.

1. **A record with `queued` or `executing` state is never evictable.** It cannot be cleared by time, status queries, slot pressure, or an ack (the ack is rejected as `not_terminal`).
2. **A terminal local record is evictable only after `local_ack_pending` is cleared by an explicit ack.**
3. **A terminal cloud record is evictable only after its Supabase PATCH is verified** (the existing `journalMarkAcked` semantic, preserved).
4. **No TTL auto-ack.** There is no wall-clock or uptime rule that silently clears a delivery obligation. A record that is never acknowledged remains until an operator explicitly clears it.
5. **Acknowledged records are retained while slots permit.** Eviction happens only when a new admission needs a slot, using least-recently-admitted acknowledged records first. A minimum retention count (for example, keep the newest 8 acknowledged records) is an owner-tunable policy, not a correctness requirement.
6. **Eviction returns `404` or `410 unknown_after_eviction`.** It never returns a fabricated `failed` or `success`. The app must display "result no longer available", not "command failed".
7. **Sequence high-water survives eviction.** A replay of an evicted request with `sequence <= high_water` is rejected as `409 sequence_replay` even though the record is gone. If the same ID is presented with the same sequence but the record is gone, the device cannot prove what happened; it returns `409 evicted_replay` with `unknown_after_eviction`, never success.
8. **What is lost on eviction:** the terminal result, reason, admission/result/ack timestamps, and the proof that the specific ID reached that result. The high-water and the key's grant serial remain. This is why the app must ack before the slot pressure window closes.

**If Flutter is offline beyond the retention period:**

- If the record is still unacknowledged, it remains and the app can retrieve the real result when it reconnects. New commands may get `429 journal_full` until it does.
- If the record was acknowledged and then evicted, the app gets `unknown_after_eviction`. It must not resend with a new ID; the sequence high-water prevents the old request from executing again, but the physical outcome of the old command cannot be reconstructed.
- If the app was uninstalled or its key was destroyed, the old records cannot be acknowledged by the new key. They remain until the owner performs an explicit recovery/clear, or until grant rotation with tombstone cleanup. This is a deliberate availability cost in exchange for not silently losing results.

### 6.5 Queued/executing status must never evict

A status request on a `queued` record returns:

```json
{"id":"...","state":"queued","result":null,"durable":true,"ack_required":false}
```

A status request on an `executing` record returns:

```json
{"id":"...","state":"executing","result":null,"durable":true,"ack_required":false}
```

Neither response changes the record. An ack on either state returns `409 not_terminal`. The app must continue polling or wait for its outbox retry.

---

## 7. Corrected Command State and Reboot Matrix

### 7.1 States and results

The journal separates the **lifecycle state** from the **terminal result** and from the **acknowledgement obligation**:

| Field | Values | Meaning |
|---|---|---|
| `state` | `queued` | Durably admitted; no physical action has started |
| | `executing` | The `executing` transition was durably written; `executeCommandType()` may or may not have been called |
| | `result` | A terminal result is recorded; the record is not necessarily acknowledged |
| `result` | `none` | No terminal result yet |
| | `accepted` | Accepted by the firmware state machine (not physical completion) |
| | `rejected` | Rejected before actuation (unsupported/precondition) |
| | `not_executed` | Boot found `queued`; no actuation started |
| | `uncertain` | Boot found `executing`; the device cannot prove whether actuation started |
| `flags` | `local_ack_pending` | A local terminal result has not been acknowledged |
| | `cloud_ack_pending` | A cloud terminal result has not been verified by Supabase PATCH |
| | `estop` | The record is an emergency stop |
| | `clock_synced` | The wall clock was trusted at admission |
| | `uncertain_reported` | The uncertain result has been emitted at least once |

There is no separate durable `acked` state. A record is "acked" when `state = result` and both applicable ack flags are clear. This avoids a fourth state whose persistence could diverge from the flags.

### 7.2 Definitions of outcome terms

| Term | Definition in this firmware |
|---|---|
| **Admitted** | A `queued` snapshot plus head have been written, read back, and verified; `202` may be returned. |
| **Durably admitted** | Same as admitted; the head proves the generation is committed. |
| **Executing** | The `executing` snapshot has been verified. Physical actuation may not have started yet. |
| **Accepted** | `executeCommandType()` returned true. For `feed_now`, this means the feed state machine accepted the request, **not** that the auger run completed. For `emergency_stop`, it means `emergencyStop()` was called. |
| **Completed** | The physical operation finished. This is observed through telemetry/state machines, not journaled, and is not claimed by the journal. |
| **Rejected** | `executeCommandType()` returned false or authorisation/precondition failed; no actuation. |
| **Not executed** | Boot found `queued`; the device can prove no actuation started because the `executing` write never committed. |
| **Uncertain** | Boot found `executing`; the device cannot prove whether the actuator call occurred before power loss. The hardware is forced off at boot; the result is reported honestly. |
| **Durable result** | The result snapshot was written and verified. Only then may the API say `durable_result:true`. |

### 7.3 Reboot matrix

This matrix replaces the original report's §9.2. It is exhaustive for the current command set.

| Point of power loss | Persisted state | Boot action | Physical action | Reported outcome |
|---|---|---|---|---|
| Before the `queued` snapshot is written | Old snapshot/head | No record for the ID | None | `503 not_delivered` if no `202` was received; retry same ID |
| During the `queued` snapshot write | Old snapshot/head | NVS reads old or new; if new, it is `queued`; if old, no record | None | `not_delivered` or `queued`; never executed |
| After the `queued` snapshot but before the head write | Snapshot generation > head | Adopt the higher valid snapshot (safe; head write did not complete) | None | `queued` -> boot `not_executed`; no `202` may have been sent |
| After the head write and `202`, before the `executing` write | `queued` | Convert to `result/not_executed`; preserve local ack pending | **None** | `not_executed`; app may ack the terminal result |
| During the `executing` write | `queued` or `executing` | If `queued`: not executed. If `executing`: uncertain | If `queued`, none; if `executing`, actuation had not started (write is before the call) but cannot be proven | `not_executed` or `uncertain`; conservative |
| After the `executing` write, before `executeCommandType()` | `executing` | Convert to `result/uncertain` | Actuators forced off at boot; the call did not start | `uncertain` (conservative but honest) |
| During `executeCommandType()` / actuator start | `executing` | Convert to `result/uncertain` | Boot forces both gates LOW; a feed run is truncated | `uncertain` |
| After the state machine accepts, before the result write | `executing` | Convert to `result/uncertain` | The state machine may have started; boot stops it | `uncertain` (the accepted fact was not durable) |
| During the result write | `executing` or `result` | If `executing`: uncertain. If `result`: keep result | Boot stops actuators | `uncertain` or stored result |
| After the result write, before ack | `result` + obligation | Keep result; re-emit on status/cloud sync | None | Stored result; ack still required |
| During an ack write | `result` + obligation old/new | Either obligation remains (retry ack) or is cleared | None | Stored result; idempotent ack |
| After ack and eviction | No record; high-water retained | `404/410 unknown_after_eviction` | None | Unknown; never failed, never re-executed |

### 7.4 Durability ordering rules

1. `queued` + head must be verified before `202`.
2. `executing` must be verified before `executeCommandType()` for every ordinary command.
3. If the `executing` write fails, actuation does not start; the durable state remains `queued` and the device reports `not_executed`/`nvs_write_failed` as far as it can.
4. `result` must be verified before the API claims `durable_result:true`.
5. If the result write fails, the RAM result may be returned with `durable_result:false`; after reboot the durable state is `executing` and the outcome is `uncertain`.
6. An ack must be verified before the record is considered evictable.
7. E-stop is the only exception to rule 2: the stop precedes the journal write, for safety. It never reports `durable:true` unless the write verified.

### 7.5 Accepted is not completed

The current firmware's `executeCommandType()` returns true when `requestFeed()` accepts a feed request. The auger then runs asynchronously under the feed state machine, bounded by `FEED_TIMEOUT_MS` and bowl/hopper conditions. The journal result `accepted` therefore means "the state machine took ownership", not "the bird was fed".

This is intentional. Storing physical completion in the journal would require a second durable write at the end of every feed, and a reboot during the run would still leave an ambiguous physical state. Telemetry already reports the state machine and sensor state; the app must display `accepted` as "accepted", and use telemetry for "feeding/complete/fault". The report's earlier phrase "done" should not be used for physical completion.

### 7.6 No exactly-once claim

The guarantee is:

- A command ID with a verified `queued` snapshot is not executed twice within the journal's record window.
- A replay with a sequence at or below the high-water is rejected even after eviction.
- A reboot from `queued` is reported `not_executed`; a reboot from `executing` is reported `uncertain`; neither is silently converted to success.
- The physical operation is **at most once** for a given durable admission, not exactly once. A power loss during actuation can leave the physical world in a partially completed state; the journal reports uncertainty, not a fabricated completion.

### 7.7 Ambiguous admission retries

The original report's phrase "or a fresh 202" after a failed NVS write is unsafe. The corrected rule:

- On any admission write/readback/head failure, return `503` with `retry_same_id: true`.
- A retry with the same ID and byte-identical fingerprint must resolve as:
  - `200 duplicate` with the stored `queued`/`result` state, if either the snapshot or head persisted;
  - `202` only if the journal can prove no record for that ID exists (for example, the head and both snapshots are readable and no record matches).
- The device never executes a command during the retry path merely because the retry produced a fresh `202`; execution still follows the normal `queued` -> `executing` sequence and the boot rules.
- The app must not generate a new ID because of a timeout or a 503. A new ID is allowed only when the app has confirmed the request was never sent (connection refused before any bytes) and the user explicitly chooses a new command.

---

## 8. Corrected Emergency-Stop Authorization Behaviour

### 8.1 Requirements

1. An authenticated and authorised e-stop must stop both actuators even if journal persistence fails.
2. An invalid signature, unknown key, revoked key, expired grant under trusted time, or unauthorised application must not trigger the e-stop exception.
3. E-stop must take priority over ordinary commands and must not wait behind ordinary queue congestion or a long journal write.
4. A failed durable admission must never be reported as durably accepted.
5. Serial `s` must continue to work independently of HTTP, grants, and the journal.
6. The stop must be fail-safe: both gates LOW, feed/water state machines latched off, no automatic restart.

### 8.2 Authorisation versus persistence

The two questions are separated:

- **Authorisation** is checked by the HTTP task before any stop: signature, key ID, grant presence, grant status (revoked/expired under the selected clock policy), permission bit, and device ID.
- **Persistence** is attempted by `loopTask` after the stop, using the same journal rules. It can fail; the stop still happened.
- **Reporting** distinguishes `executed` (the stop was called) from `durable` (the record verified). A response must never combine `executed:true` with an implied durable acceptance.

### 8.3 Execution path

**HTTP task, after successful authorisation:**

1. Set an atomic `estopRequested` latch visible to `loopTask`.
2. Post the command ID to `estopQueue` (depth 2, non-blocking). If the queue is full, set the single overflow slot. If the overflow slot is already occupied, the latch still forces the stop; the additional command may be unjournaled and reported `durable:false`. The stop itself is never dropped.
3. Optionally call a narrow `safetyStopActuators()` that writes only `PIN_AUGER = LOW` and `PIN_PUMP = LOW` (never HIGH). This is the only permitted GPIO write outside `loopTask`, and it exists solely to bound stop latency if `loopTask` is blocked in a long operation (for example `tareScale()`). The `setPump`/`setAuger` choke points must also refuse an ON request while `estopRequested` is set, so a concurrent `loopTask` write cannot undo the direct stop. The direct path must be audited and covered by a test.
4. Do not wait for `loopTask` to acknowledge before returning the HTTP response if the direct stop path was used; otherwise wait for a bounded result with a short timeout.

**`loopTask`:**

1. Drain `estopQueue` before `commandQueue`, before sensor work, and before any state-machine step.
2. Consume the overflow slot.
3. Call `emergencyStop()` (which sets both gates LOW and latches `estopLatched`).
4. Attempt the journal transition:
   - If a slot is free and NVS works: write `executing`, then `result` with reason `accepted`; set the local/cloud obligation as appropriate.
   - If journal storage is full or NVS fails: do not invent a record; report `durable:false`, reason `estop_executed_unjournaled`.
5. Clear the atomic latch only after the stop and the best-effort record are complete.

### 8.4 Priority and latency

- The e-stop path never enters the ordinary admission queue, never waits for a journal slot before stopping, and never waits for the head write before stopping.
- The journal write after the stop may block; it cannot delay the stop because the stop already happened.
- The maximum stop latency is the time for `httpTask` to authorise (ECDSA verify; budget 50 ms, measure), plus the time for `loopTask` to reach the drain point (bounded by the longest non-preemptible `loopTask` operation; `tareScale()` is currently up to ~0.5 s).
- Target: p99 stop latency under 1 s with a full ordinary queue and a stalled HTTP client on another connection. If the target cannot be met because of `tareScale()` or other blocking work, the direct `safetyStopActuators()` path is required; otherwise the queue-only path is acceptable.
- The existing hardware watchdog (5 s task watchdog, 300 ms interrupt watchdog) remains enabled; it is a backstop, not the e-stop mechanism.

### 8.5 Response semantics

| Situation | HTTP result | Body |
|---|---|---|
| Valid auth, journal persisted, stop executed | `200` | `{"id":"...","result":"accepted","executed":true,"durable":true}` |
| Valid auth, stop executed, journal full or NVS failed | `200` | `{"id":"...","result":"accepted","executed":true,"durable":false,"reason":"estop_executed_unjournaled"}` |
| Valid auth, stop executed, journal `LOCKED` | `200` | Same as above, plus `journal_trust:"locked"` |
| Invalid signature/unknown key | `401` | No stop |
| Revoked/expired under trusted time/unauthorised | `403` | No stop |
| Grant store unavailable, signature cannot be verified | `503` | No network-triggered stop; serial `s` remains |
| Queue/latch path unavailable (should not happen) | `503` | State that the stop could not be confirmed; do not claim success |

`200` is used for e-stop because the stop is synchronous and terminal; ordinary commands still use `202` at admission and `GET`/`ack` for the result. `202` must never mean "stopped but not durable."

### 8.6 Interaction with journal lockout

- If `journal_trust = LOCKED` but the grant store is readable and the e-stop authorises, the stop executes and reports `durable:false`.
- If the journal partition is unreadable but the grant store is in a different partition and is readable, the same applies.
- If the grant store is also unreadable, the device cannot authenticate a network e-stop. It rejects with `503 auth_unavailable` and relies on serial `s` and the physical stop. It must not accept an unauthenticated network stop merely because the journal is unavailable.

### 8.7 Serial `s`

Serial `s` is unchanged: it calls `emergencyStop()` in the serial command handler, independent of HTTP, grants, the journal, and the network. It is the guaranteed local stop and must be preserved in every stage.

### 8.8 Duplicate e-stop and replay

- A duplicate e-stop with the same ID and fingerprint re-invokes the idempotent stop (both gates LOW, fault latches set) and then replays the stored result. This closes the case where the original record is `queued` or recovered as `not_executed` after a reboot. Stopping again is harmless.
- An e-stop with `sequence <= high_water` and a different ID is rejected as replay after authorisation; the device does not stop. This is deliberate: allowing sequence-replay e-stops would let a captured old stop be replayed indefinitely. The physical/serial stop remains available.
- If the app believes a stop was sent but did not receive a response, it retries the same ID/fingerprint; it never creates a new stop ID just because of a timeout.

---

## 9. Offline Grant-Expiration Policy and Unresolved Trade-offs

### 9.1 Verified time facts

- The ESP32 has no battery-backed RTC in this design. `time()` is meaningful only after NTP.
- The firmware calls `configTime(8 * 3600, 0, "pool.ntp.org", "time.nist.gov")` after Wi-Fi connects and again in the loop while `time(nullptr) < 1700000000` (verified in `main.cpp`).
- `time_synced` is currently `time(nullptr) > 1700000000`. That is a sanity threshold, not proof of accuracy.
- NTP is unauthenticated. A LAN attacker who can spoof NTP can shift the device's clock.
- The grant signature covers `not_before`, `not_after`, and a grant serial. Sequence numbers cover replay of an old request, not expiry or revocation.

### 9.2 Scenario analysis

| Scenario | Clock state | Grant expiry | Revocation | What the device can enforce |
|---|---|---|---|---|
| Normal reboot with internet | NTP syncs; trusted | Enforced | Can be fetched after sync | Expiry + revocation (once fetched) |
| Complete power loss with no internet | `time()` starts at epoch; untrusted | Cannot be evaluated | Cannot be fetched | Sequence replay only |
| Extended internet outage while powered | Clock keeps running from last sync, with drift | Approximate; drift grows | Cannot be fetched | Expiry approximately; revocation only if previously cached |
| Phone grant expires while ESP32 offline | Depends on clock | If trusted, enforced; if untrusted, unknown | Not relevant | As above |
| Phone revoked while ESP32 offline | Depends on clock | Not relevant | Cannot be learned | The revoked key can still sign new commands until expiry or a revocation is delivered |

Sequence high-water does not fix the last row: a revoked phone can generate a **new** sequence number and a valid signature for a new command. Only expiry, revocation delivery, or physical intervention stops it.

### 9.3 Policy options

| Option | Behaviour when clock is unsynced | Security | Availability | Verdict |
|---|---|---|---|---|
| **A. Fail closed for actuating commands** | Reject ordinary actuating commands with `403 clock_untrusted`; allow status/telemetry/serial; e-stop exception per D-04 | Strong: an offline power cycle cannot revive an expired grant | Feeding requires a successful NTP sync after each boot; LAN-only farms without internet cannot feed from the app | **Recommended default**, subject to owner approval |
| B. Advisory expiry | Ignore expiry when unsynced; enforce only when synced | Weak: power-cycle bypass; NTP spoofing | Best local-first availability | Rejected as a default; only acceptable with an explicit owner risk acceptance |
| C. Bounded offline budget | Persist last trusted time and a maximum offline window; fail closed when the budget is exhausted | Medium; cannot measure power-off duration without an RTC, so the budget is either conservative or bypassable | Better than A for short outages; complex | Only viable with an RTC or a secure monotonic time source; not available today |
| D. Hardware time source | Battery RTC or secure element with authenticated time | Strongest | Adds hardware and provisioning | Future option; owner decision |

### 9.4 Recommended policy

**For actuating commands (`feed_now`, `reset_faults`):**

- Define `time_trusted` as: `time(nullptr) > 1700000000`, the clock was synchronised at least once since boot, and the time since the last successful NTP sync is below a configured maximum (for example 24 hours).
- If `time_trusted` is false: reject with `403 clock_untrusted`. The response includes `clock_synced:false` and `retry_after_sync:true`. The command is not admitted; no journal record is created.
- If trusted: enforce `not_before - 300 s <= now <= not_after + 300 s`. Reject outside the window with `403 grant_expired` or `403 grant_not_yet_valid`.
- The clock requirement applies before journal admission; an unsynced command never consumes a slot.
- Status, health, telemetry, grant management, and ack remain available when the clock is untrusted.
- `tare_scale` does not actuate. It may be allowed with a valid grant when the clock is untrusted, but the response must carry `clock_trusted:false`, and it must not be treated as a safety action or allowed while the device is in an e-stop/fault lockout.

**For emergency stop:**

- If the clock is trusted and the grant is expired/revoked, reject (`403`) by default and do not stop. Whether a valid signature from an expired or revoked grant may stop anyway is part of D-04; the safe direction is to allow the stop, but the abuse/availability trade-off is an owner decision.
- If the clock is untrusted, the device cannot determine expiry. The recommended policy is to **allow** a correctly signed, known, non-revoked key to stop, because stopping is the fail-safe direction and refusing could be worse. The response flags `clock_trusted:false`. This is an explicit owner decision (D-04); the alternative is to refuse network e-stop until NTP syncs, leaving serial `s` and the physical stop.
- An invalid signature or unknown key is always rejected, trusted clock or not.

**For grant lifetime and rotation:**

- Use short lifetimes so that offline revocation exposure is bounded: for example, 30 days for an operator key and 90 days for the owner key. Shorter is safer but requires more frequent online refresh. This is an owner decision (D-07).
- Do not issue unlimited-lifetime grants by default. If the owner requires indefinite offline operation, the grant must be marked as such in the UI and the risk (no expiry enforcement, no revocation while offline) must be accepted explicitly.

### 9.5 Revocation while offline

Revocation is not solvable by sequence numbers or local expiry alone. The practical controls are:

1. **Short grant lifetimes** bound how long a revoked phone remains usable offline.
2. **Cloud revocation delivery** when the device is online: backend marks the grant revoked, device fetches the revocation list (or a signed revocation record) during its authenticated cloud sync, and persists the revocation.
3. **Physical pairing-window revocation**: an owner with physical access can open the pairing window and delete a grant, even if the cloud is unreachable. The revoked phone does not need to be present.
4. **Factory reset/ownership transfer**: erase grants and the journal, rotate the device identity if required, and re-enroll.
5. **UI warning**: the app must show "offline: revocation may be delayed until the device reconnects or the grant expires." It must not claim immediate revocation.

The owner must accept that a lost phone cannot be revoked instantly while the device is offline. The alternative (fail closed on any unsynced/uncertain state) is stronger but conflicts with local-first availability.

### 9.6 NTP trust

If the threat model includes a LAN attacker, unauthenticated NTP is a weakness: shifting the clock forward can expire grants early (denial of service) or backward can revive an expired grant (if the policy only checks the local clock). Options:

- Use an authenticated time source (signed time from the backend over TLS) when online.
- Use an RTC or secure element.
- Accept the risk with short grant lifetimes and monitor for large clock jumps; log and flag jumps greater than a threshold.
- Do not silently trust `time(nullptr)` as an authorisation input without documenting the NTP assumption.

This is an owner decision (D-08).

---

## 10. Unified Physical Enrollment and Account Authorization Flow

### 10.1 The two authorisation systems

The design needs two distinct mechanisms because the device has two different relationships:

| Mechanism | Direction | Purpose | Trust root | Key location |
|---|---|---|---|---|
| **Cloud device identity (device JWT)** | ESP32 -> Supabase | Authenticate device polling, telemetry upsert, command result PATCH, revocation fetch | Supabase/JWT issuer (asymmetric ES256; backend private key) | Device private key in ESP32 NVS; JWT in RAM; issuer private key server-side |
| **Local application grant** | Flutter -> ESP32 (LAN) | Authorise a phone to sign local commands directly to the device | Backend grant-signing key (separate from JWT key) | App private key in platform secure storage; grant public key in ESP32 NVS; grant-root public key pinned in firmware |

They can share a backend and the same account ownership data, but they must not share a private signing key. A compromise of the device JWT issuer must not allow forging local grants, and a stolen phone grant must not allow impersonating the device to the cloud.

### 10.2 Device identity

- On first boot (or after a factory reset), the ESP32 generates a P-256 key pair using `esp_random()` as the seed.
- The private key is stored in NVS. Without NVS/flash encryption, it is readable by anyone who can dump flash; this is a documented limitation (D-05).
- The public key is exported in SubjectPublicKeyInfo (DER) form. The device computes `device_key_fingerprint = SHA-256(public_key_der)` and a stable `device_id` (for example, a UUID derived from the fingerprint, or a provisioned UUID stored alongside the key). The ID must be unique and must not be reused after a factory reset unless the key is also retained.
- The public key and fingerprint are shown over the physical channel (serial console/QR label) and in the app during enrollment. The fingerprint is not a secret, but its **match** is the proof that the user is enrolling the intended physical device.
- A public `device_id` or the existing `device_key` string is not authentication. Possession of the private key must be proven.

### 10.3 Enrollment ceremony

The ceremony must bind four facts: the physical device, its public key, the authenticated Supabase account, and the application key that will be granted. A possible end-to-end flow:

1. **Factory reset / first boot:** the device has no owner, no grants, and no journal history. It starts in an unprovisioned state; it does not accept commands.
2. **Open the pairing window physically:** the owner holds a button or issues a serial command (for example `p`) within a bounded window (for example 5 minutes). The device prints or displays:
   - `device_id`;
   - the device public-key fingerprint;
   - a one-time pairing code (short, random, expires with the window).
3. **Owner signs in to Supabase** in the app. The app has an authenticated user JWT. The app scans the QR code or receives the fingerprint/code over the local channel.
4. **Create/bind the device row:** the app calls an Edge Function (or equivalent backend) with the user JWT, `device_key`/`device_id`, public key, fingerprint, and pairing code. The backend:
   - verifies the user JWT;
   - verifies the pairing code was issued by this device (or accepts it only inside the window);
   - creates or updates the `devices` row with `user_id = auth.uid()`, `device_key`, and the device public key/fingerprint (the current schema has no public-key/fingerprint columns; this requires a schema addition, not applied in this review);
   - records the enrollment time and a monotonic enrollment serial.
5. **Device proves possession:** the backend returns a random challenge. The app relays it to the device over the local channel. The device signs `CCENROLL1\n<device_id>\n<challenge>\n<server_time>` with its private key. The app returns the signature. The backend verifies it against the stored public key.
6. **Issue the device credential:** the backend issues a short-lived device JWT (audience `device`, subject = device row ID, claims `device_id`, `role: device`) after the proof. The device uses it for cloud polling. The JWT is kept in RAM or in NVS only until expiry; it is not a permanent secret. On expiry, the device repeats a signed challenge to refresh.
7. **Generate the application key:** the app generates a P-256 key pair in platform secure storage (Keychain/Keystore or an app-private key store). It computes `key_id = SHA-256(SPKI)[0..15]`.
8. **Issue the grant:** the app sends the public key, `key_id`, requested permissions, and the user JWT to the backend. The backend verifies that the user owns the device row, then signs a grant with the **grant-signing key**. The grant binds:
   - `device_id`;
   - `key_id` and the full app public key;
   - permissions (feed, e-stop, reset, tare);
   - `not_before`, `not_after`;
   - `grant_serial` (monotonic per device);
   - `issued_at`, `issuer`, `version`.
9. **Install the grant locally:** while the pairing window is open, the app posts the grant (and proof of the pairing code) to `POST /v1/grants` on the device. The device verifies the pinned grant-root signature, `device_id`, key ID, serial, times, and permissions, then stores it in the grant store. The grant is not accepted outside the pairing window unless it arrives over an authenticated cloud channel with a valid device JWT and a signed revocation/update record.
10. **Confirm fingerprint:** the app displays the device fingerprint it saw during pairing; the owner compares it with the physical label/console. A mismatch aborts. This prevents enrolling a different device on the same LAN.
11. **Close the window:** the device closes the pairing window automatically after success or timeout. A second grant can be installed later by reopening the window (or via cloud, if supported).
12. **Audit:** the backend records the enrollment, the device public key, the app key ID, the grant serial, and the account. The device logs the grant installation and the key ID.

### 10.4 Trust roots and key custody

| Key / secret | Lives in | Required protection |
|---|---|---|
| Device private key (P-256) | ESP32 NVS | Flash/NVS encryption strongly recommended; otherwise physical flash read compromises cloud identity (not local actuation) |
| Device public key / fingerprint | ESP32 NVS + Supabase `devices` row | Public; integrity protected by enrollment |
| App private key (P-256) | Flutter platform secure storage / Keystore/Keychain | Non-exportable where possible; software storage compromise documented if not hardware-backed |
| App public key / grant | ESP32 grant store + backend | Public; grant signed by grant root |
| Grant-root private key | Backend secret manager only | Never in firmware or Flutter |
| JWT signing private key | Backend secret manager only | Separate from grant root; ES256 recommended so verifiers use a public key |
| Supabase service-role key | Backend secret manager only | Never in firmware or Flutter |
| Supabase publishable/anon key | Firmware and app (current) | Public by design, but not an authorisation credential; RLS and grants still required |
| TLS CA bundle | Firmware | Used to verify Supabase/backend TLS; replaces `setInsecure()` |
| Grant-root public key | Firmware (pinned) | Integrity protected by firmware signature/secure boot if available |

No service-role key, Supabase signing secret, or backend private key may be embedded in firmware or Flutter. The current firmware sends only `apikey: <anon>` and calls `setInsecure()`; both must change before cloud device identity is meaningful.

### 10.5 Ownership transfer and device reset

**Ownership transfer** must not be a database-only change. A new owner who can edit `devices.user_id` but does not control the physical device could otherwise inherit control of a device still holding the old owner's grants.

Recommended flow:

1. New owner authenticates and requests transfer.
2. Old owner confirms (or an explicit support/owner recovery path is used).
3. The device must be physically placed in pairing/reset mode. A cloud-only transfer is not sufficient.
4. The device erases all grants and the journal (or at least revokes all grants and rotates keys), generates a new device key (or re-proves the old one), and re-enrolls to the new account.
5. The backend marks the old grants revoked and records the transfer serial.
6. If the device is not physically available, the transfer is pending; the old owner retains control until the device is reset. This is deliberate.

**Factory reset** means:

- erase the journal (replay history reset);
- erase all grants;
- rotate the device key if the threat model requires it;
- keep calibration only if it is not sensitive and the owner chooses to retain it;
- require re-enrollment with a new app key;
- log a recovery counter outside the erased regions.

Because journal erase resets the high-water, grant rotation is mandatory after a factory reset before ordinary commands are enabled.

### 10.6 Threat notes

| Threat | Mitigation | Residual risk |
|---|---|---|
| Public device ID guessed | Private-key challenge during enrollment and device JWT | None if proof is required |
| LAN attacker races the pairing window | One-time code + fingerprint comparison + short window | Attacker with physical access can still interfere |
| Attacker installs a grant for their own key | Grant must be signed by the grant root and bound to the owner's device row; pairing window required | Backend compromise |
| Stolen phone | Short grant lifetime + revocation when online + physical revoke | Offline device cannot learn revocation immediately |
| Flash read extracts device key | Flash/NVS encryption, secure boot | Disabled today; documented limitation |
| MITM on cloud TLS | Certificate verification; remove `setInsecure()` | No pinning today; CA trust depends on the bundle |
| Replay of a captured local command | Sequence high-water + fingerprint + signature | If the journal is erased without grant rotation, replay window resets |
| Malicious backend issues a grant | Backend is the trust root; owner account security matters | Out of scope for firmware |

---

## 11. Corrected Transport Rules

### 11.1 The governing rule

> **One command, one transport, chosen before any request bytes are sent. A command never changes transport after transmission.**

The original report stated this rule but then contradicted it in the ambiguous-response path ("reconcile `GET /v1/commands/{id}` then cloud"). A local-only command has no Supabase row, so a cloud lookup is either a phantom lookup or an implicit second command. The corrected rules below remove that path.

A command has exactly one **transport binding** for its lifetime:

| Binding | Created where | Authoritative result source |
|---|---|---|
| `local` | Device journal only | Device `GET /v1/commands/{id}` |
| `cloud` | `commands` row plus the signed command envelope | Supabase row updated by the device |

The binding is decided once, before transmission, and recorded in the app's outbox. It is not inferred from "which one answered".

### 11.2 Transport selection

Selection happens **before** any bytes are sent and uses a bounded reachability check:

1. If the app has a stored local endpoint and `GET /health` succeeds within the short health timeout, and the app has a locally installed, unexpired grant for that device, choose `local`.
2. Otherwise, if the device is enrolled to the account and the backend/cloud path is reachable, choose `cloud`.
3. Otherwise, do not create a command. Show "device unreachable"; the user may retry the reachability check, which is not a command attempt.

Rules:

- The health check is not authorisation. It only chooses a path.
- A stale `health` success does not override a failed command attempt; selection is complete once the command is transmitted.
- The app must never send the same logical command on both transports. If the user explicitly wants a second attempt, that is a new command with a new ID, and only after the first attempt is proven not delivered.
- The command ID is generated by the app before transmission, persisted in the outbox, and reused for every retry. The current Flutter repository lets the database generate the ID (`supabase_command_repository.dart` inserts without `id`); that must change for the local path and for cloud retry identity.

### 11.3 Local command path

1. App signs the canonical request (`CCREQ1`, Section 4.3) with the application key.
2. App `POST /v1/commands` to the device over the LAN.
3. Device verifies signature, key, grant, clock policy, sequence, and journal capacity; writes `queued` plus the commit head; returns `202` only after verified readback.
4. Device executes under the lifecycle rules in Section 7.
5. App polls `GET /v1/commands/{id}`. GET is read-only and never mutates the record.
6. App persists the terminal result and sends `POST /v1/commands/{id}/ack`.
7. **No Supabase row is created, read, or patched for a local command.** The cloud database is not a reconciliation source for it.

Local-only means local-only. Telemetry may still flow to the cloud independently; that does not make the command a cloud command.

### 11.4 Cloud command path

The cloud path must become a real authenticated path, not an anon-key table insert that the device happens to poll.

1. The app creates a client-side command ID and a signed command envelope (`CCREQ1` plus signature), then submits it to a backend endpoint (Edge Function or equivalent) with the user JWT.
2. The backend verifies the user owns the device, then writes the `commands` row containing the command ID, the signed envelope, the target device, and status `pending`. The backend does not strip the app signature; the device must verify it.
3. The device authenticates to Supabase with a **device JWT** (Section 10), fetches commands for its own device ID, and verifies the envelope signature against the granting application key, plus grant validity and sequence.
4. The device admits the command to the journal with `origin = cloud`, executes it, and patches the terminal status/result using its device JWT.
5. The device marks the journal record cloud-acked only after the Supabase PATCH is confirmed, as the current `journalMarkAcked` already intends.
6. The app observes the result through Realtime or polling of the `commands` row and records it locally. Cloud-origin results do not use the local ack endpoint.

Required backend/database properties:

- Table privileges for `authenticated` on `commands`, `devices`, `device_state`, and related tables (the current `001_init.sql` relies on RLS without explicit `GRANT`s; only `002_users.sql` grants table privileges). RLS without table privileges fails closed.
- A device role/policy that can select only its own device's commands and update only result fields (for example `status`, `result`, `result_at`), not arbitrary columns.
- No service-role key in the app or firmware.
- The anonymous/publishable key may remain in the app for Supabase client bootstrap, but it is not an authorisation credential and must not be the only thing protecting command insertion.

These requirements imply schema additions (signed envelope, explicit client command ID, result fields, device-role policies). They are recommendations for a future migration and were not applied in this review.

The current firmware polls with `apikey: <anon>` and `setInsecure()`. Both are placeholders, not a security model. Until the device JWT and TLS verification exist, the cloud path should be treated as untrusted and should not be the only way to stop the machine.

### 11.5 The four transport states

The app's outbox must use explicit states, not a boolean "sent".

| State | Meaning | Permitted next action |
|---|---|---|
| `confirmed_not_delivered` | The request provably never left the app: DNS/connect/TLS failed before any request bytes, or the transport was known unavailable before transmission. | Retry the same ID, or let the user create a new command. |
| `durably_admitted` | A `202` with `durable:true` was received (local), or the backend confirmed the row was committed and the device acknowledged admission (cloud). | Poll the same transport; never create a second ID for the same intent. |
| `unknown_after_timeout` | Bytes may have been sent, but no definitive response was received (timeout, connection reset after send, app killed). | Query the **same** transport with the same ID; do not fail over; do not create a new ID automatically. |
| `unknown_after_eviction` | The same transport proves the record existed but has been evicted, or only the high-water proves the sequence was used. | Show "result no longer available"; do not resend; do not claim failure or success. |

Terminal outcomes (`accepted`, `rejected`, `not_executed`, `uncertain`) are separate from these transport states. A command can be `durably_admitted` and later terminal; the outbox keeps both the transport state and the result. For a cloud command, `durably_admitted` means the backend transaction committed the command row; the device's journal admission is reported separately through the row status. It is still not permission to resend on another transport.

The original report used "not_delivered" without defining when it is provable, and allowed a "fresh 202". Those are replaced by the four states above and by the admission retry rule in Section 7.7.

### 11.6 Retry rules

- Retries reuse the **byte-identical** canonical request: same ID, key ID, sequence, timestamp, method, path, and body. A changed timestamp changes the signature and the fingerprint and is treated as a different request.
- Retry with bounded exponential backoff and a user-visible attempt counter. The outbox persists across app restarts.
- A timeout is not permission to create a new ID. A new ID is permitted only after `confirmed_not_delivered` and an explicit user action.
- A `409 id_body_mismatch` is a client bug or a corrupted outbox; stop retrying and surface it. Never "fix" it by changing the ID silently.
- A `409 sequence_replay` means the request was already used or the app's sequence state is stale; stop and require a re-sync of the grant/sequence, not a new ID. The 409 body should include the current high-water for the calling key so the app can advance its counter safely; it must not expose other keys.
- A `503 journal_recovery_required` means the device is locked; stop retrying ordinary commands and show the recovery requirement. Do not switch to cloud for the same intent.
- A `503 journal_unavailable` on a status read means "cannot prove", not "not found".

### 11.7 Cloud fallback rules

Cloud fallback is allowed only when **all** of these are true:

1. The command was never transmitted on the local transport (state is `confirmed_not_delivered` with proof, not a timeout).
2. The local endpoint is known unavailable (health failed or the endpoint is unset).
3. The device is enrolled and the cloud path is authenticated.

Cloud fallback is forbidden when:

- a local request may have been sent (`unknown_after_timeout`);
- the local device returned `202` (`durably_admitted`);
- the local device returned a terminal result;
- the local device is in journal lockout (`503 journal_recovery_required`). Lockout is not a reason to route around the journal; the cloud command would hit the same lockout on the device.

### 11.8 What "reconcile" means on each transport

| Binding | Reconciliation query | Never do |
|---|---|---|
| local | `GET /v1/commands/{id}` on the same device | Query Supabase for the ID; create a cloud row; send the command to the cloud |
| cloud | Read the `commands` row by ID through the authenticated app/backend | Query the LAN device; send the same ID locally |

If the chosen transport is permanently gone (device reflashed, row deleted, grant revoked), the app marks the command `unknown_after_eviction` or `confirmed_not_delivered` according to the last proof it has. It does not invent a result.

### 11.9 Emergency stop transport

- Prefer the local path when the app is on the LAN and has a valid grant: it has the lowest latency and does not depend on the cloud.
- If the local path is provably unavailable before any bytes are sent, the app may offer a cloud e-stop as an explicit second action. It must not silently fail over after a local attempt may have arrived.
- A cloud e-stop is delayed by the device's polling interval and the backend; the UI must say so. It is not a substitute for the physical stop or serial `s`.
- The device must never accept an unauthenticated network e-stop merely because it is an emergency. Section 8 defines the authorisation and durability split.

### 11.10 Discovery and endpoint configuration

The current app stores a manual host/port (`esp32_settings.dart`) and only calls `/health` and `/telemetry` (`esp32_client.dart`). That is sufficient for Stage 1 diagnostics. For local commands:

- Keep manual/QR endpoint entry as the baseline; mDNS is optional and must not be the only discovery mechanism.
- The endpoint must be bound to the enrolled device ID and public-key fingerprint, not just an IP address. A DHCP lease change must not silently point commands at a different device.
- The app must refuse to send a local command if the `/health` device ID or fingerprint does not match the enrolled device. `/health` (or a dedicated identity endpoint) must expose the device public-key fingerprint; the current `/health` exposes only `device_id`.
- TLS on the LAN is optional only if the command signature and fingerprint binding are enforced; without them, plain HTTP is trivially interceptable. The signature protects integrity and authenticity of the command, but not confidentiality. Do not describe HTTP as "secure" merely because commands are signed.

### 11.11 Verified current transport facts

- The firmware's local HTTP server registers `GET /health` and `GET /telemetry` (verified: `httpServer.on("/health", ...)` and `httpServer.on("/telemetry", ...)`), plus a 404 handler. There is no command, status, or ack endpoint. The Flutter `Esp32Client` matches those two GETs.
- The Flutter `Esp32Client` implements only `GET /health` and `GET /telemetry`; it has no command, status, or ack method.
- The Flutter command repository inserts into Supabase without an ID; the screen's `_sendCommand` then waits on a Realtime stream, so there is no local transport and no retry identity.
- The firmware cloud task polls Supabase and uses `setInsecure()`; there is no device JWT and no certificate verification.

These are verified facts, not recommendations.

---

## 12. Verified Partition and Flash Findings

### 12.1 Evidence standard and limitation

The current partition table was decoded from the built `firmware/esp32/.pio/build/esp32dev/partitions.bin`, and the image sizes were measured from a successful `platformio run`. The board manifest and `sdkconfig` were read from the installed platform.

**Limitation:** no ESP32 was connected during this review. `platformio device list` returned no ports, and `esptool` is not importable from the PlatformIO virtual environment. The physical flash chip, its real capacity, and the current runtime NVS usage are therefore **not verified**. Any partition change requires `esptool flash_id` and a full flash backup first.

### 12.2 Current partition table (verified from `partitions.bin`)

| Label | Type | Subtype | Offset | Size | Size (bytes) |
|---|---|---|---:|---:|---:|
| `nvs` | data | nvs (2) | `0x9000` | `0x5000` | 20,480 |
| `otadata` | data | ota (0) | `0xE000` | `0x2000` | 8,192 |
| `app0` | app | ota_0 (16) | `0x10000` | `0x140000` | 1,310,720 |
| `app1` | app | ota_1 (17) | `0x150000` | `0x140000` | 1,310,720 |
| `spiffs` | data | spiffs (130) | `0x290000` | `0x160000` | 1,441,792 |
| `coredump` | data | coredump (3) | `0x3F0000` | `0x10000` | 65,536 |

The table is consistent with a 4 MB flash device: the last partition ends at `0x400000`. The table itself is at `0x8000`; the first partition starts at `0x9000`. The `partitions.bin` artifact is 3,072 B, which is the conventional maximum table size before `0x9000`.

### 12.3 Current image and headroom (verified)

From the successful build:

- Program (ELF segments): **1,272,700 B** of the app partition's 1,310,720 B (97.1%).
- `firmware.bin`: **1,305,520 B**.
- App slot slack against `firmware.bin`: **5,200 B**.
- RAM: **51,816 B** of 327,680 B (15.8%).

The 5,200 B margin is not enough for a journal v2 codec, SHA-256 fingerprint handling, grant verification, a new HTTP surface, and diagnostics. The original report's note that the image is "close to the limit" is correct; its proposal to enlarge the app slots is necessary, not optional.

### 12.4 Board and build configuration (verified)

- Board manifest `esp32dev.json`: 4 MB flash, 327,680 B maximum RAM, 240 MHz CPU, 40 MHz flash.
- `sdkconfig`: `CONFIG_ESPTOOLPY_FLASHSIZE_4MB=y`, `CONFIG_ESPTOOLPY_FLASHSIZE="4MB"`.
- `CONFIG_SECURE_FLASH_ENC_ENABLED` is **not set**; `CONFIG_SECURE_BOOT` is **not set**.
- No NVS encryption configuration is present (`CONFIG_NVS_ENCRYPTION` is absent; the NVS security-provider component is not enabled).
- `CONFIG_ESP_PHY_CALIBRATION_AND_DATA_STORAGE=y`.
- `CONFIG_ESP_WIFI_NVS_ENABLED=y`.
- `CONFIG_ESP_TASK_WDT_EN=y`, 5 s task watchdog; `CONFIG_ESP_INT_WDT=y`, 300 ms interrupt watchdog.
- `CONFIG_MBEDTLS_ECDSA_C=y`, `CONFIG_MBEDTLS_ECP_DP_SECP256R1_ENABLED=y`, `CONFIG_MBEDTLS_HARDWARE_SHA=y`; `mbedtls_ecdsa_verify` and SHA-256 symbols are present in the current image map.
- Platform: `espressif32` 8.0.0, Arduino-ESP32 3.3.12, ESP-IDF 5.5.5.

The cryptography needed for signatures is present in the image. What is missing is certificate verification, key storage, enrollment, and the code that uses them. The original report's "crypto is already in the image" statement is true only in that narrow sense.

### 12.5 Proposed 4 MB layout

| Label | Type | Subtype | Offset | Size | Size (bytes) |
|---|---|---|---:|---:|---:|
| `nvs` | data | nvs | `0x9000` | `0x5000` | 20,480 |
| `otadata` | data | ota | `0xE000` | `0x2000` | 8,192 |
| `app0` | app | ota_0 | `0x10000` | `0x1E0000` | 1,966,080 |
| `app1` | app | ota_1 | `0x1F0000` | `0x1E0000` | 1,966,080 |
| `journal` | data | nvs | `0x3D0000` | `0x20000` | 131,072 |
| `coredump` | data | coredump | `0x3F0000` | `0x10000` | 65,536 |

Arithmetic check:

- Offsets are contiguous and end at `0x400000` (4 MB).
- App slots are equal (`0x1E0000` each = 1.875 MiB), so OTA remains symmetric.
- Slot slack against the current `firmware.bin`: 1,966,080 - 1,305,520 = **660,560 B** (about 33.6% of the slot).
- Slot slack against the ELF program size: 1,966,080 - 1,272,700 = 693,380 B.
- `journal` is 32 NVS pages (131,072 / 4,096), 32 x 126 = 4,032 entries, with `available_entries` reserving one page (126), leaving 3,906 data entries.
- `coredump` is retained; crash diagnostics are not sacrificed.
- The default `nvs` stays at 20 KB for PHY/Wi-Fi and Arduino preferences.
- No filesystem partition remains. The firmware currently uses no filesystem (verified: no SPIFFS/LittleFS/FFat calls in the firmware sources; the only SPIFFS mention is a comment in an unrelated example file). If a filesystem is needed later, use external storage or a future repartition; do not put the journal back into the shared NVS.

### 12.6 Why a dedicated NVS journal partition

The corrected snapshot is 2,272 B, which is 71 data entries plus 2 overhead entries (73). Two snapshots plus a 24 B head plus four grants and namespaces approach 180 live entries. On the current 20 KB `nvs` partition (630 entries, 504 available after the reserved page) that fits at rest, but:

- Every snapshot write allocates a 73-entry run; garbage collection must relocate live entries.
- `available_entries` can look sufficient while fragmentation still returns `ESP_ERR_NVS_NOT_ENOUGH_SPACE`.
- PHY calibration and Wi-Fi data share the partition; `WiFi.persistent(false)` does not necessarily disable PHY calibration storage.
- A failed journal write is a safety event (no admission, or an unjournaled e-stop). The storage should not compete with unrelated keys.

A 128 KB partition gives 32 pages, which is ample for A/B snapshots, head, grants, and tombstones, with room for GC. It also isolates journal wear from Wi-Fi/PHY keys.

### 12.7 What must be verified on hardware before applying

1. `esptool.py --port <port> flash_id` (or the PlatformIO equivalent) to record the chip manufacturer, device, and detected flash size. Do not trust the board manifest alone; clone boards vary.
2. Full flash backup (`read_flash 0 0x400000 backup.bin`, or the detected size) before any partition change.
3. Confirm the bootloader is compatible with the new table (the standard Arduino-ESP32 bootloader is; verify by booting).
4. Confirm OTA works from `app0` to `app1` and back after the table change.
5. Confirm `nvs_flash_init_partition("journal")` succeeds after an explicit one-time erase of the new region, and that the default `nvs` still contains the expected PHY/Wi-Fi keys.
6. Record `nvs_get_stats` for both partitions at boot and after a simulated full journal.
7. Confirm the physical flash is at least 4 MB; if it is larger, the layout can be revisited, but do not assume it.

### 12.8 Risks and rollback

| Risk | Impact | Mitigation |
|---|---|---|
| Wrong offsets or sizes | Device does not boot; USB reflash required | Verify the sum is `0x400000`; back up flash; test on a bench board |
| Flash is smaller than reported | Partition write fails or overlaps | `flash_id` first; abort on mismatch |
| Journal region contains old SPIFFS data | `nvs_flash_init_partition` fails or reads garbage | One-time provisioning erase of the `journal` region, explicitly, not on every boot |
| OTA image grows beyond the new slot | Update fails | 660 KB current slack; measure after each stage; keep verbose logs behind a flag |
| Rollback to the old table | Old app slot is smaller; the new image may not fit | Rollback requires USB reflash of both the old table and old app; document it |
| NVS wear | Journal writes wear the partition | 128 KB / 32 pages spreads wear; GC amplification measured in tests; not the primary limit |
| `Preferences` hides errors | Cannot distinguish `REMOVE_FAILED` from other failures | Use direct `nvs_*` calls for the journal |

**Rollback limit (corrected):** after v2 admits its first command, rolling back to v1 firmware is not lossless. The v1 blob is stale, v2 records are ignored, and the v1 sequence/replay history does not exist. Rollback is safe only before the first v2 admission, or as a deliberate recovery that also rotates grants. This corrects the original report's "reversible by firmware rollback" claim.

---

## 13. Updated Stage 1 Scope

### 13.1 Why the original Stage 1 no longer holds

The original plan described Stage 1 as journal storage only, with "zero new endpoints, zero crypto, zero behaviour change". That framing is no longer accurate:

- A journal that can prove its newest committed generation must be able to **refuse** ordinary admission when it cannot. That is a behaviour change, and it is the point of the design.
- The v1 blob must be migrated, and the v2 format must be written with a head record. The on-flash representation changes.
- The journal must use the NVS API directly, because `Preferences` cannot report `ESP_ERR_NVS_REMOVE_FAILED` or commit failures distinctly.
- The acknowledgement model changes even for cloud-origin commands: a record is not evictable until the Supabase PATCH is verified, and a status read never clears an obligation.
- The 5,200 B image headroom means the partition change is a prerequisite, not a later optimisation.

Stage 1 is therefore a **durable-journal foundation and recovery stage**, not a no-op refactor. It can still avoid user-visible local command APIs, but it cannot avoid changing boot and admission behaviour.

### 13.2 Objective and non-goals

**Objective:** replace the v1 journal with a v2 journal that:

1. proves its newest committed generation or enters an explicit lockout;
2. never silently falls back to older state or starts empty after corruption;
3. never executes from a torn or unverified record;
4. preserves terminal results until an origin-appropriate acknowledgement;
5. reports its trust state and recovery requirement truthfully.

**Non-goals (deferred to Stage 2 and later):**

- the authenticated local command endpoint (`POST /v1/commands`);
- application key pairs, grants, pairing, and enrollment UI;
- ECDSA verification on the HTTP request path;
- Flutter command/ack implementation;
- backend/Edge Function command pipeline;
- revocation delivery and ownership transfer;
- TLS certificate verification and device JWT issuance;
- any change to actuator control logic or safety thresholds.

Stage 1 may define the local API and ack contracts so that Stage 2 implements them without changing the journal schema. It must not expose an unauthenticated local command endpoint.

### 13.3 Work packages

| WP | Deliverable | Key requirements | Exit criteria |
|---|---|---|---|
| **W1** | Partition prerequisite and provisioning | Confirm flash ID and capacity; back up flash; adopt the 4 MB layout in Section 12.5; create the dedicated `journal` NVS partition; one-time erase/provision it; keep default `nvs` for PHY/Wi-Fi | `flash_id` recorded; offsets sum to `0x400000`; OTA works both directions; `nvs_flash_init_partition("journal")` succeeds; default NVS intact |
| **W2** | Journal codec | Fixed 2,272 B snapshot; explicit little-endian serialiser; CRC-32/ISO-HDLC with KAT; 128 B records; 24 B high-water entries; 24 B head; no struct overlay | Host tests J-01..J-10 pass; golden vector fixed; fuzz clean |
| **W3** | Direct NVS store | `nvs_open_from_partition`; `snap_a`, `snap_b`, `head`; `nvs_set_blob` + `nvs_commit`; readback and CRC verify; distinct error mapping for `REMOVE_FAILED`, `NOT_ENOUGH_SPACE`, commit failure; single writer | Tests N-01..N-16 pass; no admission without verified readback; no use of `Preferences` for the journal |
| **W4** | Trust, boot, and recovery | `VIRGIN`/`TRUSTED`/`LOCKED`; head-based boot decision table; v1 migration; lockout responses; recovery action with physical confirmation; mandatory grant rotation after erase; recovery counter outside the erased region | Tests N-02..N-09, N-15 pass; boot never starts empty from corruption; lockout visible in `/health` |
| **W5** | Lifecycle and durability ordering | `queued` -> `executing` -> `result`; admission writes head; executing/result do not; stop-before-journal for the existing cloud e-stop path; `queued` reboot -> `not_executed`; `executing` reboot -> `uncertain` | Reboot matrix R-01..R-12 passes; no actuation before verified `executing`; e-stop reports `durable:false` when unrecorded |
| **W6** | Acknowledgement model | Flags `local_ack_pending`/`cloud_ack_pending`; GET read-only; no TTL auto-ack; cloud ack only after verified PATCH; local ack contract (`CCACK1`, `POST /v1/commands/{id}/ack`) frozen and covered by host tests; endpoint compiled but gated behind auth | A-01, A-02, A-08 and the cloud ack path pass in the host harness; A-03..A-07 and A-09..A-11 are Stage 2; no status read mutates |
| **W7** | Observability | `/health` and `/telemetry` expose `journal_trust`, `journal_generation`, `journal_used`, `journal_capacity`, `journal_reason`, `recovery_required`; log codes for every failure; no secrets | Fields present on every boot; lockout distinguishable from normal; logs correlate with test IDs |
| **W8** | Test harness and bring-up | Host unit tests for codec/CRC/fingerprint; power-cut harness on hardware; NVS fault injection; latency measurement; OTA test; full-flash backup/restore drill | Section 14 Stage 1 subset green on hardware; documented power-cut results |

### 13.4 Sequencing and gates

1. **Gate G0 - owner decisions:** D-01 through D-04 recorded before W1 starts; D-05 recorded before any device key is provisioned. D-06 and D-09 may be defaulted for Stage 1 but must be written down.
2. **Gate G1 — hardware identity:** `flash_id`, full backup, and partition arithmetic verified before W1 modifies anything.
3. **Gate G2 — storage correctness:** W2 and W3 host tests green before W4 writes boot logic.
4. **Gate G3 — recovery:** W4 lockout/recovery tests green before W5 enables any admission path.
5. **Gate G4 — Stage 1 exit:** all Stage 1 tests in Section 14 green, no P0/P1 defects, rollback runbook written.

W2 can proceed on the host while W1 hardware verification is pending. W3 and later require the partition decision.

### 13.5 Resource budget

| Resource | Current | Headroom | Stage 1 expectation |
|---|---:|---:|---|
| Flash (`firmware.bin`) | 1,305,520 B | 5,200 B now; 660,560 B after repartition | Codec, NVS, trust state, diagnostics, and tests add well under 100 KB; measure after each WP |
| RAM | 51,816 B / 327,680 B | 275,864 B | Snapshot buffers (~4.6 KB for A/B), head, grants, and queues fit comfortably |
| NVS journal | — | 32 pages / 3,906 available entries | ~180 live entries at rest; ample GC room |
| Default NVS | 20 KB | unchanged | PHY/Wi-Fi/preferences only |

The flash budget is the reason the partition change is not optional. Do not delete safety logic, journal protection, authentication, or diagnostics to fit the old slot.

### 13.6 Definition of done

Stage 1 is done when:

- the new partition table is flashed on the target board and verified;
- v2 is the only journal format used for new admissions;
- boot proves the newest committed generation or locks out;
- no corrupt/torn snapshot is ever trusted;
- v1 migration is one-way and documented, and rollback is restricted to before the first v2 admission;
- the acknowledgement flags and cloud PATCH rule are enforced;
- `/health` and `/telemetry` expose the trust state;
- all Stage 1 acceptance tests pass on hardware, including power-cut tests;
- the rollback/recovery runbook exists and has been rehearsed.

### 13.7 Explicitly deferred

The local command endpoint, app keys, grants, enrollment, revocation, TLS pinning, device JWT, Flutter changes, and backend pipeline remain Stage 2+ work. Stage 1 must not pretend they exist, and the app must not offer a local command button until Stage 2 is complete.

---

## 14. Updated Acceptance Tests

The original report's T-03 ("corrupt both snapshots -> empty start") and T-06 ("GET makes the record acked") are **withdrawn**. They encode the unsafe behaviour this review corrects. They are replaced by N-07 (both invalid -> lockout) and A-01/A-02 (GET never mutates; no TTL). The remaining original tests are retained only where they still match the corrected contract.

**Stage 1 subset.** The Stage 1 exit gate uses J, F, N, R, P, S, the cloud ack path, A-01/A-02/A-08, and the serial/no-network e-stop cases. Tests that require grants, signatures, the local command endpoint, enrollment, or transport selection (A-03..A-07, A-09..A-11, E-01..E-06, C, U, TR, and G-01/G-02 with signed envelopes) are Stage 2. They are specified now so the contract is frozen, not because Stage 1 implements them.

Tests are grouped by area. "Host" means the codec/store can be tested on a development machine with a simulated NVS backend; "device" means real hardware and power control.

### 14.1 Journal codec and integrity

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| J-01 | CRC KAT | Compute CRC-32/ISO-HDLC over ASCII `123456789` | `0xCBF43926` |
| J-02 | CRC coverage | For each of 2,272 byte positions, flip each of 8 bits; also mutate every header field | Every mutation is rejected; no partial trust |
| J-03 | CRC field | Change only stored CRC bytes 20-23; separately zero them before computing | Mismatch rejected; correct recomputation accepted |
| J-04 | Length | Decode lengths 0..2,271 and 2,273..4,096 | Rejected; only 2,272 accepted |
| J-05 | Header invariants | Bad magic/version/header size/total size/record size/count/hwm count/capacity/flags/reserved | Rejected; no record used |
| J-06 | Record invariants | Empty slot all-zero; non-empty missing ID/fingerprint, bad enum, non-zero reserved, unterminated reason | Rejected; snapshot invalid |
| J-07 | High-water invariants | Duplicate key IDs; non-monotonic serial; `0xFFFFFFFF` high-water | Rejected; no silent wrap |
| J-08 | Round-trip | 10,000 generated valid snapshots -> encode -> decode | Byte-identical fields; CRC stable |
| J-09 | Golden vector | Fixed snapshot with known bytes/CRC | Matches the published golden file |
| J-10 | Endianness | Known record serialised on host and device | Identical byte layout |

### 14.2 Request fingerprint

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| F-01 | SHA-256 KAT | `SHA-256("abc")` | `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad` |
| F-02 | Stability | Rebuild the same canonical request | Same 32-byte fingerprint |
| F-03 | Sensitivity | Change one byte each in device ID, key ID, sequence, timestamp, method, path, body | Fingerprint changes every time |
| F-04 | Duplicate | Same ID + same fingerprint | Stored state/result returned; no re-execution |
| F-05 | Mismatch | Same ID + different fingerprint | `409 id_body_mismatch`; existing record unchanged |
| F-06 | Full digest | Inspect stored record | Full 32 bytes stored; no truncation |

### 14.3 A/B, head, and NVS recovery

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| N-01 | Power cut | Cut power at each write phase (snapshot, commit, head, executing, result, ack), 100 iterations per phase | Boot yields old or new complete state; never torn trust; never duplicate execution |
| N-02 | Head missing | Delete `head`, keep snapshots | `LOCKED`; no admission |
| N-03 | Head corrupt | Flip head CRC | `LOCKED`; no admission |
| N-04 | Head points invalid | Head slot CRC does not match | `LOCKED` |
| N-05 | Newest lost | Head generation > both snapshot generations | `LOCKED`; no fallback |
| N-06 | One invalid | One snapshot corrupted, head points to the valid one | `TRUSTED`; uses valid snapshot; invalid slot is next target |
| N-07 | Both invalid | Corrupt both snapshots | `LOCKED`; **never** empty start |
| N-08 | Higher valid | Valid snapshot generation > head, no head match | `TRUSTED`; adopt the completed transition |
| N-09 | Init failure | Make journal partition unreadable | `LOCKED`; no erase; no admission |
| N-10 | NVS full | Fill journal to capacity | `503 journal_full`; no `202`; no actuation |
| N-11 | `REMOVE_FAILED` | Inject `ESP_ERR_NVS_REMOVE_FAILED` | Distinct mapping; no durability claim; retry/lockout per policy |
| N-12 | Commit fail | Inject `nvs_commit` failure | `503`; no `202` |
| N-13 | Readback mismatch | Corrupt readback bytes | `503`; no `202` |
| N-14 | Generation overflow | Set generation to `UINT64_MAX` | `LOCKED`; no wrap |
| N-15 | Recovery | Erase journal, reinit, keep old grants | `LOCKED` for ordinary commands until grants rotated |
| N-16 | Default NVS | Inspect `nvs` after journal activity | PHY/Wi-Fi/preferences intact |
| N-17 | Failed-head cleanup | Snapshot write succeeds, head write fails; then retry and reboot at each stage | `503`, no `202`; cleanup marker or orphan recovered as `not_executed`; never executed; next generation exceeds the orphan |
| N-18 | Duplicate generation | Make both snapshots valid with the same generation | `LOCKED`; no arbitrary choice |

### 14.4 Reboot matrix

One device test per row of Section 7.3, with power cut forced at the named point and the device restarted.

| ID | Power-loss point | Expected boot state | Expected report |
|---|---|---|---|
| R-01 | Before `queued` write | No record | `not_delivered` if no `202` |
| R-02 | During `queued` write | Old or new complete snapshot | `not_delivered` or `queued`; no execution |
| R-03 | After `queued`, before head | Higher valid snapshot adopted | `queued` -> `not_executed` |
| R-04 | After head/`202`, before `executing` | `queued` | `not_executed`; no actuation |
| R-05 | During `executing` write | `queued` or `executing` | `not_executed` or `uncertain` |
| R-06 | After `executing`, before call | `executing` | `uncertain` |
| R-07 | During actuator start | `executing` | `uncertain`; boot forces outputs off |
| R-08 | After state-machine accept, before result | `executing` | `uncertain`; accepted fact lost |
| R-09 | During result write | `executing` or `result` | `uncertain` or stored result |
| R-10 | After result, before ack | `result` + obligation | Stored result; ack required |
| R-11 | During ack write | Old or new obligation | Result preserved; ack idempotent |
| R-12 | After ack and eviction | No record; high-water retained | `unknown_after_eviction`; never success/failure |

Additional lifecycle tests:

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| R-13 | Accepted != completed | `feed_now` accepted | API says `accepted`; no claim that the auger finished |
| R-14 | Duplicate delivery | Re-send same ID/fingerprint after result | Stored result replayed; no actuation |
| R-15 | Ambiguous admission | Fail head write, retry same ID | Duplicate if persisted; `202` only if provably absent; never blind execution |
| R-16 | Evicted replay | Evict record, replay same ID/sequence | `unknown_after_eviction` / `sequence_replay`; no execution |

### 14.5 Acknowledgement

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| A-01 | GET read-only | Admit, execute, GET terminal result repeatedly | Record unchanged; obligation remains |
| A-02 | No TTL | Advance device uptime beyond any retention period | Obligation remains; no auto-ack |
| A-03 | Wrong key | Ack signed by a different key | `403 key_mismatch`; no change |
| A-04 | Non-terminal | Ack a `queued`/`executing` record | `409 not_terminal`; no change |
| A-05 | Result mismatch | Ack with wrong result/`result_at` | `409 result_mismatch`; no change |
| A-06 | Idempotent | Ack twice | Second `200`; state unchanged |
| A-07 | Expired/revoked key | Ack with the record's key after grant expiry/revocation | Allowed if public key retained; obligation clears |
| A-08 | No eviction | Fill slots with unacked terminal records | New admission `429`; unacked records retained |
| A-09 | Eviction report | Evict after ack, then query | `unknown_after_eviction`; not `failed` |
| A-10 | HWM survives | Evict record, replay lower sequence | `409 sequence_replay` |
| A-11 | Tombstone | Delete grant while unacked record exists | Ack still verifiable or explicit `403 key_unavailable`; no silent success |

### 14.6 Emergency stop

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| E-01 | Valid, durable | Valid grant + time; journal healthy | Stop called; `executed:true`, `durable:true`; both gates LOW |
| E-02 | Valid, unjournaled | Valid grant; inject NVS failure | Stop called; `executed:true`, `durable:false`, `estop_executed_unjournaled` |
| E-03 | Bad signature | Invalid signature | `401`; no stop |
| E-04 | Unauthorised | Expired/revoked under trusted time | Default `403`, no stop; if D-04 allows stop-on-valid-signature, stop with `grant_state:"expired_or_revoked"` and durability reported honestly |
| E-05 | Lockout | Journal `LOCKED`; valid grant | Stop called; `durable:false`; lockout reported |
| E-06 | Auth unavailable | Grant store unreadable | `503 auth_unavailable`; no network stop; serial `s` works |
| E-07 | Serial independent | Journal locked, no Wi-Fi | Serial `s` stops actuators |
| E-08 | Priority latency | Full command queue + slow HTTP client; p99 over 100 runs | Stop latency < 1 s, or direct safety path proven |
| E-09 | Duplicate | Same ID/fingerprint twice | Idempotent; no double side effect |
| E-10 | Replay | Old stop with lower sequence, new ID | Rejected as replay; physical stop remains available |

### 14.7 Clock and grant expiry

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| C-01 | Untrusted ordinary | No NTP; ordinary actuating command | `403 clock_untrusted`; no slot consumed; no actuation |
| C-02 | Window edges | Trusted time at `not_before - 300`, `not_before`, `not_after`, `not_after + 300`, and one second outside each edge | Accept the four in-window points; reject the outside points |
| C-03 | Not yet valid | Trusted time before `not_before` | `403 grant_not_yet_valid` |
| C-04 | E-stop exception | No NTP; valid, non-revoked key | Behaviour per D-04; if allowed, `clock_trusted:false` |
| C-05 | NTP jump | Move clock backward/forward beyond threshold | Logged and flagged; policy applied |
| C-06 | Power cycle | Reboot without NTP | `time_trusted:false`; untrusted policy enforced |

### 14.8 Enrollment and authorization

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| U-01 | Pairing window | Open `p`, wait past timeout | Window closes; no grant accepted after timeout |
| U-02 | One-time code | Reuse a consumed pairing code | Rejected |
| U-03 | Fingerprint | Present a different device's fingerprint | Enrollment aborts |
| U-04 | Device proof | Backend challenge signed by device key | Verified; wrong key rejected |
| U-05 | Grant root | Grant signed by a non-root key | Rejected |
| U-06 | Grant serial | Install lower/equal serial for same key | Rejected; high-water preserved |
| U-07 | Ownership transfer | Cloud-only `user_id` change | Transfer pending; device requires physical confirmation |
| U-08 | Factory reset | Reset with old grants | Journal and grants erased; old keys rejected |
| U-09 | Secret leakage | Inspect serial logs, `/health`, `/telemetry`, app logs | No private key, JWT, or service-role key |
| U-10 | Anon key only | Cloud command without device JWT | Rejected by backend/RLS |

### 14.9 Transport

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| TR-01 | Local-only | Send local command; query Supabase `commands` | No row created for that ID |
| TR-02 | No failover | Kill local after bytes sent | App queries local only; never sends to cloud |
| TR-03 | Timeout reconcile | Local timeout | `unknown_after_timeout`; same-ID local query; no cloud lookup |
| TR-04 | Pre-send fallback | Local refused before bytes; cloud available | Cloud command allowed; distinct row |
| TR-05 | Retry identity | Retry after 503/202 | Byte-identical request; same ID/fingerprint |
| TR-06 | Cloud signature | Cloud command with tampered envelope | Device rejects; no execution |
| TR-07 | Device JWT | Cloud poll with anon key only | Rejected |
| TR-08 | Result PATCH | Device patches another device's row | Rejected by RLS/policy |

### 14.10 Partition and flash

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| P-01 | Flash identity | `esptool flash_id` on target | Manufacturer/device/size recorded; matches 4 MB assumption |
| P-02 | Table arithmetic | Parse built `partitions.bin` | Offsets contiguous; sum `0x400000`; app slots equal |
| P-03 | OTA | Update app0 -> app1 -> app0 | Both slots boot; `otadata` selects correctly |
| P-04 | Provisioning | First init of `journal` over old SPIFFS region | Explicit erase once; init succeeds; subsequent boots preserve data |
| P-05 | Default NVS | Check PHY/Wi-Fi keys after journal activity | Intact |
| P-06 | Rollback | Flash old table/app after v2 admission | Documented as lossy; recovery requires grant rotation |
| P-07 | Table size | Measure `partitions.bin` | ≤ 3,072 B (`0xC00`) |

### 14.11 Resource, safety, and HTTP isolation

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| S-01 | Watchdog | Stall `loopTask` deliberately in test build | Task watchdog resets; no silent hang |
| S-02 | Image size | Build after each WP | Fits slot with margin; record size |
| S-03 | Slow body | POST a slow/malformed body while auger is running | Auger-off timing unaffected (< 20 ms jitter target) |
| S-04 | GPIO audit | Static review + runtime trace | Only `loopTask` writes actuator gates, except audited `safetyStopActuators()` |

### 14.12 Cloud regression

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| G-01 | Cloud happy path | Insert pending command with signed envelope; device polls | Executes; patches result; journal cloud-ack after verified PATCH |
| G-02 | PATCH failure | Force PATCH failure repeatedly | Record stays pending; re-emitted; never evicted |
| G-03 | Grants | Apply required table `GRANT`s + RLS | App can insert own commands; cannot touch others |
| G-04 | Realtime | App observes result | Displays terminal result; no local ack path for cloud origin |

### 14.13 Test harness requirements

- Host tests must run the codec, CRC, fingerprint, and state machine without hardware, with a simulated NVS that can inject `REMOVE_FAILED`, `NOT_ENOUGH_SPACE`, commit failure, and readback corruption.
- Device tests must control power, not just reset, for N-01 and R-01..R-12.
- Every test must record the exact firmware commit, partition table, and build size.
- Tests must assert the **absence** of actuation where expected (GPIO trace or current sensor), not only the API response.
- No test may rely on a TTL or a GET to clear an obligation.

---

## 15. Remaining Owner Decisions

The following decisions are not silently made by this review. Each has a recommendation, but the owner must record the choice. "Blocking" means the named stage should not be scheduled until the decision is written down.

| ID | Decision | Options | Recommendation | Blocking |
|---|---|---|---|---|
| **D-01** | Journal storage | (a) shared 20 KB `nvs`; (b) dedicated 128 KB NVS partition replacing SPIFFS; (c) larger external storage | **(b)** Dedicated 128 KB NVS. The 20 KB partition fits at rest but is too marginal for the only replay-prevention record. Requires flash-ID verification and USB reflash. | Stage 1 |
| **D-02** | Clock policy for ordinary actuating commands when time is untrusted | (a) fail closed (`403 clock_untrusted`); (b) advisory expiry; (c) bounded offline budget; (d) hardware RTC/secure time | **(a)** Fail closed. Without an RTC, advisory expiry is bypassed by a power cycle. (c)/(d) are future options. | Stage 1 (schema/flags), Stage 2 (enforcement) |
| **D-03** | Recovery authorization and replay reset | (a) serial/physical confirmation only; (b) cloud owner action only; (c) both | **(a)** Physical/serial confirmation, with mandatory grant rotation and a recovery counter. A cloud-only reset is unsafe when the account is compromised or the device is offline. | Stage 1 |
| **D-04** | Network e-stop when grant validity is uncertain (untrusted clock, expired, revoked) | (a) allow a correctly signed, known key to stop even when validity cannot be proven, flagged; (b) refuse and rely on serial/physical | **(a)** Allow, because stopping is the fail-safe direction. The response must carry `clock_trusted:false` and, when applicable, `grant_state:"expired_or_revoked"`. This is a safety-policy decision, not a cryptographic one. | Stage 1 (contract), Stage 2 (enforcement) |
| **D-05** | Device key and journal protection at rest | (a) plaintext NVS (current); (b) NVS encryption; (c) flash encryption + secure boot; (d) external secure element | **(c)** for production enrollment; (a) is acceptable only for a bench prototype with a written risk acceptance. Flash read currently exposes any stored private key. | Production enrollment |
| **D-06** | Slot quotas and record count | (a) 16 records, 10 ordinary / 2 cloud / 4 e-stop; (b) 24 records; (c) 32 records; (d) different split | **(a)** for v2. 32 records exceed one NVS chunk (4,000 B) and increase fragmentation. Revisit only after the dedicated partition is proven. | Stage 1 default; change needs v3 |
| **D-07** | Grant lifetime and rotation | 30 / 90 / 180 / 365 days; per-role; per-app | **30 days operator, 90 days owner**, max 365. Shorter bounds offline revocation exposure; longer reduces re-grant friction. | Stage 2 |
| **D-08** | NTP trust model | (a) accept unauthenticated NTP + short lifetimes + jump logging; (b) authenticated time from backend; (c) RTC/secure element | **(a)** now, with jump logging and a documented assumption; revisit (b)/(c) if the threat model includes a LAN attacker. | Stage 2 |
| **D-09** | Retention of acknowledged records | (a) keep newest 8 acked; (b) evict on demand; (c) never evict acked | **(a)** Keep newest 8 for diagnostics and late status reads; evict oldest acked only under slot pressure. | Stage 1 |
| **D-10** | E-stop transport UX | (a) local-first, explicit cloud fallback; (b) cloud-only; (c) local-only | **(a)** Local-first with an explicit cloud action, never automatic failover after a local attempt. | Stage 2 |
| **D-11** | Ownership transfer | (a) physical-only; (b) cloud request + physical confirmation | **(b)** Cloud request, physical confirmation on the device, grant rotation. A database-only transfer is not acceptable. | Stage 2 |
| **D-12** | Cloud command signing | (a) app signs end-to-end, backend stores the envelope; (b) backend signs the command; (c) both | **(a)** App signs; the device verifies the app grant even for cloud-origin commands. This keeps one authorization model across transports. | Stage 2 |

**Minimum decision set before Stage 1 is scheduled:** D-01, D-02, D-03, D-04. D-05 must be recorded before any device key is provisioned, which is Stage 2 or production enrollment. D-06 and D-09 can use the recommended defaults but should be recorded. D-07, D-08, D-10, D-11, and D-12 block Stage 2.

### 15.1 If the owner rejects the recommended defaults

- If **D-01** rejects the dedicated partition, Stage 1 must either (i) reduce the journal to a size that comfortably fits 20 KB with PHY/Wi-Fi, or (ii) keep the current partition and accept a documented risk that a full NVS can block safety-critical admission. The corrected boot/lockout rules still apply.
- If **D-02** chooses advisory expiry, the report must document that removing power revives expired grants, and the UI must not claim expiry enforcement while offline.
- If **D-03** allows cloud-only recovery, a compromised account can reset replay history; grants must still rotate, and the device must require an additional physical factor if possible.
- If **D-04** refuses unsynced e-stop, the only guaranteed stop is serial/physical; the app must say so prominently.
- If **D-05** defers encryption, the device private key is extractable from flash; local command grants may still be safe if the app keys are separate, but cloud device identity is not.

---

## Evidence Appendix

### A. Repository files inspected

| Path | What was checked |
|---|---|
| `docs/investigation/local-first-command-architecture.md` | Original report: CRC/record layout, A/B, ack, reboot matrix, e-stop, transport, partition, Stage 1, tests, decisions |
| `firmware/esp32/src/main.cpp` | Journal v1 (`JournalEntry`, `storeCommandJournal`, `loadCommandJournal`, `journalAlloc`, `journalMarkAcked`), queue handling, e-stop path, HTTP handlers, NTP, cloud PATCH, `setInsecure()`, `WiFi.persistent(false)` |
| `firmware/esp32/include/config/system_config.h` | 16 journal entries, 4 e-stop reserved, 8/2 queue lengths, 3 s result timeout, firmware version |
| `firmware/esp32/platformio.ini` | Platform, board, framework, dependencies |
| `firmware/esp32/.pio/build/esp32dev/partitions.bin` | Current partition table decoded (Section 12.2) |
| `firmware/esp32/.pio/build/esp32dev/firmware.bin` | Image size 1,305,520 B |
| `firmware/esp32/.pio/build/esp32dev/firmware.map` | mbedTLS ECDSA/SHA-256 symbols present |
| `coopcontrol/lib/data/repositories/supabase/supabase_command_repository.dart` | Server-generated command ID; no local path |
| `coopcontrol/lib/features/home/home_screen.dart` | `_sendCommand` waits on stream status |
| `coopcontrol/lib/core/networking/esp32_client.dart` | Only `GET /health` and `GET /telemetry` |
| `coopcontrol/pubspec.yaml` | No secure-storage or crypto package |
| `supabase/migrations/001_init.sql` | `devices`/`commands`/`device_state` schema, RLS, no table grants |
| `supabase/migrations/002_users.sql` | Table grants pattern; profile policies |

### B. Installed SDK sources inspected

| Path (under `%USERPROFILE%\.platformio\packages`) | What was checked |
|---|---|
| `framework-arduinoespressif32\libraries\Preferences\src\Preferences.cpp` | `begin(name, readOnly, partition_label)`, `putBytes` returns 0/len, `getBytes` returns 0 on error, `freeEntries` uses `nvs_get_stats(NULL, ...)` |
| `framework-arduinoespressif32\libraries\Preferences\src\Preferences.h` | Public API signatures |
| `framework-arduinoespressif32-esp32-libs\include\nvs_flash\include\nvs.h` | Blob overhead, max blob, `REMOVE_FAILED`, stats, commit semantics |
| `framework-arduinoespressif32-esp32-libs\include\esp_rom\include\esp_rom_crc.h` | ROM CRC `~` handling and polynomial notes |
| `framework-arduinoespressif32-esp32-libs\include\esp_common\include\esp_idf_version.h` | IDF 5.5.5 |
| `framework-arduinoespressif32-esp32-libs\sdkconfig` | 4 MB flash, watchdog, mbedTLS, flash/NVS encryption state, PHY/Wi-Fi NVS |

### C. Upstream ESP-IDF 5.5.x NVS sources

- `components/nvs_flash/private_include/nvs_constants.h` (v5.5.5) — page size, entry size 32, 126 entries, chunk max 4,000.
- `components/nvs_flash/src/nvs_pagemanager.cpp` (v5.5.1) — free-page requirement, GC copy, `available_entries` reserving a page.
- `components/nvs_flash/src/nvs_storage.cpp` (v5.5.1) — multi-page blob write, old index retention, duplicate index cleanup.
- `components/nvs_flash/include/nvs_flash.h` (v5.5.1) — partition init/erase APIs.

The page-manager and storage files were checked at v5.5.1; the installed headers are v5.5.5. The relevant behaviour (page geometry, GC, multi-page blobs) is unchanged across the 5.5 line. If a future IDF upgrade changes it, re-run the storage tests before trusting the capacity analysis.

### D. Commands run and observations

| Command | Observation |
|---|---|
| `platformio run` (in `firmware/esp32`) | SUCCESS; RAM 51,816 / 327,680 B (15.8%); Flash 1,272,700 / 1,310,720 B (97.1%); `firmware.bin` 1,305,520 B |
| `platformio device list` | No serial ports / no board detected |
| `python -c "import esptool"` (PlatformIO penv) | `ModuleNotFoundError: No module named 'esptool'` |
| `partitions.bin` decode (PowerShell, 32-byte entries) | `nvs 0x9000/0x5000`, `otadata 0xE000/0x2000`, `app0 0x10000/0x140000`, `app1 0x150000/0x140000`, `spiffs 0x290000/0x160000`, `coredump 0x3F0000/0x10000` |
| `git status --short -- docs/investigation` | `?? docs/investigation/` (the investigation directory is untracked) |

### E. What was not verified

- The physical flash chip and its true capacity. The board manifest and `sdkconfig` say 4 MB; the hardware was not present.
- Runtime NVS usage (`nvs_get_stats`) for the default partition and the proposed journal partition.
- Actual e-stop latency on hardware; the < 1 s target is a budget, not a measurement.
- Power-cut behaviour on hardware; the matrix is a test plan, not a result.
- Whether the target board's bootloader accepts the proposed table without a bootloader update.
- Real Supabase RLS/GRANT behaviour after the recommended policy changes; no migration was applied or executed.

These gaps are why Section 12.7 and the Stage 1 gates exist. None of them changes the corrected design; they change what must be proven before it is trusted.

---

## What Changed From the Original Investigation, and Why

This is the concise correction list. Each item states the change and the reason.

1. **CRC coverage and algorithm.** The original CRC skipped header bytes 16-31. The correction covers the entire 2,272 B snapshot with CRC-32/ISO-HDLC, zeroes only the CRC field during computation, and requires the `123456789 -> 0xCBF43926` known-answer test. Reason: metadata that controls slot counts and high-water must be integrity-protected.
2. **Request fingerprint.** Replaced CRC32-of-body with a full SHA-256 over the canonical signed request (device, key, sequence, timestamp, method, path, body hash). Reason: duplicate detection must bind the exact request, not just the payload.
3. **Record layout.** Replaced the loosely specified 128 B record with explicit little-endian fields: binary UUID, 16-byte key ID, 32-byte fingerprint, type, origin, state, result, flags, reason code/text, sequence, grant serial, and timestamps. Reason: the record must be diagnosable and ackable after reboot.
4. **High-water table.** Changed from 8 x 12 B to 8 x 24 B with key ID, high-water, and grant serial; added tombstones, rotation, and exhaustion rules. Reason: replay protection must survive eviction and key rotation.
5. **A/B recovery.** Added a separate 24 B commit head and a trust state. The device now adopts a valid snapshot at or above the head, and **locks out** when the newest committed generation cannot be proven. Removed "use the older valid snapshot" and "start empty". Reason: silent fallback can replay an already-admitted command.
6. **NVS access.** Replaced `Preferences.putBytes()` with direct `nvs_*` calls and readback. Reason: `Preferences` returns only 0/len, hides `esp_err_t`, and cannot distinguish `REMOVE_FAILED`, `NOT_ENOUGH_SPACE`, or commit failure.
7. **Acknowledgement.** Replaced "GET or TTL clears the obligation" with an explicit signed `POST /v1/commands/{id}/ack`. GET is read-only; there is no TTL auto-ack; unacked terminal records are never evicted. Reason: a status read is not proof that the app received and recorded the result.
8. **Reboot policy.** Made the matrix normative and removed the contradictory "fresh 202" retry. A retry that may have persisted resolves as a duplicate or as provably absent; it is never blindly executed. Reason: an ambiguous write must not cause a second actuation.
9. **E-stop.** Separated authorisation from persistence: authenticate first, stop before journaling, use a dedicated priority path, report `durable:false` when unrecorded, and keep serial `s` independent. Reason: NVS latency must not delay a stop, and an unjournaled stop must not look durable.
10. **Clock/expiry.** Replaced advisory offline expiry with a fail-closed default for ordinary actuating commands, plus an explicit e-stop exception decision. Reason: without an RTC, a power cycle resets `time()` and revives expired grants.
11. **Enrollment.** Unified the two authorization systems into one physical ceremony: device P-256 identity, backend-issued device JWT, app P-256 key in secure storage, backend-signed grant with a separate grant root, pairing window, one-time code, and fingerprint match. Reason: a public device ID or anon key is not authentication.
12. **Transport.** Enforced one command, one transport; local commands never create or consult a cloud row; added `confirmed_not_delivered`, `durably_admitted`, `unknown_after_timeout`, and `unknown_after_eviction`. Reason: the original "reconcile via cloud" path was undefined for local commands.
13. **Partition/flash.** Verified the current table and sizes, corrected the 2,176 B/one-page assumption to 2,272 B plus overhead, and recommended a dedicated 128 KB NVS journal partition. Added the unverified-flash caveat. Reason: the 20 KB shared NVS is marginal, and the image has only 5,200 B of headroom.
14. **Stage 1.** Expanded from "no behaviour change" to a journal-trust foundation: partition prerequisite, direct NVS, commit head, lockout/recovery, lifecycle ordering, and the ack contract. Reason: the original scope could not deliver a replay-safe journal.
15. **Tests.** Withdrew T-03 (empty start) and T-06 (GET acks) and replaced them with lockout and explicit-ack tests; added CRC bit-flip, power-cut, NVS fault, reboot-matrix, e-stop, clock, enrollment, transport, partition, and cloud-regression coverage. Reason: the original tests asserted the unsafe behaviour.
16. **Rollback.** Corrected "reversible by firmware rollback" to "safe only before the first v2 admission". Reason: the retained v1 blob is stale once v2 admits commands.

---

*End of review.*
