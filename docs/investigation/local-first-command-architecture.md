# CoopControl — Local-First Command Architecture Investigation

**Status:** Investigation complete; no source, schema, or configuration was modified.
**Date:** 2026-12-08
**Repository:** `C:\Users\Bren\Documents\automated-poultry-feed-water-system`
**Scope of evidence:** current working tree (includes uncommitted local-monitoring work), live Supabase project read-only probes, and a fresh PlatformIO build.

Labels used throughout:

| Label | Meaning |
|---|---|
| **VERIFIED** | Directly observed in source, build output, or a live probe performed for this investigation. |
| **INFERRED** | Follows necessarily from verified code/schema, but the exact production state could not be read (e.g. table rows are blocked by 401). |
| **PROPOSAL** | A design recommendation, not present in the repository. |
| **OPEN** | A decision that cannot be settled from the repository alone. |

---

## 1. Executive Summary

The system is **not** currently capable of executing an app command reliably by any path.

1. **The cloud command path is non-functional end-to-end (VERIFIED by live probe).** Every REST call from the firmware shape — `apikey` header only, no `Authorization` — returns HTTP 401 with Postgres `42501 permission denied for table ...` against `devices`, `device_state`, and `commands`. The migrations contain no table `GRANT`s for `anon`; RLS policies alone do not grant privileges. Independently, the firmware never authenticates as a Supabase user, so the "device user" policies keyed on `auth.jwt()->>'device_id'` can never match.
2. **There is no local command path at all.** The ESP32 registers only `GET /health` and `GET /telemetry` (`firmware/esp32/src/main.cpp:1933-1935`). The Flutter client only calls those two GETs (`coopcontrol/lib/core/networking/esp32_client.dart`). Local Wi-Fi is used for telemetry only.
3. **Using the existing journal for local commands would brick command storage.** The journal only becomes evictable after a Supabase PATCH is acknowledged (`journalMarkAcked`, `main.cpp:851-866`). A local-origin command would stay `RESULT_PENDING_ACK` forever, and after 12 such commands ordinary admission fails. The journal must become origin-aware before any local command endpoint exists.
4. **The current HTTP server runs inside `loopTask`.** `httpServer.handleClient()` is called from `loop()` (`main.cpp:2041`). The bundled WebServer can block that call for up to 5 s waiting for a POST body and 10 s waiting for headers (`HTTP_MAX_POST_WAIT`, `WEBSERVER_MAX_HEADER_WAIT`). That is a safety-relevant delay in the same task that turns the auger off.
5. **There is no durable client-side command identity.** The Flutter app inserts a Supabase row and adopts the server-generated `id` (`supabase_command_repository.dart:17-29`); on timeout it shows "submitted — waiting for device response" and never retries or reconciles (`home_screen.dart:916-925`). It cannot survive an app restart mid-command.
6. **Flash is effectively full for new features.** Program size is 1,272,700 B of 1,310,720 B (97.1%), and the generated `firmware.bin` is 1,305,520 B — only **5,200 B** of partition slack. Every proposed firmware stage needs a partition-table change or a size reduction first (`platformio.ini` sets no `board_build.partitions`).

The recommended architecture is: **the phone signs each command with a per-app P-256 key; the ESP32 verifies a device-scoped, backend-signed grant offline and durably admits the command into an origin-aware journal; the local transport is used first; the cloud is used only for identity/grant issuance, history, and fallback polling.** No command is ever sent over both transports. The device never performs a Supabase call per command.

**Recommended first implementation stage:** a firmware-only **journal v2** foundation (Stage 1), with the Supabase grant/ownership repair (Stage 0) run by ops in parallel as a prerequisite for any cloud fallback. Stage 1 adds no endpoints, no crypto, and no Flutter changes, but it removes the storage bug that makes every later stage unsafe.

### Defect register (referenced by later stages and tests)

| ID | Defect | Evidence | Confidence |
|---|---|---|---|
| F-01 | `anon` has no table privileges; `authenticated` privileges are undefined in-repo and unverified | live probe returns 401/42501 for `devices`/`device_state`/`commands`; `001_init.sql` has no `GRANT`s, `002_users.sql:19` grants only `users` | VERIFIED (anon); OPEN (authenticated) |
| F-02 | Firmware never sends a JWT / never signs in | `main.cpp:697-698, 1126-1127, 1242-1243, 1966-1967` add only `apikey` | VERIFIED |
| F-03 | Firmware `DEVICE_ID` does not match the seeded device | seed `device_key` is all-zero (`001_init.sql:297-302`); `devices.id` is `uuid_generate_v4()` (`:10`); `DEVICE_ID` is `1a52b674-…` | VERIFIED (source); row state INFERRED |
| F-04 | No path creates a `device_state` row | firmware only PATCHes (`main.cpp:1963-1968`, `supabasePushTelemetry`); migrations insert no state row | VERIFIED |
| F-05 | No enrollment/ownership code | `devices.user_id` seeded NULL (`001_init.sql:295-302`); no app code writes it | VERIFIED (source) |
| F-06 | No Edge Function / no device-token issuer | only two files under `supabase/` | VERIFIED |
| F-07 | No local command API | `main.cpp:1933-1935`; `esp32_client.dart:33` | VERIFIED |
| F-08 | Journal acknowledgement is cloud-only | `journalMarkAcked` requires `patchOk`; `emitJournalSyncBatch` re-emits every unacked entry forever (`main.cpp:851-908`) | VERIFIED |
| F-09 | Journal has no magic/version/CRC/A-B; length mismatch silently empties it | `storeCommandJournal`/`loadCommandJournal` (`main.cpp:765-809`) | VERIFIED |
| F-10 | HTTP server can block the actuator loop 5–10 s | `main.cpp:2041`; WebServer timeout constants | VERIFIED |
| F-11 | App has no durable command ID, outbox, retry, or transport choice | `supabase_command_repository.dart`, `home_screen.dart:875-933` | VERIFIED |
| F-12 | Cloud telemetry depends on a pre-existing state row and omits NOT NULL columns | `main.cpp:664-676`; schema `001_init.sql:26-37` | VERIFIED |
| F-13 | Stale command results are dropped, not stored | `awaitCommandResult` (`main.cpp:1096-1111`) | VERIFIED |
| F-14 | Trustworthy wall-clock time comes only from NTP | `configTime` (`main.cpp:1906, 2010`); no RTC | VERIFIED |
| F-15 | No OTA; OTA partitions consume half the flash | `otadata`/`app1` in default table; no `Update.h`/`ArduinoOTA` usage | VERIFIED |

---

## 2. Scope, Method, and Evidence Standard

**In scope:** command transport, authorization, duplicate prevention, durable command tracking, reboot/crash recovery, hardware-safety interaction, cloud fallback, and the resource envelope needed to implement them.

**Out of scope:** changing source, writing migrations, creating endpoints, deploying Edge Functions, or implementing any UI.

**Method**

1. Full read of `firmware/esp32/src/main.cpp` (~2,046 lines), `firmware/esp32/include/config/board_pins.h`, `config/system_config.h`, `secrets.example.h`, and `platformio.ini`.
2. Full read of the Flutter command/telemetry path: `home_screen.dart`, `dashboard_controller.dart`, `esp32_client.dart`, `esp32_telemetry_repository.dart`, `supabase_command_repository.dart`, `command_repository.dart`, `device_command.dart`, `device_state.dart`, `supabase_client.dart`, platform manifests.
3. Read of both SQL migrations and enumeration of `supabase/` (no Edge Functions).
4. Read-only HTTP probes against the configured Supabase project to establish the 401/42501 root cause. No writes were performed.
5. Fresh `platformio run` to measure flash/RAM and inspect `firmware.map` for linked mbedTLS symbols; toolchain identified from `idedata.json` (ESP32 Arduino core 3.3.12, IDF 5.5.5).
6. Inspection of the bundled WebServer headers for blocking limits and body handling.
7. NVS/Preferences semantics checked against the ESP-IDF/Arduino sources shipped with the toolchain.

**Evidence standard:** code in the working tree is the source of truth. Historical reports were not trusted. Where the live database could not be read (401 blocks everything), the report says so and labels the conclusion INFERRED.

**Repository state caveat:** the tree contains uncommitted changes and untracked files (`git status` shows modified firmware, app theme/auth/home, repositories, manifests; untracked `coopcontrol/lib/core/networking/`, `esp32_telemetry.dart`, `esp32_telemetry_repository.dart`, `dashboard_controller.dart`, `test/`). This report describes the working tree, not `HEAD`. Nothing was reverted.

---

## 3. Verified Current Architecture

### 3.1 Firmware task and data-flow map

| Element | Location | Behavior |
|---|---|---|
| `loopTask` | `loop()` `main.cpp:2002-2046` | Owns all GPIO writes, sensor reads, state machines, journal, serial console, and — currently — the HTTP server. |
| `supabaseTask` | `main.cpp:1430-1438`, created at `1924-1926` | Core 0, priority 1, 12,288 B stack. All TLS/HTTP. Never touches GPIO. |
| `commandQueue` (8) | `system_config.h:59`, created `main.cpp:1911` | Ordinary commands, produced by cloud poll (and, later, HTTP admission). |
| `estopQueue` (2) | `system_config.h:60` | E-stop priority ingress; drained before ordinary commands. |
| `resultQueue` (20) | `RESULT_QUEUE_LENGTH = JOURNAL_MAX_ENTRIES + 4` | loopTask → cloudTask command results. |
| `ackQueue` (20) | `main.cpp:1914` | cloudTask → loopTask `AckMsg` (PATCH outcome). Journal is mutated only by loopTask. |
| `telemetryQueue` (1, overwrite) | `main.cpp:1915` | Replaceable 100 ms snapshot. |
| `httpServer` | `main.cpp:219`, begin `1936`, service `2041` | `WebServer` on port 80; only `/health`, `/telemetry`. |

