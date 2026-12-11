# CoopControl — System Architecture

Ground-truth documentation generated from the source tree on 2026-12-12,
updated for physical-trigger pairing & zero-trust account binding
(migration `005_device_pairing_binding.sql`).
Every endpoint, pin, table, payload, and state machine below was traced
directly from code. Where a feature exists only as scaffolding or is
unreachable, it is called out explicitly in §6.

---

## 1. System Overview & End-to-End Architecture

CoopControl is an automated poultry feed-and-water management system for a
single coop. An ESP32-WROOM-32 (HiLetgo ESP-32S V1.1, 38-pin) reads load-cell,
ultrasonic, and float-switch sensors, drives a feed auger and a water pump
through MOSFETs, and runs all safety interlocks autonomously on-device. A
Flutter mobile app ("CoopControl") monitors the system, issues commands, and
edits feeding schedules. Supabase provides cloud persistence, authentication,
and a command/telemetry relay.

**Primary operational modes:**

- **Local-first / LAN mode (primary).** The ESP32 hosts an HTTP server on
  port 80 (`GET /health`, `GET /telemetry`, `GET`/`POST /v1/commands`,
  `GET`/`PUT /v1/schedules`, `POST /v1/pair`, `GET /v1/status`) plus UDP/mDNS
  auto-discovery. The app polls `/telemetry` ~1×/s, pushes schedules via
  `PUT /v1/schedules`, and sends commands via `POST /v1/commands`, all
  authenticated with a per-device `X-Device-Token` header. Commands execute
  on the ESP32 even with the phone disconnected; onboard schedules fire on
  the ESP32's own NTP-synced clock (UTC+8).
- **Zero-trust pairing & account binding.** A physical momentary button on
  GPIO 23 (or Serial `p`) opens a 30 s pairing window; `POST /v1/pair`
  rotates a fresh 32-hex local token and returns `device_id` + token. The
  app then calls the `claim_paired_device` RPC (proof-of-proximity: requires
  the just-issued token + an authenticated session) to bind `devices.id`
  to `auth.uid()`. `unpair_device` releases the binding. Until a controller
  is paired, the app shows an "Unpaired Account Gate" and all ESP32/cloud
  device providers stay inert.
- **Cloud / Supabase mode (secondary).** The ESP32 pushes telemetry
  (`PATCH /rest/v1/device_state`) and polls pending commands
  (`GET /rest/v1/commands`) over HTTPS from a dedicated FreeRTOS task.
  The app uses Supabase Auth + Realtime streams for `device_state`,
  `commands`, `schedules`, and `alerts`, and inserts command rows that the
  firmware later executes. See §6 — the firmware currently authenticates to
  Supabase with the anon key only (no JWT), and the in-repo migrations grant
  no `anon` table privileges, so this path returns 401/42501 per the live
  probe documented in `docs/investigation/local-first-command-architecture.md`.
- **Offline/autonomous fallback.** All hardware control (feed dispensing,
  water refill, safety interlocks, onboard schedules, serial bench commands)
  works with Wi-Fi down; only remote monitoring and cloud commands degrade.

### Architecture diagram

```mermaid
flowchart LR
    subgraph Coop["Chicken Coop Hardware"]
        HX["HX711 load cell<br/>DT=P16 SCK=P4"]
        US["HC-SR04 ultrasonic<br/>TRIG=P27 ECHO=P26"]
        F1["Float P25 reservoir<br/>(dry-run interlock)"]
        F2["Float P19 water tray<br/>(auto-refill trigger)"]
        PUMP["R385 12V pump<br/>via HW-548 MOSFET P13"]
        AUG["SGM37 12V auger<br/>via HW-548 MOSFET P14"]
        LED["Onboard LED P2<br/>(boot/pairing/fault/busy)"]
        BTN["Pair button P23<br/>(INPUT_PULLUP, active LOW)"]
    end

    subgraph ESP["ESP32-WROOM-32 firmware (Arduino / PlatformIO)"]
        LOOP["loopTask (core 1)<br/>state machines, sensors,<br/>HTTP handlers, serial"]
        CLOUD["supabaseTask (core 0)<br/>TLS + REST sync"]
        NVS["NVS: coopcmd journal<br/>coopauth token<br/>coopsched schedules"]
        LOOP <-->|FreeRTOS queues| CLOUD
        LOOP --- NVS
    end

    subgraph LAN["Local network (Wi-Fi STA)"]
        HTTP["HTTP :80<br/>/health /telemetry /v1/*"]
        UDP["UDP :42109 discovery<br/>+ mDNS coopcontrol.local"]
    end

    subgraph SB["Supabase (Postgres + Auth + Realtime)"]
        REST["PostgREST /rest/v1"]
        AUTH["Supabase Auth"]
        RT["Realtime streams"]
        DB[("devices, device_state,<br/>commands, schedules,<br/>alerts, users")]
        REST --- DB
        RT --- DB
        RPC["RPCs:<br/>sync_device_endpoint<br/>claim_paired_device<br/>unpair_device"]
        REST --- RPC
    end

    subgraph APP["Flutter app (CoopControl)"]
        UI["Riverpod UI<br/>Home / Schedules / Alerts"]
        DISC["DeviceDiscoveryService<br/>UDP probe + pairable scan + cloud fallback"]
        PAIR["DevicePairingController<br/>scan → /v1/pair → claim RPC"]
        POLL["Esp32TelemetryRepository<br/>1 s poll /telemetry"]
        CMD["LocalFirstCommandRepository<br/>POST /v1/commands"]
        SCH["FeedScheduleController<br/>SharedPreferences + PUT /v1/schedules"]
        SBREPO["Supabase repositories<br/>Realtime + inserts"]
        UI --> POLL & CMD & SCH & SBREPO & PAIR
        DISC --> POLL
    end

    HX & US & F1 & F2 --> LOOP
    LOOP --> PUMP & AUG & LED
    LOOP --> HTTP
    LOOP --> UDP
    CLOUD <-->|"HTTPS REST (apikey header only)"| REST
    APP <-->|"HTTP JSON + X-Device-Token"| HTTP
    APP -->|"POST /v1/pair (pairing window)"| HTTP
    APP -->|"claim/unpair RPC (authenticated)"| REST
    APP <-->|"UDP broadcast 255.255.255.255:42109"| UDP
    APP <-->|"supabase_flutter SDK (JWT)"| AUTH & RT
    APP <-->|"PostgREST"| REST
```

---

## 2. Repository Layout & Tech Stack