`loop()` order (`main.cpp:2024-2041`): serial commands → `processCommandQueue()` → water state machine → feed state machine → hopper monitor → LED → status/diagnostics → telemetry snapshot → `httpServer.handleClient()`.

Consequence: every HTTP handler runs on the actuator-owning task, and every queued command (cloud or future local) is executed by `processCommandQueue()` before the state machines run in the same pass.

### 3.2 Existing journal (v1)

`JournalEntry` (`main.cpp:279-285`):

```c
char    id[40];        // command UUID as text
uint8_t state;         // EXECUTING / RESULT_PENDING_ACK / ACKNOWLEDGED / OUTCOME_UNCERTAIN
uint8_t executed;      // 1 => Supabase "done"
uint8_t inFlight;      // RAM only; cleared on boot
char    reason[64];
```

- 16 entries × 107 B = 1,712 B, one NVS blob key `journal` in namespace `coopcmd` (`main.cpp:767`).
- `JOURNAL_ORDINARY_SLOTS = 12`, last 4 reserved for e-stop (`system_config.h:65-67`).
- `journalAlloc` reuses only `ACKNOWLEDGED` entries (`main.cpp:833-845`).
- `loadCommandJournal` trusts the blob if its byte length matches; otherwise logs and starts empty (`main.cpp:776-809`). There is no magic, version, CRC, or A/B copy.
- Crash recovery converts `EXECUTING` → `OUTCOME_UNCERTAIN` and replays it as a failure (`main.cpp:791-805`). The physical operation is never blindly repeated.
- E-stop has a safety exception: if journal storage or NVS fails, the stop still executes and is reported as unjournaled (`main.cpp:954-995`). This behavior must be preserved.

### 3.3 Verified authorization and database state

`001_init.sql` creates `devices`, `device_state`, `schedules`, `commands`, `alerts`, enables RLS on all five, and defines:

- Owner policies for `authenticated` users keyed on `auth.uid() = user_id` or `device_id IN (SELECT id FROM devices WHERE user_id = auth.uid())`.
- Device policies keyed on `auth.jwt()->>'device_id'` for `device_state` SELECT/INSERT/UPDATE, `schedules` SELECT, `commands` SELECT/UPDATE, `alerts` INSERT.
- No policy grants command INSERT to a device, and no policy permits devices to read `devices`.
- No `GRANT` statements at all in `001_init.sql`; `002_users.sql:19` grants only `users`.

Live probe result (read-only): `curl -H "apikey: <publishable>" https://<project>.supabase.co/rest/v1/devices?select=id&limit=1` → `HTTP/1.1 401`, body `{"code":"42501","message":"permission denied for table devices"}`. The same holds for `device_state` and `commands`. This proves the failure is privilege/identity, not RLS row filtering: Postgres rejects the statement before RLS is evaluated.

Additional structural findings:

- `device_state` has NOT NULL columns (`hopper_status`, `reservoir_status`, `trough_status`, `system_state`) with CHECK constraints (`001_init.sql:26-37`). The firmware telemetry PATCH sends most of them but deliberately omits `trough_low`/`trough_status` because the P19 trough float was removed (`main.cpp:672-676`). Any INSERT path must supply values satisfying every NOT NULL/CHECK.
- The seeded device has `device_key = '00000000-…'` and `user_id = NULL`. The firmware identity is a different UUID. `devices.id` is database-generated, so the firmware's `device_id=eq.<DEVICE_ID>` filters cannot match the seeded row unless a row was created manually with that `id` (unverifiable through the 401).
- There is no enrollment screen or backend call that assigns `devices.user_id`; `auth_screen.dart`/`register_screen.dart` only touch `users`.
- There are no Edge Functions, so nothing currently mints a device-scoped JWT.

### 3.4 Flutter command and telemetry paths

- **Telemetry (local-first, working):** `dashboardStateProvider` (`dashboard_controller.dart:145-163`) prefers a local snapshot younger than 5 s (`kLocalLiveWindow`), then cloud, then stale local, then offline. `LocalTelemetryController` polls `/telemetry` roughly once per second and adopts the device ID from the first response (`:108-123`). `Esp32Client` rejects mismatched `device_id` (`esp32_client.dart:104-115`).
- **Commands (cloud-only):** `commandRepositoryProvider` returns `SupabaseCommandRepository` when Supabase is configured, else a mock (`home_screen.dart:19-33`). Sending inserts `{device_id, type, status:'pending'}` and returns the DB row; the UI then waits up to 15 s for a Realtime row with a non-pending status. There is no client-generated ID, no outbox, no retry, and no transport selection.
- **Local HTTP:** only `GET /health` and `GET /telemetry` exist client-side. Cleartext HTTP is allowed on Android (`android:usesCleartextTraffic="true"`, `AndroidManifest.xml:5`) and on iOS via `NSAllowsLocalNetworking` plus `NSLocalNetworkUsageDescription` (`ios/Runner/Info.plist:29-35`); no TLS is used on the LAN.

---

## 4. Cloud Command/Telemetry Path: Empirical Failure Analysis

### 4.1 Observed chain

1. Firmware builds `https://<project>/rest/v1/...` and calls `http.begin(client, url)` with `client.setInsecure()` (no certificate validation).
2. It adds `apikey: <publishable key>` and `Content-Type` only.
3. PostgREST resolves the request role to `anon` (no `Authorization: Bearer <jwt>`).
4. `anon` has no schema/table privileges; Postgres returns `42501`.
5. The firmware logs `[NET] ... -> HTTP 401 FAIL` and, for PATCH, treats anything except 200/204 as failure.
6. The command poll parses nothing, so no command executes. Journal reconciliation cannot acknowledge anything.

This is consistent across `device_state` PATCH, `commands` GET, `commands` PATCH, and the boot-time test transactions in `setup()` (`main.cpp:1956-1996`).

### 4.2 Why "just add GRANTs" is not sufficient or safe

- Granting `SELECT/INSERT/UPDATE` to `anon` on `devices`, `commands`, `device_state`, and `alerts` would make every device's data readable and every command row writable by anyone holding the publishable key. The publishable key ships in the app and in firmware `secrets.h`; it is not a secret.
- RLS still filters by `auth.uid()`/`auth.jwt()`; `anon` has neither, so owner policies return zero rows and device policies never match. The device would see an empty `commands` result and silently do nothing — a fail-open-looking no-op rather than an error.
- The `commands` table has no device INSERT/UPDATE policy combination that both authenticates the device and restricts it to its own rows. A device JWT with a `device_id` claim is the intended design (`001_init.sql:213-216`) but no issuer exists.

### 4.3 Cloud fallback requirement implied by the defects

A working cloud fallback needs, at minimum:

1. A device identity that PostgREST can authenticate (JWT with a `device_id` claim, or a per-device credential exchanged server-side). The publishable key alone cannot be the device identity.
2. Table privileges for the authenticated role plus RLS policies scoped to that identity.
3. A `device_state` INSERT-or-UPDATE path (upsert) that supplies all NOT NULL/CHECK fields.
4. A binding between the device row and the farmer account (`devices.user_id`), plus an enrollment flow.
5. A command row whose `id` can be chosen by the client so the same logical command keeps one identity across local/cloud and retries.

None of these exist today. Cloud fallback is therefore **not** a small fix; it is a prerequisite stage (Stage 0) that should be treated as an ops/backend deliverable, not firmware work.

---

## 5. Local Command Path Gap Analysis

| Capability | Current state | Gap |
|---|---|---|
| Local command endpoint | none (`main.cpp:1933-1935`) | Need `POST /v1/commands` and `GET /v1/commands/{id}`. |
| Device-side authentication | `/health` and `/telemetry` are unauthenticated on the LAN | Need signature verification + grant, at least for commands. |
| Command identity | server-generated UUID, adopted by app after insert | Need app-generated UUIDv4 created before any network I/O and persisted. |
| Durable client intent | none | Need an on-device outbox with one in-flight command per key. |
| Transport selection | none; always Supabase | Need local-first with explicit, one-way fallback rules. |
| Status reconciliation | Realtime stream only; 15 s timeout then abandon | Need polling of local journal, then cloud, with "unknown" preserved. |
| Duplicate prevention | journal dedup by ID on the device (works) | Must also persist per-key sequence high-water so an evicted ID cannot be replayed. |
| Result retention | until Supabase acks (cloud paths) | Need local-delivery retention independent of cloud. |
| Error semantics | 401 indistinguishable from transport failure in app | Need typed HTTP codes and UI states. |

Two details make the naive implementation actively harmful:

1. `emitJournalSyncBatch()` emits **all** unacknowledged entries every cycle (`main.cpp:878-908`). A local-origin entry has no cloud row; `reportStoredResult` would GET a missing row and PATCH nothing, leaving it unacked. Twelve local commands fill the ordinary region permanently; the 13th is rejected "journal full of unacknowledged entries" (`main.cpp:966`).
2. `awaitCommandResult()` discards results whose ID does not match the command currently being awaited (`main.cpp:1096-1111`). If local command results were routed through `resultQueue` while the cloud task is awaiting a different command, they would be dropped. Local status must be served from the journal, not from the cloud result queue.

---

## 6. Target Architecture: Local-First with Cloud Fallback

### 6.1 Role split