```
automated-poultry-feed-water-system/
├── firmware/esp32/            # PlatformIO project (ESP32 Arduino firmware)
│   ├── platformio.ini         # env:esp32dev, espressif32, arduino
│   ├── partitions_coop.csv    # custom partition table (OTA + journal NVS)
│   ├── include/config/        # board_pins.h, system_config.h
│   ├── include/secrets.h      # git-ignored credentials (see secrets.example.h)
│   ├── src/main.cpp           # ~3.2k lines: all firmware logic
│   ├── src/nvs_guard.{h,cpp}  # linker-wrapped NVS erase guard
│   └── test/                  # host-side nvs_guard_predicate unit test
├── coopcontrol/               # Flutter app (Android/iOS/Web/Windows/Linux/macOS)
│   ├── pubspec.yaml           # flutter_riverpod, go_router, supabase_flutter, ...
│   ├── lib/                   # app/, core/, data/, features/
│   ├── assets/config/         # secrets.json (git-ignored runtime config)
│   └── test/                  # flutter_test unit/widget tests
├── supabase/migrations/       # 001_init … 005_device_pairing_binding (SQL)
├── protocol/                  # CCREQ1/CCACK1 host-only command protocol
│   ├── cpp/coop_protocol.hpp  # C++17 header-only impl + host tests
│   ├── test-vectors/golden_vectors.json
│   └── README.md
├── docs/                      # investigation reports (see §6)
├── spec.md                    # original academic project specification
└── .env(.example)             # SUPABASE_URL / SUPABASE_ANON_KEY (root)
```

### Verified frameworks, SDKs, libraries

| Layer | Technology | Source |
|---|---|---|
| Firmware | PlatformIO `espressif32`, board `esp32dev`, Arduino framework (ESP-IDF/FreeRTOS underneath) | `firmware/esp32/platformio.ini` |
| Firmware libs | `bogde/HX711@^0.7.5`, `bblanchon/ArduinoJson@^7.2.0`; Arduino core WiFi, HTTPClient, WebServer, ESPmDNS, Preferences, WiFiClientSecure | `platformio.ini`, `.pio` build tree |
| App | Flutter/Dart `sdk: ^3.13.5`; `flutter_riverpod ^2.6.1`, `go_router ^14.6.2`, `supabase_flutter ^2.8.2`, `flutter_local_notifications ^18.0.1`, `google_fonts ^6.2.1`, `intl ^0.20.1`, `http ^1.6.0`, `shared_preferences ^2.5.6`, `crypto ^3.0.8` | `coopcontrol/pubspec.yaml` |
| Backend | Supabase (Postgres, PostgREST, Auth, Realtime) — schema in SQL migrations only; no Edge Functions | `supabase/migrations/*.sql` |
| Protocol | C++17 header-only (`protocol/cpp/coop_protocol.hpp`) + Dart (`lib/core/protocol/coop_protocol.dart`), SHA-256 via `package:crypto` / `sha256.hpp` | `protocol/` |

---

## 3. Firmware Architecture & Hardware Interface

### Target hardware & build config

- **Board:** HiLetgo ESP-32S V1.1 (ESP32-WROOM-32, classic ESP32, 38-pin).
- **Framework:** Arduino on ESP-IDF via PlatformIO `esp32dev`.
- **Partition table:** `partitions_coop.csv` — dual OTA app slots plus a
  dedicated NVS partition for the command journal:

  | Name | Type/SubType | Offset | Size |
  |---|---|---|---|
  | nvs | data/nvs | 0x9000 | 0x5000 |
  | otadata | data/ota | 0xE000 | 0x2000 |
  | app0/app1 | app/ota_0, ota_1 | 0x10000 / 0x1F0000 | 0x1E0000 each |
  | nvs_keys | data/nvs_keys | 0x3D0000 | 0x1000 |
  | journal | data/nvs | 0x3D1000 | 0x1F000 |
  | coredump | data/coredump | 0x3F0000 | 0x10000 |

- **Linker wraps:** `-Wl,--wrap=nvs_flash_init -Wl,--wrap=esp_partition_erase_range`
  route both calls through `src/nvs_guard.cpp` (see below). Also builds
  `firmware.map`; monitor/upload at 115200 baud.
- **Firmware version string:** `FIRMWARE_VERSION = "phase3-dual-float-cloud-pairing"`
  (exposed verbatim via `/health`, `/telemetry`, `/v1/status` `firmware` field
  and the UDP `coopcontrol_announce` beacon; the app treats it as an opaque
  display string).

### Hardware pinout & peripheral mapping

From `firmware/esp32/include/config/board_pins.h` (marked "do not change"):

| GPIO | Peripheral | Direction / Protocol | Role |
|---|---|---|---|
| 2 | Onboard blue LED | OUTPUT | Boot blinks (3×), solid while actuator busy, 2 Hz fault blink, 4 Hz pairing blink |
| 23 | Pairing button | INPUT_PULLUP | Momentary button to GND; active LOW, 50 ms debounce, edge-triggered — opens 30 s pairing window |
| 13 | R385 12 V water pump via HW-548 MOSFET | OUTPUT, active HIGH | Pump control (auto tray refill + manual refill) |
| 14 | SGM37 12 V feed auger via HW-548 MOSFET | OUTPUT, active HIGH | Feed dispense motor |
| 27 | HC-SR04 TRIG | OUTPUT | Ultrasonic trigger (10 µs pulse) |
| 26 | HC-SR04 ECHO | INPUT (1k/2k divider) | Echo timing via `pulseIn()` |
| 25 | Reservoir float switch | INPUT_PULLUP | Main reservoir; LOW (debounced) = empty → pump lockout |
| 19 | Water tray float switch | INPUT_PULLUP | Water tray; LOW (debounced) = low → auto-refill trigger |
| 16 | HX711 DT | DATA (bit-banged) | Feed-bowl load cell data |
| 4 | HX711 SCK | CLOCK (bit-banged) | Load-cell clock |
| UART0 | USB-serial | 115200 baud | Serial bench interface + logs |

Float polarity: `FLOAT_ACTIVE_STATE = LOW` — HIGH = water available,
LOW = no water; 1500 ms debounced.

### Key tunables (`include/config/system_config.h`)

| Constant | Value | Purpose |
|---|---|---|
| `SCALE_CALIBRATION_FACTOR` | 420.0 (PLACEHOLDER) | raw counts/gram; `SCALE_CALIBRATED = false` |
| `TARGET_BOWL_GRAMS` | 50.0 (PLACEHOLDER) | dispense cutoff weight |
| `SCALE_TARE_SAMPLES` / `SCALE_READ_SAMPLES` | 5 / 1 | tare averaging / per-poll samples |
| `HOPPER_EMPTY_CM` / `HOPPER_FULL_CM` | 30.0 / 5.0 (PLACEHOLDER) | ultrasonic→percent mapping |
| `PING_TIMEOUT_US` | 30000 µs | `pulseIn` timeout (~5 m) |
| `HOPPER_SAMPLE_INTERVAL_MS` | 2000 | hopper cycle every 2 s |
| `HOPPER_PING_GAP_MS` | 40 | inter-ping spacing |
| `FLOAT_DEBOUNCE_MS` | 1500 | both float switches |
| `PUMP_TIMEOUT_MS` | 30000 | dry-run cutoff, any pump run |
| `PUMP_REFILL_DURATION_MS` | 5000 | manual refill bound |
| `FEED_TIMEOUT_MS` | 15000 | auger jam/empty-hopper cutoff |
| `STATUS_TABLE_INTERVAL_MS` / `LOG_REMIND_INTERVAL_MS` / `DIAGNOSTICS_PRINT_INTERVAL_MS` | 60000 / 60000 / 10000 | status-table cadence / failure-reminder cadence / DEBUG heartbeat |
| `LED_FAULT_TOGGLE_MS` / `LED_BLINK_MS` | 250 / 150 | fault blink / boot blink |
| `WIFI_CONNECT_TIMEOUT_MS` | 10000 | setup() Wi-Fi wait cap |
| `SUPABASE_SYNC_INTERVAL_MS` | 2500 | cloud tick cadence |
| `HTTP_SERVER_PORT` | 80 | local REST server |
| `UDP_DISCOVERY_PORT` | 42109 | discovery probe/beacon |
| `UDP_BEACON_INTERVAL_MS` | 5000 | announce beacon period |
| `PAIRING_WINDOW_MS` | 30000 | pairing window after button/serial trigger |
| `PAIR_BUTTON_DEBOUNCE_MS` | 50 | pairing-button debounce |
| `LED_PAIRING_TOGGLE_MS` | 125 | 4 Hz pairing-window blink |
| `TELEMETRY_SNAPSHOT_INTERVAL_MS` | 100 | loop→cloud telemetry handoff |
| `COMMAND_QUEUE_LENGTH` / `ESTOP_QUEUE_LENGTH` | 8 / 2 | FreeRTOS queues |
| `JOURNAL_MAX_ENTRIES` / `JOURNAL_ESTOP_RESERVED` | 16 / 4 | NVS command journal |
| `RESULT_QUEUE_LENGTH` | 20 | results + acks |
| `CLOUD_TASK_STACK_BYTES` / `PRIORITY` / `CORE` | 12288 / 1 / 0 | pinned to Wi-Fi core |
| `COMMAND_RESULT_TIMEOUT_MS` | 3000 | cloud waits for dispatcher result |
| `MAX_FEED_SCHEDULES` | 8 | onboard schedules |
| `SCHEDULE_MIN/MAX_PORTION_G` | 10.0 / 1000.0 | schedule portion bounds |
| `BARE_BOARD_CLOUD_TEST` | 1 | extra boot diagnostics (see §6) |

### Boot sequence (`setup()`)

1. Zero `localCmdCache`; register Wi-Fi event handlers
   (`ARDUINO_EVENT_WIFI_STA_DISCONNECTED`, `ARDUINO_EVENT_WIFI_STA_GOT_IP`).
2. **First hardware writes:** `PIN_AUGER`/`PIN_PUMP` → OUTPUT LOW (boot
   safety, before any peripheral init).
3. LED → OUTPUT LOW; both floats → `INPUT_PULLUP`; TRIG → OUTPUT LOW;
   ECHO → INPUT; pair button P23 → `INPUT_PULLUP`.
4. `Serial.begin(115200)`, 300 ms settle, banner, 3× boot LED blink.
5. `initLocalAuthToken()`: NVS `coopauth`/`token` → else compile-time
   `LOCAL_API_TOKEN` (if not the placeholder) → else random 32-hex token;
   persisted back to NVS. Sets `deviceEndpointSyncPending`.
6. `loadFeedSchedules()` from NVS namespace `coopsched`.
7. HX711 `scale.begin(16, 4)`, `set_scale(420)`, 200 ms settle, 1 s
   `wait_ready_timeout`, `tare(5)`.
8. Seed both `DebouncedInput`s from current pin levels.
9. Wi-Fi STA: `persistent(false)`, sleep off, `WIFI_POWER_15dBm`, min
   security WPA2, auto-reconnect, PMF disabled via `esp_wifi_set_config`,
   `WiFi.begin(WIFI_SSID, WIFI_PASSWORD)`, up to 10 s blocking wait.
10. On connect: `wifiConnected=true`, mDNS `coopcontrol.local` +
    `_http._tcp` with `device_id` TXT.
11. `configTime(8*3600, 0, "pool.ntp.org","time.nist.gov","time.google.com")`
    — Philippine time (UTC+8).
12. Create FreeRTOS queues (command, estop, result, ack, telemetry);
    `loadCommandJournal()` (NVS `coopcmd`); spawn `supabaseTask` pinned to
    core 0 (12 KB stack, priority 1).
13. Register HTTP routes (below), collect `X-Device-Token` header,
    `httpServer.begin()`.
14. `BARE_BOARD_CLOUD_TEST` block (only when enabled): prints a masked
    Wi-Fi/Supabase banner (DEVICE_ID first-4, project ref first4...last3) and
    issues one test `PATCH device_state {"scale_ok":true}` + `GET commands`.

### Execution loop (`loop()`)

Runs every pass, in order: `updatePairingButton` (debounced P23 press →
`openPairingWindow("button")`) → pairing-window expiry check → Wi-Fi state
tracking +
20 s reconnect retry → GOT_IP handling (mDNS restart, UDP bind, beacon) →
`handleUdpDiscovery` → `handleSerialCommands` → `processCommandQueue`
(estop queue → estop overflow → ack queue → command queue) →
`updateWaterStateMachine` → `updateFeedStateMachine` →
`updateFeedScheduler` (1 Hz, NTP-gated) → `updateHopperMonitor` →
`updateStatusLed` → `printStatusLine` → `printDiagnostics` →
100 ms telemetry snapshot `xQueueOverwrite` → `httpServer.handleClient()`.
All cloud I/O lives on `supabaseTask` — never in `loop()`.

### Control logic, calibration & failsafes

**Debouncer** (`DebouncedInput`): leaky-bucket time integrator — away-time
accumulates toward `debounceMs` (1500 ms), noise only nudge the accumulator;
returning to stable leaks it down. EMI spikes cannot starve a real
transition.

**Water state machine** (`WaterState`):

```
IDLE ──(P19 tray low AND P25 has water AND !estop)──▶ AUTO_REFILLING
AUTO_REFILLING ──(P19 full | P25 empty | 30 s)──▶ IDLE / LOCKOUT / FAULT
IDLE ──(manual 'w'/refill_water)──▶ REFILLING (5 s bound, same guards)
any pumping ──(P25 empty)──▶ TANK_EMPTY_LOCKOUT ──(water returns)──▶ IDLE
PUMP_TIMEOUT_FAULT: latched until serial 'r'
```

`requestWaterRefill()` rejects on: estop, reservoir-empty lockout,
pump-timeout fault, refill already running, or tray already full.

**Feed state machine** (`FeedState`): `FEED_IDLE` → (`feedRequested`)
→ `FEED_DISPENSING` (auger ON until `bowlGrams >= TARGET_BOWL_GRAMS` with a
fresh scale sample, or 15 s → `FEED_TIMEOUT_FAULT` latched until 'r').
`requestFeed()` rejects while dispensing or fault-latched.