```
┌──────────────┐   1. sign-in / grant    ┌────────────────────┐
│ Flutter app  │ ──────────────────────► │ Supabase (auth,    │
│ (P-256 key)  │ ◄──── signed grant ──── │ ownership, history)│
└──────┬───────┘                         └─────────┬──────────┘
       │ 2. signed command over Wi-Fi             │ 5. fallback poll
       ▼                                          ▼
┌──────────────────────────────────────────────────────────────┐
│ ESP32                                                        │
│  httpTask: verify grant+sig, admission handshake, snapshots  │
│  loopTask: journal v2 owner, queues, state machines, GPIO    │
│  cloudTask: telemetry push, fallback poll, result PATCH      │
└──────────────────────────────────────────────────────────────┘
```

- **Phone:** command origin and signer. Owns the durable outbox and the authoritative client-side command ID.
- **ESP32:** authority for admission, duplicate rejection, execution, and safety. Verifies the app's signature locally using a stored grant; performs **no** Supabase call per command.
- **Supabase:** account identity, device ownership/enrollment, signed grant issuance, cloud telemetry/history, and the fallback command queue. Never the primary path when the LAN is reachable.

### 6.2 Transport selection rules (normative)

These rules exist to satisfy "one transport per command; never both; never a second command because a response was lost."

1. The app creates a command record **before** any network I/O: `id = UUIDv4`, `transport = local|cloud` (chosen once), `seq`, `created_at`, `state = queued`. It is persisted (outbox).
2. Local is chosen when a `/health` probe within the freshness window (5 s) succeeds **and** the device reports `auth_ready = true`. Otherwise cloud is chosen if the account is signed in and the device is owned.
3. `transport` is immutable for that command ID. A retry re-sends byte-identical signed content with the same ID, sequence, and transport.
4. **Failover is never automatic after bytes were sent.** If connect fails before sending, the app may mark the command `not_delivered` and require an explicit user action to create a *new* command (new ID). If a 202 was never received but the request may have arrived, the app must reconcile (`GET /v1/commands/{id}` then cloud) and must not resend via the other transport.
5. The device treats `id` as the deduplication key regardless of transport. A duplicate delivery returns the stored record with `duplicate: true`; it never re-executes.
6. At most one in-flight command per app key on the client. The device additionally enforces monotonic `seq > high_water` per key, so a replayed request is rejected even if its journal record was evicted.

### 6.3 Command semantics

`done` means "accepted into the firmware state machine", not "the auger physically completed its run" (`main.cpp:735-737`). The UI must keep this distinction. Final physical outcome is observable only through telemetry (`feedState`, `bowlGrams`) and is outside the command status contract.

---

## 7. Authorization: App Key Pairs, Device Grants, Canonical Signing

### 7.1 Trust model

- **Root of trust:** a backend signing key pair. Its public key is compiled into firmware (e.g. `firmware/esp32/include/config/trust_root.h`). This is the only long-lived secret the device trusts; it is not a bearer token and cannot be used to command the device.
- **App identity:** a P-256 key pair generated on the phone at first use and stored in platform secure storage (Android Keystore-backed; iOS Keychain/Secure Enclave-backed). The private key never leaves the device and is never sent to Supabase.
- **Device-scoped grant:** a backend-signed statement binding one app public key to one `device_id`, a role, an allowed-command list, an issue/expiry time, and a serial. Grant issuance requires an authenticated Supabase session **and** an ownership check (`devices.user_id = auth.uid()`); the signed grant is the only authorization artifact that reaches the device, and it is not a bearer token for other devices. The device stores up to 4 grants in NVS. Verification of a command requires only: stored grant + embedded root key + command signature.
- **Provisioning (PROPOSAL):** the device exposes a short **physical-presence pairing window** opened by the serial console command `p` (5 minutes, no permanent secret printed), or later by a button if hardware is added. During that window only, `POST /v1/grants` accepts a root-signed grant. This is not a bearer token: the window is ephemeral, physically gated, and the grant is signed and device-bound. Serial `s` remains the emergency stop and is unaffected.
- **Revocation:** `DELETE /v1/grants/{key_id}` during an open window, plus a grant `serial`/`expires_at` check. Offline revocation propagation is an OPEN decision (see §15).

Why not a permanent serial-provisioned token: anyone with USB access could extract it and command the device forever, and it would bypass account ownership. A short pairing window plus a signed, expiring, device-bound grant preserves account authorization while keeping per-command verification local.

### 7.2 Canonical signing bytes (normative)

Both the app and the device construct exactly these bytes. There is **no JSON canonicalization**. The body hash is over the raw request body bytes.

```
COOPCMD/1\n
<METHOD>\n
<PATH>\n
<device_id>\n
<key_id>\n
<timestamp>\n
<nonce>\n
<sequence>\n
<body_sha256>
```

Definitions:

| Field | Encoding |
|---|---|
| `METHOD` | Uppercase ASCII, `POST` or `GET`. |
| `PATH` | Exact request path without query string, e.g. `/v1/commands`. |
| `device_id` | Lowercase canonical UUID string. |
| `key_id` | 16 lowercase hex chars = first 8 bytes of `SHA-256(app_public_key_uncompressed_65_bytes)`. |
| `timestamp` | Decimal Unix seconds, no leading zeros/plus sign. |
| `nonce` | 16 lowercase hex chars (8 random bytes), unique per request. |
| `sequence` | Decimal uint32, strictly increasing per key, no leading zeros. |
| `body_sha256` | 64 lowercase hex chars = SHA-256 over the exact raw body bytes; for `GET`, SHA-256 of the empty string (`e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`). |

No trailing newline after `body_sha256`. The separator is a single LF everywhere. The string is ASCII; `device_id`/`key_id` are lowercase.

**Signature:** ECDSA P-256 (secp256r1), SHA-256 digest of the canonical bytes, signature encoded as **raw `r || s`, 64 bytes, base64 (standard alphabet, padded)**. DER is explicitly not used. Firmware verifies with mbedTLS primitives already linked in the current image (`mbedtls_ecdsa_verify`, `mbedtls_ecp_point_read_binary`, `mbedtls_sha256_*`, `mbedtls_base64_decode`).

Headers:

```
X-Device-Id: <uuid>
X-App-Key-Id: <16 hex>
X-Timestamp: <unix seconds>
X-Nonce: <16 hex>
X-Sequence: <uint32>
X-Signature: <base64(r||s)>
Content-Type: application/json
```

### 7.3 Grant format (normative)

A grant is a fixed text block plus a signature, both base64url-encoded into JSON for transport. The signed bytes are exactly the grant text:

```
COOPGRANT/1\n
<device_id>\n
<key_id>\n
<role>\n
<allowed_csv>\n
<issued_at>\n
<expires_at>\n
<grant_serial>\n
<app_public_key_b64>
```

- `role`: `owner` or `operator`.
- `allowed_csv`: comma-separated command types, e.g. `feed_now,emergency_stop,reset_faults,tare_scale`; empty means all supported.
- `app_public_key_b64`: base64 of the 65-byte uncompressed point (`0x04 || X || Y`).
- `expires_at = 0` means no expiry (discouraged; only for initial bring-up).
- Signature = backend root key, same raw `r||s` base64 rules over the grant text.

Device grant slots store: `device_id`, `key_id`, `role`, `allowed_mask`, `issued_at`, `expires_at`, `grant_serial`, `pubkey[65]`, `grant_sig_verified = true`, `label[24]`. Reject a grant whose `device_id` differs from `DEVICE_ID`, whose `key_id` does not match the hash of the embedded public key, or whose grant serial is not newer than the stored one for that key.

### 7.4 Verification order on the device

The HTTP handler performs only the checks that do not require the command journal. Journal-dependent checks (dedup, sequence, admission) are performed by `loopTask` through the admission handshake, because the handler must not touch the journal. No state changes until all checks pass.

**In `httpTask` (stateless checks):**

1. Body length ≤ 512 B; content type JSON; parse succeeded.
2. Required headers present and well-formed; `X-Device-Id == DEVICE_ID`.
3. Grant lookup by `key_id` (grant store is mutex-protected); must exist and be enabled.
4. Role/allowed-command check for the requested `type`.
5. Signature over canonical bytes with the grant public key, and `body_sha256` equals the hash of the received body bytes.
6. Clock policy: if `time_synced`, require `|now - timestamp| ≤ 300 s` and `expires_at == 0 || now < expires_at`; if not synced, apply the documented policy (see §15) and set a response flag `clock_unsynced`.

**In `loopTask` (journal-dependent checks, via `AdmissionMsg`):**

7. Journal lookup by `id` — **dedup before sequence enforcement**:
   - record exists with the same body fingerprint → reply `duplicate` with the stored state (this is what makes a retry after a lost 202 safe);
   - record exists with a different body fingerprint → reply `id_body_mismatch`;
   - no record → continue.
8. `sequence` strictly greater than the persisted per-key high-water (new IDs only; a duplicate ID never reaches this step).
9. Allocate a slot, persist the record + sequence high-water (one snapshot write), reply `accepted` only if the write verified.

The handler then maps the loop's reply to 202/200/409/429/503. The ordering matters: enforcing sequence before dedup would turn a legitimate retry of an already-admitted command into a false `409`, and the client would not learn the stored outcome.

`GET /v1/commands/{id}` is served the same way: the handler sends a `StatusQueryMsg` to `loopTask` and maps the reply, so the handler never reads the journal directly. `GET` requests are signed the same way as POSTs; this prevents unauthenticated command enumeration. `/health` and `/telemetry` remain unauthenticated for now (OPEN: whether to require signed GETs for telemetry).

### 7.5 Replay and duplicate controls

- **Per-key sequence high-water** persisted in the journal v2 header and updated atomically with admission. This is the primary anti-replay control and survives record eviction.
- **Command ID dedup** within the journal window returns the stored status.
- **Nonce** is logged/rate-limited but not the primary control (storage would grow without bound); sequence covers replay.
- Same `id` with a different body fingerprint → `409 id_body_mismatch`; never overwrite an existing record.