**Hopper monitor** (`HopperPhase`): staggered non-blocking state machine —
3 pings per 2 s cycle with 40 ms gaps; average of valid samples → cm and
percent (clamped 0–100). Timeouts reported via rate-limited warnings.

**Emergency stop** (`emergencyStop()`): forces both actuator GPIOs LOW,
clears `feedRequested`, latches `feedState=FEED_TIMEOUT_FAULT`,
`waterState=PUMP_TIMEOUT_FAULT`, `estopLatched=true` — deliberately does
NOT return to IDLE so the water machine cannot auto-restart the pump.
Cleared only by `resetFaults()` (serial 'r' or `reset_faults` command).

**LED:** priority **fault (2 Hz, 250 ms) > pairing (4 Hz, 125 ms) > busy
solid HIGH > idle LOW**; LED state resets cleanly when leaving fault or
pairing mode; 3× 150 ms blink at boot.

**Non-volatile storage (Preferences/NVS):**

| Namespace | Contents |
|---|---|
| `coopcmd` | `journal` blob — 16 `JournalEntry` records (~107 B each) |
| `coopauth` | `token` — 32-hex local API token |
| `coopsched` | `count` + `sched` blob — up to 8 `FeedSchedule` records |

**Command journal** (`JournalState`): `EXECUTING` (durable before any
actuation; crash → `OUTCOME_UNCERTAIN` on reboot — outcome reported as
failure, never re-executed) → `RESULT_PENDING_ACK` → `ACKNOWLEDGED`
(evictable). Ordinary commands limited to slots 0–11; slots 12–15 reserved
for `emergency_stop`. Full-journal estop still executes with an honest
"not durably recorded" result; ordinary commands are rejected.
`journal_sync` control messages reconcile unacked results on the first
connected tick and every ~150 s.

**NVS guard** (`nvs_guard.cpp`): linker wraps block the Arduino core's
automatic whole-partition erase of the default `nvs` partition when
`nvs_flash_init()` fails with `ESP_ERR_NVS_NO_FREE_PAGES` or
`ESP_ERR_NVS_NEW_VERSION_FOUND`; page-level maintenance erases pass
through. No runtime bypass — recovery needs reflash/out-of-band procedure.
When the guard trips, journal and schedule storage fail closed (disabled,
untouched) while hardware control continues.

### Firmware connectivity & payloads

**Wi-Fi:** STA mode, WPA2 min, 15 dBm TX, sleep off, `WiFi.persistent(false)`,
PMF disabled, auto-reconnect + 20 s retry in `loop()`. NTP via `configTime`
UTC+8 on connect.

**mDNS:** `MDNS.begin("coopcontrol")`, `_http._tcp` port 80, TXT
`device_id=<DEVICE_ID>` → `http://coopcontrol.local`.

**UDP discovery (port 42109):** listens for payloads containing
`COOPCONTROL_DISCOVER` or `"discover"`, replies unicast with a
`coopcontrol_announce` JSON; broadcasts the same beacon every 5 s:

```json
{"type":"coopcontrol_announce","device_id":"<uuid>","ip":"<ipv4>","port":80,"firmware":"phase3-dual-float-cloud-pairing","pairing_open":true|false}
```

**Local HTTP API** (Arduino `WebServer`, all JSON `api_version:"v1"`):

| Route | Auth | Behavior |
|---|---|---|
| `GET /health` | none | `{api_version, device_id, uptime_s, firmware, auth_required, wifi, rssi, time_synced, pairing_open}` |
| `GET /telemetry` | `X-Device-Token` | Full snapshot: `wifi{}`, `scale{ready,raw_counts,calibrated,fresh,valid,sample_age_ms,weight_g}`, `hopper{distance_cm,percent,valid_pings,valid,fresh,cycle_age_ms}`, `reservoir{pin,raw,debounced,state}`, `tray{...}`, flat `tray_water_available/tray_float_raw/tray_float_debounced/water_mode`, `pump{output,firmware_state,mode,lockout,fault}`, `auger{output,firmware_state,fault}`, `safety{estop,faults[]}`; nulls (not fabricated values) for invalid sensors |
| `GET /v1/status` | none | Coarse status: `feed_state`, `water_state`, `estop`, `schedule_count`, `last_feed_trigger`, `time_synced` |
| `GET /v1/schedules` | none | `{schedules:[{id,label,hour,minute,days_mask,portion_grams,enabled}], schedule_count, time_synced, current_time, weekday}` |
| `PUT /v1/schedules` | token | Replace whole list (≤8); validates every field, atomic NVS write; returns same payload as GET |
| `POST /v1/commands` | token | Body `{"id":"<≤39 chars>","type":"<cmd>"}` → 200 `{state:"executed"|"rejected", executed, reason, id, type[, duplicate]}` or 202 `{state:"accepted", reason:"queued"}`; dedups via 16-entry `localCmdCache`; 400/413/422/503 errors |
| `GET /v1/commands?id=<id>` | token | Replay cached outcome; 404 `{error:"unknown_or_rebooted", state:"uncertain"}` |
| `POST /v1/pair` | none (pairing window only) | Always generates a fresh 32-hex token via `generateLocalTokenHex()` (caller-supplied tokens ignored), persists to NVS `coopauth`, closes the window immediately, sets `deviceEndpointSyncPending`; returns `{api_version:"v1", paired:true, device_id, token}`; closed → 403 `pairing_closed` |

Supported command types (local + cloud): `feed_now`, `refill_water`,
`emergency_stop`, `reset_faults`, `tare_scale`.

**Auth:** `X-Device-Token` header compared constant-time (XOR fold) against
`activeLocalToken`; empty token → endpoints unauthenticated (warns once).
`POST /v1/pair` is reachable only for 30 s after a physical P23 button
press (`openPairingWindow("button")`) or Serial `p`
(`openPairingWindow("serial")`); the window closes immediately on the first
successful pair so a second device cannot hijack the session.

**Serial bench commands (115200):** `f` feed, `w` manual refill, `t` tare,
`r` reset faults, `s` E-stop, `d` status table, `p` open pairing window
(equivalent to the P23 button), `v` cycle log verbosity
(ERROR→WARN→INFO→DEBUG), `?`/`h` help.

**Supabase REST (cloud task, HTTPS, `apikey` header only — no JWT):**

- `PATCH https://<project>.supabase.co/rest/v1/device_state?device_id=eq.<DEVICE_ID>`
  every 2.5 s with telemetry fields: `feed_weight_g, hopper_cm,
  hopper_percent, scale_ok, reservoir_dry, hopper_status, reservoir_status,
  trough_low, trough_status, tray_water_available, tray_float_raw,
  tray_float_debounced, water_mode, system_state, last_seen`.