---

## 8. Journal v2: Durable Command Record

### 8.1 Goals

1. No local command can ever block on a cloud acknowledgement.
2. A torn write, power loss, or corrupt blob is detectable and recoverable without silently trusting garbage.
3. Origin (`local`/`cloud`), per-origin ack obligations, per-key sequence high-water, and e-stop reservations are explicit.
4. Existing cloud behavior continues to work unchanged when Supabase is repaired.
5. Migration from v1 is lossless and reversible by firmware rollback.

### 8.2 Blob layout

Header (32 B):

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | magic `CCJ2` |
| 4 | 2 | version = 2 |
| 6 | 2 | total length (bytes) |
| 8 | 4 | generation (monotonic, incremented per write) |
| 12 | 4 | CRC32 over bytes `[0..11]` and `[32..total)` with this field zeroed during computation |
| 16 | 1 | slot count = 16 |
| 17 | 1 | grant count (mirror; 0–4) |
| 18 | 2 | flags (bit0 = migrated-from-v1) |
| 20 | 4 | key high-water count (0–8) |
| 24 | 8 | reserved (zero) |

Records: 16 × 128 B = 2,048 B.

| Offset in record | Size | Field |
|---|---|---|
| 0 | 36 | command UUID text, zero-filled when empty (no NUL) |
| 36 | 1 | origin: 0 empty, 1 local, 2 cloud |
| 37 | 1 | state: 0 queued, 1 executing, 2 result_pending, 3 acked, 4 outcome_uncertain |
| 38 | 1 | result: 0 rejected/failed, 1 accepted/done, 2 unknown |
| 39 | 1 | flags: bit0 cloud_ack_pending, bit1 local_delivery_pending, bit2 estop |
| 40 | 4 | sequence |
| 44 | 8 | key_id (binary, first 8 bytes of key hash) |
| 52 | 4 | admitted epoch seconds (0 if clock unsynced) |
| 56 | 4 | result epoch seconds (0 if unknown) |
| 60 | 4 | body fingerprint (CRC32 of raw body; not a security boundary — the signature covers the body) |
| 64 | 64 | reason text, NUL-padded |

Key high-water table: up to 8 × 12 B (`key_id[8]` + `uint32 high_water`) = 96 B.

Total = 32 + 2,048 + 96 = **2,176 B** per snapshot. A/B = **4,352 B**.

### 8.3 Persistence algorithm

- Two NVS keys: `journal_a` and `journal_b` in namespace `coopcmd` (or a dedicated namespace `ccj2`).
- Boot: read both, validate magic/version/length/CRC; choose the valid snapshot with the higher `generation`. If neither is valid, start empty and log loudly. If only one is valid, use it and immediately write a fresh copy to the other key.
- Write: copy the active snapshot into a RAM buffer, apply the mutation, increment `generation`, recompute CRC, write to the **inactive** key, read back and verify length/CRC/generation, then mark it active. The previous snapshot remains intact until the next successful write.
- Failure: if the write or readback fails, the previous snapshot remains authoritative and admission replies `503` (never 202). If NVS reports `ESP_ERR_NVS_REMOVE_FAILED`, the new value may actually become durable after re-init: keep the in-RAM record marked **unverified**, do not execute it, and let a retry with the same ID resolve as a duplicate (or a fresh 202) after re-init. Log both cases distinctly.
- Erase old v1 key only after two consecutive successful v2 writes and a verified boot read.
- Wear: at up to three writes per command (admit as `queued`, start as `executing`, store result) and typical farm rates, NVS wear leveling is not a practical limit; no telemetry history is ever written to NVS.

### 8.4 Migration from v1

1. On first v2 boot, if `journal` exists with exactly 1,712 B, decode v1 entries.
2. Map **by name, never numerically** (v1 `EXECUTING=0` would collide with v2 `queued=0`): `EXECUTING` → `executing` (then the normal boot rule converts it to `outcome_uncertain`), `RESULT_PENDING_ACK` → `result_pending`, `ACKNOWLEDGED` → `acked`, `OUTCOME_UNCERTAIN` → `outcome_uncertain`.
3. Set `origin = cloud` for all migrated entries, `cloud_ack_pending = 1` for unacked ones, `local_delivery_pending = 0`.
4. Preserve IDs, results, reasons. Initialize per-key high-water to 0 (no local commands exist yet, so no replay exposure).
5. Write v2 to `journal_a`, verify, then to `journal_b`. Keep `journal` untouched for rollback; delete it only after the v2 path has been stable (explicit ops step, not automatic).
6. If any migrated entry is unacked, journal sync must continue to reconcile it exactly as v1 did.

### 8.5 Slot classes and ack obligations

| Class | Slots | Admission rule | Eviction rule |
|---|---|---|---|
| E-stop | 4 (reserved) | Always admitted if any estop slot free; if none, execute and report unjournaled (preserve current safety exception) | Only after its ack obligation is met, or by explicit operator clear |
| Local ordinary | 6 | 429 when none free | `acked` after local delivery retention, or TTL |
| Cloud ordinary | 3 | Cloud row marked `failed` with reason "device journal full" when none free | `acked` after verified Supabase PATCH |
| Shared ordinary | 3 | Either origin | Per-origin ack of the occupying record |

This prevents a flood of local commands from starving cloud reconciliation and vice versa. The 4 e-stop slots remain unreachable by ordinary commands.

**Ack obligations**

- `origin=local`: `local_delivery_pending` clears when the app retrieves a terminal status (`GET /v1/commands/{id}`) or when the local retention TTL expires (then the record becomes `acked` and evictable; the app must treat an evicted ID as unknown, never as failed).
- `origin=cloud`: `cloud_ack_pending` clears only when the Supabase PATCH is verified (existing `journalMarkAcked` semantics). A failed PATCH leaves it pending and re-emits on the next journal sync.
- A record is evictable only when **every** pending obligation for its origin is cleared. There is no "the other origin's ack" requirement.

### 8.6 Retention and bounded limits (must be stated to users)

- Capacity is 16 records. The journal is a bounded dedup window, not an infinite ledger.
- Once an acknowledged local record is evicted, a replay of the same ID could execute again; therefore the app must never reuse an ID, and the per-key sequence high-water rejects old **requests** even after eviction. A new request with a new sequence but an old ID is an app bug and cannot be distinguished from a new command.
- An `outcome_uncertain` record is never silently converted to success or failure. It is reported as `uncertain` and can be cleared only by operator action or an explicit policy.
- Exact-once physical execution is **not** claimed. The guarantee is: an ID is journalled durably before execution, duplicates within the window are not re-executed, and uncertain outcomes are reported honestly.

---

## 9. Command Lifecycle, Acknowledgement, and Reboot Recovery

### 9.1 States

```
(phone) queued ──signed POST──► [device] RECEIVED (RAM only, not acknowledged)
                                     │ auth ok
                                     ▼
                                  QUEUED  (durable, 202 sent)
                                     │ second durable write immediately before actuation
                                     ▼
                                 EXECUTING
                                     │ executeCommandType()
                                     ▼
                              RESULT_PENDING (executed=0/1)
                                     │ local GET or cloud PATCH ack
                                     ▼
                                  ACKED (evictable)

QUEUED   --reboot--> NOT_EXECUTED  (no physical action was possible; reported as not executed)
EXECUTING--reboot--> OUTCOME_UNCERTAIN (never re-execute; report honestly)
```

The separate `QUEUED` state exists because "admitted" and "started" are different facts. `QUEUED` is written once with the sequence high-water so 202 can be returned; a second write sets `EXECUTING` immediately before `executeCommandType()`. If power fails while `QUEUED`, the device can truthfully report "not executed" instead of the over-conservative "uncertain". If the `EXECUTING` write fails, actuation does **not** start (fail closed) and the record is handled as a failed/not-executed result as far as NVS allows.

`ACCEPTED` (202) is **not** a result state. The phone distinguishes: `queued`, `admitted`, `executing`, `succeeded`, `failed`, `uncertain`, `not_executed`, `not_delivered`, `unknown_after_eviction`.

### 9.2 Reboot recovery matrix

| Crash/reboot point | Persisted state | On boot | Physical action | Reported outcome |
|---|---|---|---|---|
| Before admission write | nothing | nothing | none | 503 / `not_delivered` (if app saw no 202) |
| During admission write | old snapshot or new valid snapshot | pick valid snapshot | none | 202 if write verified; otherwise 503 |
| After admission, before start write | `queued` + hwm | mark `result_pending`, `executed=0`, reason "not executed (reboot before start)" | **none** | `not_executed` |
| After start write, before/during execution | `executing` | convert to `outcome_uncertain` | actuators off via boot gate reset | `uncertain` |
| After result write, before ack | `result_pending` + result | keep result; re-emit for its origin | none | stored result |
| After ack | `acked` | evictable; no action | none | stored result until retention |
| Corrupt active snapshot, valid inactive | older generation | use inactive; rewrite | none | older records preserved; newest possibly lost → app sees `unknown_after_eviction` |
| Both snapshots corrupt | none | start empty, log `[JOURNAL] no valid snapshot` | none | all prior IDs unknown; sequence hwm lost (documented risk) |

The boot order already forces `PIN_AUGER`/`PIN_PUMP` LOW before anything else; that invariant must not change. A reboot during an auger run physically stops the auger (GPIO reset), which is the safe direction.

### 9.3 Admission handshake (durability without handler ownership)

Because the HTTP handler must not write the journal, and because 202 must mean durable:

1. `httpTask` validates size, headers, grant, signature, and clock policy, then sets up a pending request.
2. It sends an `AdmissionMsg{id, type, origin, key_id, seq, ts, body_crc, is_estop}` to `admissionQueue` (depth 4) and waits on `admissionAckQueue` (depth 4) for a matching ID, bounded to 1,000 ms.
3. `loopTask` drains `admissionQueue` **before** ordinary commands and state machines: checks dedup by ID, checks the sequence high-water, allocates a slot, writes the record as `queued` + high-water in one snapshot write, and sends the ack with `accepted`, `duplicate`, or a reason (`journal_full`, `nvs_failed`, `id_body_mismatch`, `sequence_replay`).
4. Only on `accepted` does `httpTask` send `202`. On `duplicate` it sends `200` with the stored state.
5. `loopTask` then performs the `EXECUTING` write immediately before `executeCommandType()`. If that write fails, actuation does not start.
6. On timeout, `httpTask` sends `503` with `retry_same_id: true`. The client retries the identical signed request (same ID/seq). If the loop actually admitted it, the retry gets `200 duplicate`; if not, it gets `202`.
7. Execution happens after the ack is queued, in the same loop drain or the next pass. 202 therefore means "durably admitted", not "executed".

E-stop: uses an `is_estop` admission that is drained first and may use the reserved slots. The fail-closed rule for a failed `EXECUTING` write does **not** apply to e-stop: if either write fails, the hardware stop still executes and the response says `durable:false` with `"outcome not durably recorded"`. If the queue or journal is unavailable entirely, the existing safety exception still stops the hardware and reports honestly (never silently claims durability). This preserves `main.cpp:954-995`.

**Precondition:** the HTTP server must no longer run on `loopTask` (see §10.1). Running this handshake from inside `loopTask` would deadlock.

---

## 10. HTTP API Contract and Response Semantics

### 10.1 Server task model (precondition for all new endpoints)

- Create `httpTask` (core 0 or 1, priority 1, stack 6–8 KB) owning `WebServer`; `loopTask` no longer calls `handleClient()`.
- `loopTask` publishes a `SystemSnapshot` (telemetry fields, states, faults, uptime, journal stats) into a mutex-protected double buffer or a single-slot queue every pass. Handlers read only the snapshot. No handler reads live globals that `loopTask` mutates.
- All command handlers use the admission handshake; they never call `setPump`/`setAuger`, `requestFeed`, `emergencyStop`, `resetFaults`, `tareScale`, `executeCommandType`, or journal functions, and they never read the journal. Status reads go through `journalQueryQueue` to `loopTask`.
- The HTTP task sets `setContentLength`/timeouts appropriately; body limit 512 B; one client at a time is acceptable.
- Acceptance: a POST with a slow/malformed body cannot delay the auger-off state machine by more than a normal loop iteration (target < 20 ms jitter).

### 10.2 Endpoints

| Method | Path | Purpose | Auth |
|---|---|---|---|
| GET | `/health` | liveness + identity + auth/journal readiness | none (existing) |
| GET | `/telemetry` | cached snapshot | none (existing; OPEN whether to sign) |
| POST | `/v1/commands` | admit a signed command | signed |
| GET | `/v1/commands/{id}` | status/result from journal | signed |
| GET | `/v1/journal?limit=N` | recent records for reconciliation (bounded, sanitized) | signed |
| POST | `/v1/grants` | install a root-signed grant | pairing window only |
| GET | `/v1/grants` | list key IDs/labels/expiry (no public keys) | signed |
| DELETE | `/v1/grants/{key_id}` | revoke a grant | signed owner + pairing window or root-signed revocation |

### 10.3 `POST /v1/commands`

Request body (≤ 512 B):

```json
{
  "id": "6f1c2f4e-6c1f-4c47-9a0e-2f0f0b1a9c11",
  "type": "feed_now",
  "created_at": "2026-12-08T14:03:11Z",
  "args": {}
}
```

- `id` must be a canonical lowercase UUIDv4 generated by the app; the device never generates IDs.
- `type` ∈ `feed_now`, `emergency_stop`, `reset_faults`, `tare_scale`. `refill_water` is rejected as unsupported (`main.cpp:754-756`).
- `created_at` is informational; ordering authority is `X-Sequence`.

Responses:

| Code | When | Body |
|---|---|---|
| 202 | durably admitted | `{"id":"…","state":"admitted","transport":"local","journal_slot":7,"durable":true}` + `Location: /v1/commands/<id>` |
| 200 | duplicate ID, record exists | `{"id":"…","state":"queued|executing|succeeded|failed|uncertain|not_executed","duplicate":true,"result":{"executed":true,"reason":"accepted"}}` |
| 400 | invalid JSON / missing fields | `{"error":"malformed_json","detail":"…"}` |
| 401 | missing/invalid signature or unknown key | `{"error":"bad_signature"}` / `{"error":"unknown_key"}` |
| 403 | grant expired/revoked/not permitted | `{"error":"grant_expired"}` / `{"error":"not_permitted"}` |
| 409 | sequence replay or ID body mismatch | `{"error":"sequence_replay","high_water":42}` / `{"error":"id_body_mismatch"}` |
| 413 | body > 512 B | `{"error":"body_too_large"}` |
| 415 | wrong content type | `{"error":"unsupported_media_type"}` |
| 422 | unsupported command type | `{"error":"unsupported_type","allowed":["feed_now","emergency_stop","reset_faults","tare_scale"]}` |
| 429 | no ordinary slot for this origin | `{"error":"journal_full","retry_after_s":30}` |
| 503 | journal/NVS unavailable or admission ack timeout | `{"error":"journal_unavailable","retry_same_id":true}` |
| 500 | internal error | `{"error":"internal"}` |

**Never** return `200 {"state":"done"}` at admission. 202 is the only success-at-admission code.

### 10.4 `GET /v1/commands/{id}`

- Signed with `METHOD=GET`, `PATH=/v1/commands/<id>`, empty-body hash.
- `200` → `{"id","origin":"local","state":"queued|executing|succeeded|failed|uncertain|not_executed|acked","executed":true|false|null,"reason":"…","admitted_at":…,"result_at":…,"duplicate":false}`
- `404` → `{"error":"unknown_or_evicted"}` (client must not convert this to failure; it means the retention window passed)
- Reads only via `journalQueryQueue` to `loopTask` (and the published snapshot); never touches `resultQueue`.

### 10.5 `POST /v1/grants` (pairing only)

- Only while the pairing window is open; otherwise `403 {"error":"pairing_closed"}`.
- Body: `{"grant":"<base64 grant text>","sig":"<base64 r||s>","label":"Bren's phone"}`.
- Verifies root signature, `device_id`, key hash, serial monotonicity.
- `201` installed; `409` same key + same or older serial; `422` malformed; `413` too large.
- Stored in one of 4 NVS grant slots. Installing a 5th requires revoking one.

### 10.6 Compatibility and limits

- The published app must tolerate `404`/`503` and never treat them as "failed" without reconciliation.
- No secrets in query strings (they end up in logs). No CORS needed for the mobile app.
- `GET /health` should add `api_versions:["v1"]`, `auth_ready`, `pairing_open`, `journal:{"used":N,"free":M,"origin":"…"}`, `clock_synced`, `last_sync_age_s`, and `firmware`.
- The existing `/telemetry` schema is already consumed by the app; additive fields only.

---

## 11. Safety Invariants and Handler Discipline

These are non-negotiable and must be re-verified after every stage.

| Invariant | Enforcement point | Test |
|---|---|---|
| Pump is manual-only and never auto-refilled | No auto-refill path exists; `refill_water` unsupported (`main.cpp:754-756`); `updateWaterStateMachine` only enforces lockout/faults | Code review + HIL: no pump activation without a manual command |
| Empty reservoir blocks/stops the pump | `reservoirIsEmpty()` (`main.cpp:347`), `WATER_TANK_EMPTY_LOCKOUT`; pump off always allowed | HIL: force P25 LOW, command feed/pump attempts, verify pump LOW |
| E-stop has priority and latches both actuators off | `emergencyStop()` (`main.cpp:1716-1728`), `estopQueue` drained first (`main.cpp:1024-1028`), overflow slot | HIL: flood ordinary commands, send estop, measure stop latency |
| `reset_faults` never starts the pump | `resetFaults()` only clears states (`main.cpp:1730-1742`); no `setPump(true)` | HIL: estop → reset → verify pump stays OFF |
| Auger maximum run is bounded | `FEED_TIMEOUT_MS = 15000` (`system_config.h:34`), `updateFeedStateMachine` timeout | HIL: force no bowl change, verify 15 s cutoff |
| Serial `s` is the local emergency stop | `handleSerialCommands` case `'s'` (`main.cpp:1788-1793`) | Serial test |
| Boot forces both gates LOW first | `setup()` (`main.cpp:1819-1824`) | Scope/logic test |
| No command bypasses journal/safety | All actuator writes are in `setPump`/`setAuger`, called only from loopTask state paths | Static analysis + code review |
| Journal protection is never removed to save flash | This report forbids it; Stage acceptance rejects it | Review gate |
| Authentication is never removed for convenience | Same | Review gate |
| Diagnostics are preserved | `printDiagnostics`, `/telemetry`, serial `d` | Regression test |

Handler discipline (Stage 2+):

- Handlers do not call `digitalWrite` on GPIO 13/14, do not call `requestFeed`, `emergencyStop`, `resetFaults`, `tareScale`, or `executeCommandType`.
- Handlers do not read sensors (no `pulseIn`, no HX711 conversion).
- Handlers do not mutate `commandJournal`, `feedState`, `waterState`, or `estopLatched`.
- Handlers never block on WiFi/TLS.
- The HTTP task is the only new caller of the admission queue.