- `GET /rest/v1/commands?select=*&device_id=eq.<id>&status=eq.pending&order=created_at.asc`
  — each row dispatched to `loopTask` via `commandQueue`/`estopQueue`,
  result awaited ≤3 s, then `PATCH /rest/v1/commands?id=eq.<cmdId>` with
  `{status:"done"|"failed", reason}` + `Prefer: return=representation`;
  the returned row is verified (id + status match, else authoritative GET).
- `POST /rest/v1/rpc/sync_device_endpoint` `{p_device_id, p_local_api_token,
  p_last_local_ip, p_last_local_port}` on boot/GOT_IP/pairing.
- Journal reconciliation: `journal_sync` control messages →
  `reportStoredResult()` per unacked entry (pre-check status, PATCH,
  verify, ack).

All TLS uses `WiFiClientSecure` with `client.setInsecure()` (no cert pinning).
HTTP timeout 5 s (10 s for boot test calls).

---

## 4. Software Architecture (Backend, Database & Client Applications)

### Backend & database layer

There is no custom backend server — Supabase is the entire cloud layer:
Postgres + PostgREST (`/rest/v1`), Supabase Auth, and Realtime. Schema is
defined by five idempotent SQL migrations under `supabase/migrations/`
(`005_device_pairing_binding.sql` adds pairing/binding RPCs and removes the
hardcoded prototype seed row).

**Tables** (`001_init.sql` unless noted):

| Table | Key columns | Notes |
|---|---|---|
| `devices` | `id` UUID PK, `device_key` UNIQUE, `user_id`→auth.users, `name`, timestamps; `local_api_token`, `last_local_ip`, `last_local_port` (003) | Seed row deleted by 005; rows self-register via `sync_device_endpoint` with `user_id=NULL` until claimed |
| `device_state` | `device_id`→devices, `feed_weight_g`, `hopper_cm/percent`, `scale_ok`, `trough_low/status` (repurposed for tray), `reservoir_dry/status`, `hopper_status`, `system_state`, `last_seen`; `tray_water_available`, `tray_float_raw`, `tray_float_debounced`, `water_mode` (004) | Latest-state-per-device row, PATCHed by firmware |
| `schedules` | `device_id`, `time` "HH:MM", `target_weight_g` 50–1000, `enabled` | **Legacy cloud schedules — see §6; onboard NVS schedules superseded them in the UI** |
| `commands` | `device_id`, `type` CHECK in (`feed_now`,`refill_water`,`emergency_stop`,`reset_faults`,`tare_scale`), `status` CHECK in (`pending`,`accepted`,`rejected`,`done`,`failed`), `reason`, timestamps | Inserted by app, polled+PATCHed by firmware |
| `alerts` | `device_id`, `type` CHECK (10 enum values), `message`, `severity` (`info`/`warning`/`critical`), `read`, `created_at` | **No producer found — see §6** |
| `users` (public) | `id`→auth.users, `email`, `full_name`, `phone` | Auto-created by `handle_new_user()` trigger on `auth.users` insert (002) |

**Constraints/triggers:** CHECK constraints on enum-like columns;
`update_updated_at_column()` trigger on `devices`, `device_state`,
`schedules`, `commands`; `on_auth_user_created` trigger on `auth.users`.
Indexes on all FK/status/time columns.

**RLS:** enabled on every table. App-user policies scope rows to
`devices.user_id = auth.uid()` — devices: view/insert plus
`"Users can update own devices"` enforced with `USING` **and**
`WITH CHECK` on `auth.uid() = user_id` (005 dropped the old
"claim unclaimed devices" UPDATE policy, so direct PostgREST `UPDATE`
cannot claim or reassign ownership; binding goes through the RPCs below). Device-user policies (never matched in
practice — firmware has no JWT) key on
`auth.jwt()->>'device_id' = device_id::text` for `device_state`,
`schedules`, `commands`, `alerts`.

**RPCs** (all `SECURITY DEFINER`, `SET search_path = public`):

- `sync_device_endpoint(uuid,text,text,int)` — validates UUID + 32-hex
  token; `INSERT … ON CONFLICT (id) DO UPDATE` writes
  `local_api_token`/`last_local_ip`/`last_local_port` but **never**
  `user_id` (self-registration without ownership mutation). Granted to
  `anon` + `authenticated` — the firmware's anon-only cloud path.
- `claim_paired_device(uuid,text,text,int,text)` — proof-of-proximity
  binding: requires `auth.uid()` (else `42501`) and a valid 32-hex
  `p_local_api_token` (else `22023`); upserts `devices` with
  `user_id = auth.uid()` (also supports re-pair ownership transfer),
  seeds a baseline `device_state` row, returns the owned row. Granted to
  `authenticated` only.
- `unpair_device(uuid)` — owner-only; nulls `user_id` and
  `local_api_token`; returns `FOUND`. Granted to `authenticated` only.

`anon` has **no** table `GRANT`s on
`devices`/`device_state`/`commands`/`schedules`/`alerts` in the migrations;
`authenticated` gets `SELECT,UPDATE` on `devices` (003) and
`SELECT,INSERT,UPDATE` on `users` (002) only.

**Realtime:** the app subscribes via `supabase_flutter` `.stream()` on
`device_state` (limit 1), `commands` (limit 10), `schedules`, `alerts`.

### Client application (`coopcontrol/` — Flutter)

**Routes** (`app/router/app_router.dart`, go_router + bottom-nav shell):

| Path | Screen | Access |
|---|---|---|
| `/auth` | `AuthScreen` — Supabase email/password sign-in | initial; redirected when session exists |
| `/register` | `RegisterScreen` — `auth.signUp` + `users` upsert | signed-out |
| `/home` | `HomeScreen` — dashboard, command buttons, unpaired gate, pairing sheet, ESP32 settings dialog | session (or mock mode) |
| `/schedules` | `SchedulesScreen` — onboard ESP32 feed schedules | session |
| `/schedule` | legacy → redirects to `/schedules` | — |
| `/alerts` | `AlertsScreen` — Supabase/mock alert list | session |

Auth redirect: with Supabase initialized, a persisted session forces
`/home`; signed-out users are pinned to auth pages. Mock mode (no keys)
skips gating.

**State management:** Riverpod `Provider`/`StateNotifierProvider`/
`StreamProvider` throughout; repositories behind abstract interfaces
(`CommandRepository`, `DeviceStateRepository`, `ScheduleRepository`,
`AlertRepository`) with `supabase/` and `mock/` implementations selected
by whether Supabase keys exist.

**Key providers/controllers** (`features/home/dashboard_controller.dart`):

- `pairedDeviceIdProvider` — reactive bound device id
  (`SupabaseClient.deviceIdNotifier` / `esp32SettingsProvider`); `null`
  while unpaired. When null (Supabase mode): `deviceStateProvider` emits
  `DeviceState.offline()` without querying with an empty UUID,
  `localTelemetryProvider` stays inactive, `esp32ClientProvider` returns
  null, `DeviceDiscoveryController` skips auto-scan, and `HomeScreen`
  renders the "No Coop Controller Paired" gate instead of dashboard
  controls.
- `esp32SettingsProvider` — persisted host/port/token/autoDiscovery +
  cloud fallback host/port **plus** `pairedDeviceId`/`pairedDeviceName`
  (`SharedPreferences` keys `esp32_*`; `--dart-define
  ESP32_HOST/ESP32_PORT` fallbacks only — no `DEVICE_ID`/
  `LOCAL_API_TOKEN` dart-define or secrets.json binding; default host `''`
  unless `ESP32_HOST` is set). `savePairedDevice(...)` persists the bound
  identity + credentials and calls `SupabaseClient.setDeviceId`;
  `clearPairing()` wipes pairing fields and clears the device id.
- `esp32ClientProvider` — builds `Esp32Client` from settings; expected
  `device_id` from the runtime `pairedDeviceId` (never a compile-time id).
- `localTelemetryProvider` (`LocalTelemetryController`) — owns
  `Esp32TelemetryRepository` lifecycle (poll only while dashboard visible
  AND app foregrounded).
- `deviceStateProvider` — Supabase Realtime `device_state` stream
  (secondary/cloud source).
- `dashboardStateProvider` — resolves display state: fresh local
  (`<5 s`) > cloud > stale local > `DeviceState.offline()`.
- `deviceDiscoveryControllerProvider` — auto-scan on start (only while
  paired), on device unavailable (15 s cooldown), and manual "Scan Now";
  persists verified endpoint. On session start it reconciles the owned
  Supabase row via `SupabaseDeviceRepository.fetchOwnedDevice()` — saves
  pairing if a row exists, clears stale local pairing if the account owns
  nothing (e.g. ownership transferred).
- `devicePairingControllerProvider` (`DevicePairingController`) — state
  machine `idle → scanning → selectingDevice → pairingLocal →
  bindingCloud → success | error`; orchestrates
  `discoverPairableDevices()` → `Esp32Client.pairDevice()` (`POST
  /v1/pair`) → `SupabaseDeviceRepository.claimPairedDevice()` →
  `esp32Settings.savePairedDevice()` → activates local telemetry +
  discovery. Launched from the unpaired gate and Settings "Re-pair
  Controller"; `_Esp32SettingsDialog` also offers "Unpair Controller"
  (confirm → `unpairDevice` RPC + `clearPairing()` + telemetry off).
- `feedScheduleControllerProvider` (`FeedScheduleController`) — local
  schedule list + `FeedScheduleSyncStatus`
  (`synced`/`pendingLanSync`/`syncing`/`error`) + ESP32 clock context;
  push/pull on LOCAL LIVE edges.

**Networking layer** (`core/networking/`):

- `Esp32Client` — `package:http` wrapper; 1.5 s telemetry/health timeout,
  4 s schedule/command/pair timeouts; `X-Device-Token` header; strict
  `device_id` verification on every response (expected id must match —
  empty/mismatched ids rejected); `pairDevice()` POSTs `/v1/pair` (empty
  JSON body, 4 s timeout), maps HTTP 403 `pairing_closed` to a
  "pairing window closed" error, validates `paired==true` + non-empty
  `device_id` + 32-hex token; maps POST failures/timeouts/5xx to
  `uncertain` + `GET /v1/commands?id=` reconciliation.
- `DeviceDiscoveryService` — UDP broadcast probe
  `COOPCONTROL_DISCOVER` → `255.255.255.255:42109` via `RawDatagramSocket`
  (ephemeral port, `broadcastEnabled`), parses `coopcontrol_announce`
  beacons, verifies candidates via `GET /health` (1.5 s); `pairing_open`
  is parsed from both `/health` and announce payloads. `discover()`
  returns `null` immediately when no expected `device_id` is set (never
  auto-connects to an unbound controller) and requires an exact
  `device_id` match otherwise. `discoverPairableDevices()` broadcasts the
  probe, prioritizes `pairing_open` beacons, and returns every verified
  endpoint with `pairingOpen == true` and a non-empty `device_id` (no
  expected-id filter). Tertiary candidate = `devices.last_local_ip`
  synced from Supabase; 4 s scan window. (mDNS is advertised by the ESP32
  but the app relies on UDP + cloud fallback — no explicit mDNS browse
  code in the app.)
- `Esp32Settings` — see above.

**Repositories** (`data/repositories/`):

- `LocalFirstCommandRepository` — if local Wi-Fi reachable (fresh local
  telemetry <5 s or `/health` OK), `POST /v1/commands` with a
  `Random.secure()` UUIDv4 id; on transport failure returns
  `CommandStatus.uncertain`; otherwise delegates to cloud/mock fallback.
- `SupabaseCommandRepository` — `INSERT commands {device_id,type,status:
  pending}` then Realtime `.stream()` (limit 10).
- `SupabaseDeviceStateRepository` — Realtime stream on `device_state`
  (latest row) + `getCurrentState()`.
- `SupabaseScheduleRepository` / `SupabaseAlertRepository` — CRUD/streams
  for the legacy `schedules` table and `alerts`.
- `SupabaseDeviceRepository` — `OwnedDeviceRecord` (id/name/token/ip/
  port); `fetchOwnedDevice()` queries `devices` where `user_id =
  auth.uid()` (latest `updated_at`, `maybeSingle` → `null` when the
  account owns nothing); `claimPairedDevice()` wraps the
  `claim_paired_device` RPC (device id + 32-hex token + last-known
  ip/port + optional name); `unpairDevice()` wraps `unpair_device`.
  `SyncedDeviceCredentials` remains as a typedef of
  `OwnedDeviceRecord`.
- `FeedScheduleRepository` — `SharedPreferences` JSON list
  (`feed_schedules_v1`) + `feed_schedules_pending_sync` flag; cleared
  only after confirmed `PUT /v1/schedules`.
- `Esp32TelemetryRepository` — 1 s `GET /telemetry` poll, 30 s health
  check, 1.5 s timeout, `maxConsecutiveFailures=2` → `onUnavailable`
  (triggers re-discovery) / `onRecovered`.

**Models:** `DeviceState` unifies local `Esp32Telemetry` DTO and cloud
`device_state` rows (`TelemetrySource.local|cloud|none`); exposes
`canFeed`/`canRefillWater` UI hints, `safetyInterlocks`
(emergencyStop, reservoirEmptyLockout), `isLiveLocal`, `cloudAge`.
`FeedSchedule` mirrors the firmware struct exactly (`id,label,hour,
minute,days_mask,portion_grams,enabled`; bit0=Sun..bit6=Sat; Philippine
local time). `DeviceCommand`/`AppAlert`/`Schedule` map the Supabase rows.