Note on `tare_scale`: it blocks `loopTask` for up to ~0.5 s (`main.cpp:1701-1714`). This is pre-existing and bounded; the admission ack timeout must exceed it (1,000 ms). It is not made worse by this design, but it is why the ack timeout cannot be 100 ms.

---

## 12. Resource Assessment (Flash, RAM, NVS)

### 12.1 Measured baseline (fresh `platformio run`, 2026-12-08)

| Metric | Value | Basis |
|---|---|---|
| Platform | `espressif32 8.0.0` | `.pio/build/esp32dev/idedata.json` |
| Arduino core | 3.3.12 | `framework-arduinoespressif32 4.30312.261024` |
| IDF | 5.5.5 | build output |
| RAM (static) | 51,816 / 327,680 B (15.8%) | linker summary |
| Flash (program) | 1,272,700 / 1,310,720 B (97.1%) | linker summary |
| `firmware.bin` | 1,305,520 B | file size, measured |
| **Partition slack for the bin** | **5,200 B** | 1,310,720 − 1,305,520 |
| Linker headroom | 38,020 B | 1,310,720 − 1,272,700 |
| App partitions | `app0`/`app1` 0x140000 each (1.25 MB) | default `partitions.csv`; `platformio.ini` sets none |
| NVS | 0x5000 (20 KB) | default table |
| SPIFFS | 0x160000 (1.375 MB) | default table; **no SPIFFS/LittleFS usage in source** |
| Coredump | 0x10000 | default table |

The binding constraint is the **5,200 B bin slack**, not the 38 KB linker figure. Flash-segment padding and image headers consume the difference. Any code addition beyond a few KB will overflow the actual partition even if the linker still links.

### 12.2 Crypto is already in the image

`firmware.map` contains `mbedtls_ecdsa_verify`, `mbedtls_ecdsa_read_signature`, `mbedtls_ecp_point_read_binary`, `mbedtls_sha256_*`, `mbedtls_base64_decode`, and `esp_random`. `sdkconfig` has `CONFIG_MBEDTLS_ECDSA_C=y`, `CONFIG_MBEDTLS_ECP_DP_SECP256R1_ENABLED=y`, and hardware MPI/SHA enabled. Therefore the incremental flash cost of signing support is **glue code**, not a new crypto library.

### 12.3 Estimated increments (explained basis)

| Item | Est. flash | Est. RAM/stack | Basis |
|---|---|---|---|
| Journal v2 codec + A/B + CRC + migration | 3–5 KB | 2 × 2,176 B buffers ≈ 4.3 KB (or 2.2 KB if one buffer) | 128 B records, 16 slots; CRC32 table can be computed |
| Grant store + parsing | 2–3 KB | 4 × ~220 B ≈ 0.9 KB | 65 B pubkey + text parsing |
| ECDSA verify + base64 + canonical string | 3–5 KB | 2.5–3.5 KB peak stack | mbedTLS ECP/bignum; software verify ~10–40 ms at 240 MHz (measure in Stage 2B; budget 100 ms) |
| HTTP command handlers + JSON | 4–7 KB | 1–2 KB transient | ArduinoJson documents on the stack/heap |
| Snapshot + mutex + HTTP task | 2–3 KB | 6–8 KB task stack + ~400 B snapshot | separate task |
| Strings/log lines | 1–3 KB | — | human messages |
| **Total** | **≈ 15–26 KB** | **≈ 15–20 KB RAM** | |

RAM is not a concern (≈ 275 KB free static space). Flash is. Even the low end exceeds the 5,200 B bin slack.

### 12.4 Recommended partition layout (PROPOSAL, not applied)

Shrink the unused SPIFFS area to 128 KB and enlarge both app slots to 1.875 MB:

```csv
# name,   type, subtype,  offset,   size,     flags
nvs,      data, nvs,      0x9000,   0x5000,
otadata,  data, ota,      0xe000,   0x2000,
app0,     app,  ota_0,    0x10000,  0x1E0000,
app1,     app,  ota_1,    0x1F0000, 0x1E0000,
spiffs,   data, spiffs,   0x3D0000, 0x20000,
coredump, data, coredump, 0x3F0000, 0x10000,
```

- Total app capacity becomes 3.75 MiB across both slots; each slot gains 640 KiB (0x1E0000 − 0x140000 = 0xA0000).
- SPIFFS is unused today, so shrinking it does not remove a feature. If filesystem storage is planned later, use a dedicated data partition instead.
- This requires `board_build.partitions = partitions.csv` and a one-time USB reflash (OTA is not implemented).
- Alternative: `huge_app.csv` (single 3 MB app, no OTA) gives maximum headroom but permanently drops the OTA capability the current table preserves. Recommended only if OTA is formally abandoned.
- Keep `coredump`; do not drop diagnostics to make room.

### 12.5 NVS capacity

- Journal A/B: 4,352 B total. NVS is 20 KB = 5 pages of 4 KB; a 2,176 B blob fits inside one page (≈4 KB usable), so two blobs use two pages, leaving room for namespace entries and GC. This is workable but tight.
- Grants: 4 small entries share pages; negligible.
- Do **not** put telemetry history, logs, or command results in NVS. If journal slots or grants grow, add a dedicated NVS partition in the same partition-table change rather than inflating the `nvs` partition (which is boxed in by `otadata` at 0xE000).
- Wear: at up to three writes per command (admit as `queued`, start as `executing`, store result), plus occasional GC. At hundreds of commands per day this is far below NVS endurance; the A/B scheme also avoids rewriting the same page every time.

### 12.6 Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Partition change bricks boot if offsets are wrong | device offline until USB reflash | Validate offsets sum to 0x400000; test on bench board first; keep a known-good bin |
| Crypto timing on the HTTP task | slower response; estop delayed if it shares the task | Benchmark; admission ack timeout 1 s; estop admission drained first |
| NVS blob multi-page behavior | write failure on some IDF versions | Keep blobs < 4 KB; verify readback; fall back to one snapshot if the second write fails |
| Log strings growth | pushes over partition | Gate verbose logs behind a build flag; measure size after each stage |
| `BARE_BOARD_CLOUD_TEST 1` test transactions | dead code + strings, and boot-time blocking HTTP | Turn off once the cloud path is repaired (Stage 0/4); frees flash and removes boot-time TLS |

Do not remove safety logic, journal protection, authentication, or diagnostics to save flash. Resize the partition instead.

---

## 13. Staged Implementation Plan

Dependency order: **Stage 0 (ops, parallel) → Stage 1 → Stage 2A → Stage 2B → Stage 3 → Stage 4 → Stage 5.** Stage 0 is not firmware work, but Stage 4 cannot pass without it.

### Stage 0 — Cloud contract repair (ops/backend; prerequisite for fallback)

**Goal:** make the cloud path capable of authenticating a device and enforcing ownership, without opening `anon`.

**Files/artifacts (to be authored later, not now):** new migration `supabase/migrations/003_device_auth.sql`; ops runbook; RLS test script.

**Work items**

1. Add `GRANT USAGE ON SCHEMA public` and table privileges to `authenticated` only (never `anon`). Grant `SELECT/INSERT/UPDATE` on `commands`, `SELECT/INSERT/UPDATE` on `device_state`, `SELECT` on `devices`, `SELECT` on `schedules`, `INSERT/SELECT/UPDATE` on `alerts`.
2. Create a device identity issuer: an Edge Function that exchanges a provisioned device credential for a short-lived JWT with `device_id` and `role: device` claims, or an equivalent server-side proxy. Do not embed a service-role key in firmware.
3. Align the device row: either create `devices` with `id = DEVICE_ID`, or change firmware identity to the existing row's `id`. Bind `user_id` through an enrollment flow.
4. Add an idempotent `device_state` upsert path that supplies every NOT NULL/CHECK column (including a defined value for the removed trough fields, or a migration to drop them).
5. Add a device-scoped command INSERT policy only if devices are ever allowed to create commands (they should not be; the app inserts).
6. Add `revoked_at`/`grant_serial` storage for device grants if Supabase is the grant authority.

**Acceptance:** anon probes still return 401; an authenticated owner can read only their rows; a device JWT can select/update only its own `device_state` and `commands`; a state upsert succeeds; no service-role key exists in firmware or app.

**Risks:** granting too broadly; using the publishable key as a device credential; breaking the app's current insert path.

**Explicitly excluded:** firmware changes, local command API.

---

### Stage 1 — Journal v2 foundation (RECOMMENDED FIRST)

**Goal:** make durable command tracking origin-aware and crash-safe, with zero new endpoints, zero crypto, and zero Flutter changes.

**Files/symbols**

- `firmware/esp32/src/main.cpp` sections 11e/11f (`storeCommandJournal`, `loadCommandJournal`, `journalAlloc`, `journalMarkAcked`, `emitJournalSyncBatch`, `handleQueuedCommand`).
- New: `firmware/esp32/src/journal_store.cpp`, `firmware/esp32/include/journal_store.h` (codec, A/B, CRC, migration, high-water, quotas).
- `firmware/esp32/include/config/system_config.h`: slot quotas, retention constants, version.
- `platformio.ini` + `partitions.csv`: raise app partition if needed **before** code growth.

**Work items**