**Notifications:** `NotificationService` (flutter_local_notifications)
fires a local notification for each unread non-`info` alert arriving on
the alerts stream (deduped by alert id); wired in `alertsProvider`.

**Config:** `--dart-define SUPABASE_URL / SUPABASE_ANON_KEY / ESP32_HOST
/ ESP32_PORT`, else bundled `assets/config/secrets.json`
(`SUPABASE_URL`, `SUPABASE_ANON_KEY` only — `DEVICE_ID`/
`LOCAL_API_TOKEN` were removed; device binding is runtime-only via
SharedPreferences/Supabase, git-ignored). Root `.env` holds the same two
Supabase vars. `SupabaseClient.deviceId` is a runtime
`ValueNotifier` — starts `null`, restored from `SharedPreferences` or
`fetchOwnedDevice()`, cleared on sign-out.

---

## 5. End-to-End Operational Flows

### Sensor → firmware → app (local telemetry)

HX711 (P16/P4) → `updateBowlWeight` (fresh ≤500 ms = `scaleOk`);
HC-SR04 (P27/P26) → `updateHopperMonitor` (3 pings/2 s, averaged);
floats P25/P19 → `debounceUpdate` (1500 ms leaky bucket) →
`updateWaterStateMachine`/`updateFeedStateMachine` →
`buildTelemetry()` every 100 ms → `xQueueOverwrite` → `supabaseTask`
also PATCHes it to `device_state` every 2.5 s (cloud path). Independently,
the app polls `GET /telemetry` every 1 s → `DeviceState.fromEsp32Telemetry`
→ `dashboardStateProvider` (fresh local <5 s wins over cloud).

### App command → hardware (local-first path)

`HomeScreen._sendCommand` → `commandRepositoryProvider` →
`LocalFirstCommandRepository.sendCommand`: reachability check (fresh local
state or `/health`) → `POST /v1/commands {"id":<uuid>,"type":<cmd>}` with
`X-Device-Token` → firmware `handlePostCommand` (auth → JSON validate →
`localCmdCache` dedup → `submitCommandToLoop(CMD_ORIGIN_LOCAL)`) →
`processCommandQueue` → `handleQueuedCommand` → `executeCommandType` →
`requestFeed`/`requestWaterRefill`/`emergencyStop`/`resetFaults`/`tareScale`
→ actuator GPIO → cached outcome → 200/202 response → app toast.
Unreachable → fallback `SupabaseCommandRepository` inserts a `commands`
row (`status=pending`); firmware `supabaseTask` polls pending rows every
2.5 s → `submitCommandToLoop(CMD_ORIGIN_CLOUD)` → same journaled dispatcher
→ `PATCH commands` `done`/`failed` (verified via `return=representation` +
authoritative GET) → `journalMarkAcked` via `ackQueue`.

### Command durability / at-most-once

Every cloud command with an id is journaled `EXECUTING` in NVS **before**
actuation; result stored `RESULT_PENDING_ACK`; Supabase PATCH verified →
`ACKNOWLEDGED`. Reboot mid-execution → `OUTCOME_UNCERTAIN` replayed as
failure, never re-executed. `journal_sync` batches reconcile unacked
entries; `emergency_stop` has a dedicated priority queue + overflow slot +
4 reserved journal slots and bypasses only the journaling requirement
(never the physical stop).

### Schedule flow (onboard, autonomous)

App edits list → `FeedScheduleRepository.saveSchedules` (SharedPreferences
+ pending flag) → if LOCAL LIVE, `PUT /v1/schedules` (full replace,
validated, atomic NVS write) → `markSynced` on 200. On each LOCAL LIVE
(re)connect with nothing pending, app `GET /v1/schedules` and imports the
board's list only if local storage is empty. Firmware `updateFeedScheduler`
(1 Hz, `timeIsSynced` gate) matches enabled schedules on
hour/minute/days_mask → `fireScheduledFeed` → `requestFeed` →
`FEED_DISPENSING` — all water/feed interlocks still apply; max one
scheduled feed per wall-clock minute (`lastTriggeredMinuteKey`).

### Device pairing, discovery & credential sync

**Pairing (physical trigger → zero-trust binding):** user presses the P23
button (or sends Serial `p`) → `openPairingWindow(source)` sets
`pairingActive` for 30 s and the LED blinks 4 Hz; `GET /health` and UDP
announces report `pairing_open:true` → app `DevicePairingController.scan()`
calls `discoverPairableDevices()` (UDP broadcast + `/health` verification,
returns only open-window endpoints) → user selects a controller →
`Esp32Client.pairDevice()` POSTs `/v1/pair` → firmware generates a **fresh**
32-hex token (caller-supplied ignored), persists it to NVS, closes the
window, flags `deviceEndpointSyncPending` → app calls
`claim_paired_device` RPC with the new token + authenticated session →
Supabase upserts `devices` (`user_id = auth.uid()`, ownership transfer on
re-pair) + seeds `device_state` → app `savePairedDevice()` persists
id/name/token/host/port, sets `SupabaseClient.deviceId`, activates local
telemetry + discovery. **Unpair:** settings dialog → confirm →
`unpair_device` RPC (nulls `user_id`/`local_api_token`) +
`clearPairing()` + telemetry off → unpaired gate returns.

**Session restore:** app start/sign-in →
`SupabaseDeviceRepository.fetchOwnedDevice()` (`devices.user_id =
auth.uid()`, latest `updated_at`) → if a row exists,
`savePairedDevice(...)`; if `null`, `clearPairing()` wipes any stale local
binding (ownership may have transferred). `signedOut` clears
`SupabaseClient.deviceId`.

**Firmware → cloud registration:** boot/pairing/GOT_IP →
`supabaseSyncDeviceEndpoint` RPC upserts `local_api_token` +
`last_local_ip/port` keyed on `devices.id` (the firmware `DEVICE_ID`
UUID) **without touching `user_id`** — a controller self-registers as
unclaimed until a user binds it.

**LAN discovery (steady state):** app broadcasts `COOPCONTROL_DISCOVER`
to UDP 42109 and/or listens for `coopcontrol_announce` beacons (every
5 s) + tries `last_local_ip` → verifies each via `GET /health` —
`discover()` requires `expectedDeviceId` (the paired id) and returns
`null` immediately when unpaired → persists verified host/port →
`esp32ClientProvider` rebuilds.

### Alert flow

`alerts` table → `SupabaseAlertRepository.alertsStream` →
`alertsProvider` → `NotificationService.notifyAlert` (local notification
for warning/critical) → `AlertsScreen` list (filter tabs, mark read,
delete). **No code path inserts alert rows** — see §6.

---

## 6. Configuration, Diagnostics & Known Gaps

### Configuration keys

| Where | Key | Purpose |
|---|---|---|
| `firmware/esp32/include/secrets.h` (git-ignored; template `secrets.example.h`) | `WIFI_SSID`, `WIFI_PASSWORD` | 2.4 GHz Wi-Fi credentials |
| same | `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `DEVICE_ID` | REST host, anon key, device UUID (must match `devices.id`) |
| same | `LOCAL_API_TOKEN` | compile-time fallback local token (placeholder → random NVS token generated) |
| `coopcontrol` `--dart-define` / `assets/config/secrets.json` | `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `ESP32_HOST`, `ESP32_PORT` | app runtime config; absent → mock repositories. `DEVICE_ID`/`LOCAL_API_TOKEN` no longer accepted — pairing is runtime-only |
| root `.env` / `.env.example` | `SUPABASE_URL`, `SUPABASE_ANON_KEY` | same Supabase values |
| `platformio.ini` | `BARE_BOARD_CLOUD_TEST` (in `system_config.h`) | boot diagnostics flag |

### Diagnostics & error handling

- **Serial (115200):** every line goes through one mutex-guarded
  `logf(LogLevel, tag, fmt, ...)` — no `Serial.print` outside it, so lines
  from `loopTask`, `supabaseTask` and the Wi-Fi event task cannot interleave.
  Fixed-width format `[TIME] [LEVEL] [TAG] message`: TIME is always 9 chars
  (`+HH:MM:SS` uptime before NTP sync, ` HH:MM:SS` UTC+8 wall clock after —
  the message column never moves), LEVEL is 5 chars, `[TAG]` is padded to 9
  chars. Levels ERROR/WARN/INFO/DEBUG, runtime-selectable with `v` (default
  INFO). `>>` after the tag marks real events (never deduplicated). A
  repeating failure logs once on change plus a "still failing" reminder at
  most every `LOG_REMIND_INTERVAL_MS` (60 s) via `DedupState` /
  `NetReportState`; sensor flapping (HX711, HC-SR04) is collapsed by
  `FlapGuard` — fault after 3 bad evals, recovery only after 5 good evals,
  one "unstable (flapping xN in 60 s)" line then suppression until 60 s
  stable. The `[DIAG]`/`[STATUS]` blocks are replaced by an 11-line ASCII
  status table (Wi-Fi, Cloud, Scale, Hopper, floats, Pump, Auger, Safety,
  Pairing) printed on `d`, once after boot, and every
  `STATUS_TABLE_INTERVAL_MS` (60 s); rows show `WAIT` until the first real
  result and `FLAP`/`flaps=N` while a guard is unstable. Rows are fixed at
  67 bytes (formatter in `include/serial_fmt.h`, host-verified by
  `test/serial_fmt_test.c`). Secrets are never printed; DEVICE_ID is masked
  to its first 4 chars and the Supabase project ref to first4...last3 in
  test mode only.
- **Firmware:** 10 s Wi-Fi connect cap then autonomous operation; 20 s
  reconnect retry; HTTP 5 s timeouts; queue-overflow drops logged;
  journal/schedule NVS failures fail closed with `[JOURNAL]`/`[SCHED]`
  FAULT lines; net failures rate-limited via `NetReportState`.
- **App:** telemetry poll tolerates 2 consecutive failures before
  `onUnavailable` → re-discovery; `uncertain` command outcomes reconcile
  via `GET /v1/commands?id=`; schedule sync has `pendingLanSync`/`error`
  states retried on next LOCAL LIVE edge; `Esp32Client` verifies
  `device_id` on every response; discovery scan capped at 4 s.

### Known gaps / incomplete features (verified in source)

1. **Cloud command/telemetry path is unauthenticated beyond the anon key.**
   Firmware sends only `apikey` — no `Authorization`/JWT anywhere
   (`grep` confirms). Migrations grant no `anon` table privileges; the
   device-JWT RLS policies can never match. `docs/investigation/
   local-first-command-architecture.md` records a live probe returning
   HTTP 401 / Postgres `42501` for `devices`, `device_state`, `commands`.
   Net effect: `supabasePushTelemetry`, `supabasePollCommands`, and
   `patchCommandStatus` currently fail; only the `sync_device_endpoint`
   RPC (granted to anon) and app-side authenticated access work.
2. **CCREQ1/CCACK1 signed-command protocol is implemented but unused.**
   `protocol/cpp/coop_protocol.hpp` + `lib/core/protocol/coop_protocol.dart`
   (+ golden-vector tests on both sides) define a canonical signed request/
   ack format with `key_id`, `grant_serial`, `sequence`, `body_sha256`,
   `request_fingerprint` — but no firmware, HTTP handler, or app code path
   references it. It is Stage-1A scaffolding awaiting integration.
3. **`alerts` table has no producer.** Neither firmware nor app inserts
   alert rows; the Alerts screen/notifications read a table nothing
   writes (mock data only when Supabase is absent).
4. **Legacy Supabase `schedules` path is unreachable.** `/schedule`
   redirects to `/schedules`; `ScheduleScreen`, `Schedule` model, and
   `SupabaseScheduleRepository` are dead code kept for the cloud table.
   Onboard NVS schedules (`/v1/schedules`) are the live mechanism; the
   `schedules` table and its app-side CRUD have no firmware consumer
   (firmware never reads cloud schedules).
5. **Placeholder calibration.** `SCALE_CALIBRATION_FACTOR=420`,
   `SCALE_CALIBRATED=false`, `TARGET_BOWL_GRAMS=50`,
   `HOPPER_EMPTY/FULL_CM=30/5` are uncalibrated defaults flagged
   PLACEHOLDER in code; `/telemetry` reports `calibrated:false` and the UI
   labels weights uncalibrated.
6. **Spec drift.** `spec.md` describes a DS3231 RTC and trough float; the
   shipped firmware uses NTP (UTC+8) and two floats (P19 tray + P25
   reservoir) with `trough_*` cloud columns repurposed for the tray.
   `FIRMWARE_VERSION` string reads `phase3-dual-float-cloud-pairing`.
7. **`BARE_BOARD_CLOUD_TEST = 0`** by default; when enabled it gates ONLY
   the extra boot test PATCH/GET output (and masks DEVICE_ID/Supabase ref
   in that output). It no longer affects logging cadence or content.
8. **Flash budget.** Firmware now builds at ~69% of the app partition
   (Flash 1,358,212 / 1,966,080 bytes, RAM 57,616 / 327,680 —
   `pio run`, post-pairing). Headroom is adequate but shrinking.
9. **Pairing requires physical access.** `POST /v1/pair` is only
   reachable during the 30 s window opened by the P23 button or Serial
   `p`; there is no remote/cloud-triggered pairing path (by design —
   proof-of-proximity). Firmware `DEVICE_ID` in `secrets.h` must be the
   controller's `devices.id` UUID; `sync_device_endpoint` self-registers
   whatever UUID it contains on first cloud sync.
10. **Security notes:** all cloud TLS uses `setInsecure()` (no certificate
    validation); local auth is a static bearer token over plain HTTP;
    `POST /v1/pair` issues a fresh token per session but requires
    physical button/serial access to open the window.