1. Implement the §8 blob format and A/B write/read/verify.
2. Port v1 load/migration; keep the `journal` key for rollback.
3. Replace `journalMarkAcked(id, patchOk)` with origin-aware `journalAckLocal(id)` / `journalAckCloud(id, verified)`.
4. Change `emitJournalSyncBatch` to emit only `origin=cloud` entries with `cloud_ack_pending`.
5. Add per-key sequence high-water API (`journalCheckAndReserveSeq(key_id, seq)`), persisted in the same snapshot as admission, plus the `queued` → `executing` transition and both boot rules (`queued` → not executed; `executing` → uncertain).
6. Add quotas and retention; preserve the e-stop exception and reserved slots.
7. Add journal diagnostics to `/health` and periodic logs (`used/free`, `uncertain` count, generation, last write result).
8. Turn off `BARE_BOARD_CLOUD_TEST` only if it does not change cloud behavior; otherwise defer to Stage 4.

**Tests:** host-side codec/CRC/migration unit tests; HIL power-cut at each write point; NVS full injection; corrupt-blob boot; 1,000 randomized admissions; verify no cloud-visible behavior change with a mocked transport.

**Acceptance:** no local-origin record can block cloud reconciliation; a corrupt/torn blob is detected and the other snapshot is used; v1 entries migrate and reconcile; a reboot from `queued` reports `not_executed` and a reboot from `executing` reports `uncertain`; e-stop still works with a full journal and with NVS failure; binary fits the new partition; no safety invariant regressed.

**Rollback:** keep v1 key and code path behind a compile flag; reflashing previous firmware reads v1 unchanged.

**Explicitly excluded:** HTTP handlers, signature verification, grants, Flutter, Supabase schema.

---

### Stage 2A — Move HTTP off the actuator loop

**Goal:** eliminate the 5–10 s blocking risk and prepare for admission.

**Files/symbols:** `main.cpp` (`httpServer`, `setup`, `loop`, `handleHealth`, `handleTelemetry`), new `http_task.cpp`, snapshot struct in `main.cpp`/header.

**Work items**

1. Create `httpTask` with `WebServer`; remove `httpServer.handleClient()` from `loop()`.
2. Publish `SystemSnapshot` from `loopTask` (mutex or double buffer); rewrite `/health` and `/telemetry` to read only the snapshot.
3. Keep response schemas byte-compatible for the app.
4. Add `/health` readiness fields (`api_versions`, `auth_ready:false`, `journal` stats).
5. Measure worst-case loop jitter under a slow POST and a header-stall client.

**Acceptance:** `/telemetry` latency < 5 ms; loop iteration p99 < 20 ms while an HTTP client stalls; auger timeout still fires within 15 s ± 100 ms; no data race reports in review.

**Risks:** reading globals from another task; stack sizing; increased RAM. **Rollback:** flag to run the server on `loopTask` again (unsafe, bench only).

---

### Stage 2B — Grants, signature verification, local admission

**Goal:** a signed local command can be durably admitted and its status read, with no cloud dependency.

**Files/symbols:** new `grant_store.cpp/.h`, `command_auth.cpp/.h`, `admission.cpp/.h`; `main.cpp` (`processCommandQueue`, `CommandMsg` gains `origin/key_id/seq`, journal calls); `system_config.h` (`ADMISSION_QUEUE_LENGTH`, timeouts); `trust_root.h` (root public key).

**Work items**

1. Grant storage in NVS + pairing window via serial `p` (5 min) + `POST /v1/grants`.
2. Canonical string builder, base64 decode, raw `r||s` ECDSA verify, sequence check.
3. `admissionQueue`/`admissionAckQueue` handshake; `loopTask` performs dedup, sequence, and the durable journal write; `httpTask` never touches the journal. 202 only after a verified durable admission.
4. `POST /v1/commands`, `GET /v1/commands/{id}` (via new `journalQueryQueue`/`journalQueryAckQueue`, depth 4, so the handler never reads the journal), `GET /v1/journal` (bounded).
5. Origin-aware journal calls; local ack on status retrieval.
6. E-stop bypass path that still stops hardware when admission/journal fails and reports `durable:false`.
7. Add `auth_ready:true` to `/health`.

**Acceptance:** valid signature → 202 then terminal status; bad signature → 401; replay → 409; expired grant → 403; journal full → 429; estop under load stops within the measurement budget; no per-command Supabase traffic.

**Risks:** crypto timing, header parsing, clock policy, grant provisioning UX. **Rollback:** disable `POST /v1/commands` via flag; grants can remain stored.

---

### Stage 3 — Flutter local-first command path

**Goal:** the app creates durable, signed, local-first commands and reconciles them.

**Files/symbols (new/modified):** `coopcontrol/lib/core/commands/app_key_store.dart`, `command_signer.dart`, `local_command_client.dart`, `command_outbox.dart`, `command_transport_selector.dart`; modify `data/repositories/command_repository.dart`, `supabase_command_repository.dart`, `features/home/home_screen.dart` (`_sendCommand`), `core/networking/esp32_client.dart`; add `flutter_secure_storage` or platform channels (no crypto plugin exists today).

**Work items**

1. Generate/load P-256 key pair in secure storage; compute `key_id`.
2. Obtain/install a backend-signed grant (enrollment flow).
3. Persist an outbox item before sending; one in-flight per key.
4. Sign canonical bytes; POST; handle 202/200/4xx/5xx with typed states.
5. Poll `GET /v1/commands/{id}`; stop on terminal; mark `unknown_after_eviction` on 404.
6. UI: show queued/admitted/executing/succeeded/failed/uncertain/not_executed/unknown_after_eviction; replace the current "submitted — waiting" dead end.
7. Crash/restart recovery: resume or reconcile outbox entries; never create a duplicate ID.

**Acceptance:** tapping twice produces one physical execution; killing the app after 202 and reopening reconciles correctly; airplane mode yields `not_delivered` without a phantom cloud command; no command is ever sent over both transports.

**Risks:** iOS local-network permission/ATS, Android cleartext, key loss on reinstall (requires re-grant), clock skew, and **key custody**: `flutter_secure_storage` stores bytes but does not perform ECDSA. Expect either a pure-Dart P-256 implementation (`cryptography` package) with the private key held in app-private storage, or a platform channel that signs inside Keystore/Keychain (DER output must be converted to raw `r||s`). If hardware-backed signing is not feasible, document the software-storage compromise rather than pretending it is hardware-backed.

---

### Stage 4 — Cloud fallback and reconciliation

**Goal:** off-LAN commands work through Supabase using the same journal and ID discipline.

**Files/symbols:** `supabase_command_repository.dart` (client-generated ID insert), firmware `supabasePollCommands`/`patchCommandStatus`, journal origin=cloud paths, `secrets.h` device credential, `main.cpp` cloud auth.

**Work items**

1. Use Stage 0 device identity; send `Authorization: Bearer <device JWT>` and validate TLS (replace `setInsecure()` where feasible).
2. Poll commands, admit with `origin=cloud`, execute, PATCH with verification.
3. App inserts a command with its pre-generated ID only when transport=cloud.
4. Reconcile local vs cloud status in the app (local first, cloud second, unknown preserved).
5. Keep `journal_sync` bounded and cloud-only.

**Acceptance:** an off-LAN command executes once; a PATCH loss does not re-execute; the app resolves the same ID from either source; no anon access; no duplicate rows.

**Risks:** device token storage/expiry, clock, Supabase rate limits, polling latency (≥ 2.5 s).

---

### Stage 5 — History, telemetry hardening, and operations

**Goal:** make the system operable and diagnosable.

**Work items:** cloud telemetry with correct NOT NULL handling; local command history retention; audit of uncertain outcomes; metrics (journal usage, auth failures, clock state); decide OTA; server-key rotation plan; backup/restore of grants; documentation.

**Acceptance:** an operator can explain every uncertain command; no silent data loss; recovery from a lost phone key is documented.

---

## 14. Testing Matrix

| ID | Area | Setup / action | Expected |
|---|---|---|---|
| T-01 | Journal codec | Encode/decode 10,000 random records, fuzz lengths/CRCs | Never trusts invalid data; round-trip exact |
| T-02 | A/B write | Power-cut during each byte range of the write | Boot selects the last valid generation; no execution from torn record |
| T-03 | Corrupt blob | Flip bits / truncate both snapshots | Detected; empty start logged; no crash |
| T-04 | v1 migration | Seed a v1 blob with all four states | Mapped correctly; cloud sync still reconciles |
| T-05 | Quotas | Fill 6 local + 3 cloud + 3 shared | Next local → 429; estop still admitted in reserved slots |
| T-06 | Local ack | Admit local, GET status | Record becomes acked and evictable; no cloud PATCH attempted |
| T-07 | Cloud ack | Admit cloud, PATCH fails repeatedly | Stays pending, re-emitted, never evicted |
| T-08 | Seq replay | New command ID, reused `seq` | 409 `sequence_replay`; no execution; hwm unchanged |
| T-09 | ID replay | Same ID + same `seq` + same body | 200 duplicate; no execution; stored state returned |
| T-10 | ID mismatch | Same ID + different body | 409; original record intact |
| T-11 | Bad signature | Corrupt r/s, wrong curve, DER instead of raw | 401; no journal write |
| T-12 | Unknown key | Random key_id | 401 unknown_key |
| T-13 | Grant binding | Grant for another device_id | 403/422; not installed |
| T-14 | Grant expiry | Expired grant with synced clock | 403 |
| T-15 | Clock unsynced | Boot without NTP, send command | Documented policy honored; `clock_unsynced` flagged; no crash |
| T-16 | Pairing window | POST grant with window closed / open | 403 / 201; window auto-closes |
| T-17 | E-stop priority | Flood ordinary commands, then estop | Stop within budget; journaled; estop-first drain observed |
| T-18 | Estop journal full | Fill all slots, send estop | Actuators off; response says durable:false honestly |
| T-19 | Estop NVS failure | Inject write failure, send estop | Actuators off; unjournaled result reported |
| T-20 | Reset faults | E-stop → reset_faults | Pump stays OFF; states cleared |
| T-21 | Empty reservoir | Force P25 LOW, attempt feed/pump | Pump blocked/stopped; no auto-refill |
| T-22 | Auger timeout | Disable bowl response, feed | Auger off at 15 s |
| T-23 | HTTP blocking | Slow POST / header stall from a LAN client | Loop jitter < 20 ms; auger cutoff unaffected |
| T-24 | Admission ack loss | Drop ack, client retries same ID | 200 duplicate or 202; exactly one execution |
| T-25 | Reboot matrix | Cut power at each state (queued/executing/result/acked) | Table in §9.2 holds; `queued` never reports uncertain |
| T-26 | App outbox | Kill app after 202, reopen | Reconciliation, no duplicate send |
| T-27 | App double tap | Rapid double tap | One outbox item / one execution |
| T-28 | Transport rule | Local connect refused | `not_delivered`; no automatic cloud insert |
| T-29 | Cloud fallback | Off-LAN, pending row, PATCH dropped | One execution; journal replays result |
| T-30 | RLS matrix | anon / owner / other user / device JWT | Deny, allow own, deny other, allow own only |
| T-31 | State upsert | Fresh device_state insert | All NOT NULL/CHECK satisfied; client reads back |
| T-32 | Safety regression | Full serial suite `f/t/r/s/d/?` | Behavior unchanged; `s` stops both actuators |
| T-33 | Flash/RAM budget | Build each stage | Bin fits partition; log free heap and min stack |
| T-34 | Telemetry schema | App against new `/telemetry` | Existing fields unchanged; additive fields ignored safely |

Minimum release gate: T-02, T-03, T-08, T-09, T-11, T-17, T-18, T-20, T-21, T-22, T-23, T-29, T-32 must pass on hardware, not only host tests.

---

## 15. Unresolved Decisions and Recommended First Implementation Stage

### 15.1 Unresolved decisions

| ID | Decision | Options | Recommendation / impact |
|---|---|---|---|
| U-01 | Grant provisioning channel | Serial `p` window; BLE; backend pushes grant over cloud while device polls | Serial `p` window first (no new hardware, physical presence, ephemeral). BLE/button later. Blocks Stage 2B. |
| U-02 | Offline clock policy for expiry/timestamp | Fail closed; advisory expiry; require NTP before actuating | Advisory expiry + mandatory sequence anti-replay + `clock_unsynced` flag; revisit if threat model demands fail-closed. Blocks Stage 2B. |
| U-03 | Grant lifetime and rotation | 30/90/365 days; per-app; revocable | 90 days for operators, 365 for owner; rotation requires re-grant while on LAN. Affects UX and Stage 2B. |
| U-04 | Revocation propagation while offline | Pairing-window install; root-signed revocation over the cloud; expiry only | Root-signed revocation accepted during a pairing window + short lifetimes; document that a lost phone may require physical access to revoke immediately. |
| U-05 | Retention TTL and slot quotas | 10 min / 1 h / 24 h; 6-3-3 split | 30 min local retention, 6 local / 3 cloud / 3 shared / 4 estop; tune after usage data. |
| U-06 | Cloud device identity mechanism | Edge Function JWT; per-device API key + proxy; service role (rejected) | Edge Function minting short-lived `device_id` JWT. Blocks Stage 0/4. |
| U-07 | Cloud fallback when device is offline | Queue with TTL; reject; queue only non-actuating | Queue with short TTL and explicit "expired" status; never execute a stale feed command silently. |
| U-08 | iOS/Android local transport security | Keep cleartext; add TLS with pinned cert; use a local VPN/tunnel | Cleartext is already configured on both platforms (`NSAllowsLocalNetworking` + usage description on iOS; `usesCleartextTraffic` on Android). Signatures protect integrity/auth but not confidentiality; document the LAN trust assumption and revisit TLS if telemetry/commands must be private. |
| U-09 | App key storage and signing | `flutter_secure_storage` + pure-Dart `cryptography`; platform channel inside Keystore/Keychain; both | Start with secure storage + pure-Dart P-256, convert DER→raw `r||s`; move to hardware-backed signing only if a maintained plugin exists. Do not claim hardware backing it does not have. Blocks Stage 3. |
| U-10 | Telemetry authentication | Open on LAN; signed GET; per-key token | Start open (current behavior), add signed GET in Stage 5 if threat model requires. |
| U-11 | OTA and partition layout | Enlarge A/B (proposed); huge_app single slot; keep 1.25 MB and shrink code | Enlarge A/B to 1.875 MB and shrink unused SPIFFS; revisit OTA in Stage 5. Blocks Stage 1 build. |
| U-12 | Multi-user roles | Owner only; owner+operator; per-command ACL | Owner+operator with allowed-command mask; UI in Stage 3/5. |
| U-13 | Cloud mirroring of local commands | None; audit copy; sync status | Audit copy only (write-once, never executable) if history is required; must not become a second transport. |
| U-14 | Meaning of `feed_now` success | Accepted into state machine; physical completion | Keep current "accepted" semantics; expose physical outcome via telemetry only. |

### 15.2 Recommended first implementation stage

**Implement Stage 1 (journal v2) first, after the Stage 0 ops work is scheduled.** Run Stage 0 in parallel because it is independent of firmware, but do not block Stage 1 on it.

**Why Stage 1 first**

1. It fixes F-08, the defect that would make every later local-command stage unsafe: without origin-aware acknowledgement, local commands permanently consume ordinary slots.
2. It fixes F-09 (torn/corrupt journal silently starting empty), which currently undermines every duplicate-prevention claim.
3. It adds the sequence high-water and origin fields that Stage 2B's authentication depends on, so Stage 2B does not need a second journal migration.
4. It is testable on the bench without a phone, cloud, or crypto.
5. It has a clean rollback: v1 key retained, v2 behind new keys.

**Prerequisites for Stage 1**

- Approve the partition-table change (U-11) or an equivalent flash reduction, because the current bin slack is 5,200 B.
- Freeze the journal record format in §8 before coding; changing it later forces another migration.
- Agree on retention/quotas (U-05) at least provisionally.

**Explicit exclusions for Stage 1**

No `POST /v1/commands`, no signature verification, no grants, no pairing window, no HTTP task move, no Flutter changes, no Supabase migrations, no telemetry changes. The local-origin code paths exist and are unit-tested, but no local command can reach them yet.

**Exit criteria**

- T-01 through T-07 pass, including power-cut and corrupt-blob tests.
- The full existing cloud reconciliation path still works against a mocked/working Supabase.
- `/health` reports journal generation, usage, and last write result.
- The firmware bin fits the new partition with ≥ 100 KB headroom for Stage 2.
- No safety invariant changed; serial `s`, e-stop reservation, and the NVS-failure e-stop exception still pass.

### 15.3 What must not happen in any stage

- Do not allocate pump or auger control to the HTTP task.
- Do not let a handler write the journal or bypass the admission queue.
- Do not return 202 before durable admission.
- Do not send one command over both transports.
- Do not create a new command ID because a response was lost.
- Do not claim exactly-once physical execution.
- Do not provision a permanent bearer token over USB serial.
- Do not weaken RLS by granting `anon`.
- Do not remove safety logic, journal protection, authentication, or diagnostics to save flash.
- Do not reintroduce GPIO19 or auto-refill; the reservoir float is P25 only and the pump remains manual.

---

### Appendix A — Key source references

| Topic | Reference |
|---|---|
| Loop order / HTTP on loop | `firmware/esp32/src/main.cpp:2002-2046` |
| HTTP routes | `main.cpp:1933-1935` |
| Journal struct/states | `main.cpp:273-291` |
| Journal load/store | `main.cpp:765-809` |
| Slot allocation / ack | `main.cpp:825-866` |
| Sync batch | `main.cpp:878-908` |
| Duplicate replay | `main.cpp:938-949` |
| Admission/NVS failure behavior | `main.cpp:954-1005` |
| Queue drain order | `main.cpp:1022-1050` |
| Cloud poll / PATCH | `main.cpp:1116-1298` |
| Reconciliation | `main.cpp:1300-1395` |
| Cloud task | `main.cpp:1430-1438` |
| Local telemetry handler | `main.cpp:1471-1558` |
| Safety functions | `main.cpp:1716-1742` |
| Serial `s` | `main.cpp:1788-1793` |
| Boot gates LOW | `main.cpp:1819-1824` |
| Queue/journal constants | `firmware/esp32/include/config/system_config.h:52-82` |
| Pinout | `firmware/esp32/include/config/board_pins.h:9-22` |
| App command send | `coopcontrol/lib/features/home/home_screen.dart:875-933` |
| App command repository | `coopcontrol/lib/data/repositories/supabase/supabase_command_repository.dart` |
| Local client | `coopcontrol/lib/core/networking/esp32_client.dart` |
| Local-first telemetry selection | `coopcontrol/lib/features/home/dashboard_controller.dart:145-163` |
| Schema/policies | `supabase/migrations/001_init.sql` |
| Only existing GRANT | `supabase/migrations/002_users.sql:19` |

### Appendix B — Probe commands used (read-only)

```
curl -i -H "apikey: <publishable>" "https://<project>.supabase.co/rest/v1/devices?select=id&limit=1"
curl -i -H "apikey: <publishable>" "https://<project>.supabase.co/rest/v1/device_state?select=device_id&limit=1"
curl -i -H "apikey: <publishable>" "https://<project>.supabase.co/rest/v1/commands?select=id&limit=1"
platformio run          # in firmware/esp32
```

Observed: HTTP 401 with `42501 permission denied for table ...` for all three tables. No write requests were issued.
