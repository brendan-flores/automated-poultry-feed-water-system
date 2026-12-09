# Automated Poultry Feed and Water Management System with Mobile Application Monitoring
## Project Technical Specification

**Document:** `spec.md`  
**Project Type:** Hardware and Software Integration  
**Controller:** ESP32-WROOM-32  
**Mobile Application:** Cross-platform mobile application  
**Project Team:** Harlie Khurt T. Cañas, Chucky Korbin D. Ebesa, Brendan Emmanuel T. Flores  
**Academic Program:** BS Computer Engineering – 4th Year H1  
**Adviser:** Engr. Mervin John C. Tampus  

---

# 1. Project Overview

## 1.1 Description

The Automated Poultry Feed and Water Management System with Mobile Application Monitoring is an integrated hardware and software system designed to automate poultry feeding and water replenishment.

The system uses an ESP32-WROOM-32 microcontroller to manage connected sensors and actuators. It automates feed dispensing based on configured feeding schedules and target feed weights. It also monitors the feed supply inside the bulk hopper and manages water replenishment based on the water level in the drinking trough.

A cross-platform mobile application allows users to monitor the system remotely, configure feeding parameters, receive notifications, and manually trigger supported operations.

The system is designed to reduce the need for constant manual monitoring and improve the consistency of feeding and watering operations.

## 1.2 Main System Responsibilities

The project consists of two major development areas:

### A. Mobile Application

Responsible for:
- Displaying system monitoring information.
- Allowing users to configure feeding schedules.
- Allowing users to configure target feed weights.
- Displaying feed hopper availability.
- Displaying the current feed weight information.
- Displaying water-level status.
- Receiving system notifications.
- Providing manual feeding and water replenishment controls when permitted.

### B. ESP32 Firmware and Hardware

Responsible for:
- Reading connected sensor values.
- Managing scheduled feeding operations.
- Controlling the feed dispensing motor.
- Measuring dispensed feed weight.
- Detecting insufficient feed in the bulk hopper.
- Monitoring the drinking trough's water level.
- Controlling the water pump.
- Communicating system information with the mobile application.

## 1.3 General Operating Principle

The system follows this general process:

**Sense → Decide → Act → Sense Again**

1. **Sense:** Read information from sensors, including feed weight, hopper feed availability, and water level.
2. **Decide:** Determine whether a feeding or watering operation is required and whether the operation is permitted.
3. **Act:** Activate the appropriate motor or pump.
4. **Sense Again:** Monitor the result and determine whether the operation should continue or stop.

---

# 2. System Architecture

## 2.1 Main Components

| Component | Responsibility |
|---|---|
| Mobile Application | User interface, monitoring, configuration, notifications, and manual controls |
| ESP32-WROOM-32 | Main hardware controller and system decision-making |
| DS3231 RTC | Maintains time for scheduled feeding operations |
| HC-SR04 Ultrasonic Sensor | Monitors bulk feed availability |
| Load Cells | Measure feed weight |
| HX711 | Interfaces with the load cells and provides weight measurements |
| Float Switch | Detects water level in the drinking trough |
| DC Gear Motor | Drives the feed auger |
| Auger Mechanism | Transports feed from the bulk hopper to the weighing platform |
| DC Water Pump | Transfers water from the reservoir to the drinking trough |
| MOSFET Driver Modules | Control the DC motor and water pump |
| Power Supply | Supplies power to the system components |

## 2.2 Hardware and Software Relationship

The ESP32 is the central controller of the physical system.

The mobile application communicates with the ESP32 through the system's Wi-Fi/IoT communication mechanism.

The ESP32 handles physical operations locally, including sensor readings, motor control, weight measurement, and pump operation.

The mobile application handles user interaction and displays information received from the hardware system.

**Important:** The exact communication protocol, backend architecture, cloud services, and data storage approach have not yet been finalized in this specification. These must be defined before implementing the corresponding integration.

## 2.3 High-Level System Flow

1. The mobile application provides configuration and monitoring functionality.
2. The ESP32 receives or maintains the required feeding configuration.
3. The ESP32 reads the connected sensors.
4. The ESP32 determines whether an operation should occur.
5. The ESP32 controls the required actuator.
6. Sensor readings and system status are made available to the mobile application.
7. The application displays updated information and notifications.

---

# 3. Mobile Application Specification

## 3.1 Purpose

The mobile application serves as the user-facing interface for monitoring and controlling the automated poultry management system.

It must allow users to understand the current condition of the feeding and watering systems without requiring direct access to the hardware.

## 3.2 Functional Requirements

### MFR-001: System Monitoring

The application must display the available system monitoring information.

Expected information:

- Current feed weight information from the weighing platform.
- Bulk feed hopper availability.
- Drinking trough water-level status.
- General system status, where supported by the firmware.

The application must display information based on actual values or status reports received from the system.

### MFR-002: Feeding Schedule Configuration

The application must allow users to configure feeding schedules.

The configuration must include:

- Feeding time.
- Feeding schedule settings.
- Target feed weight.

The configured schedule must be used by the system to determine when automatic feeding should occur.

The exact number of schedules supported and the maximum configurable target weight remain to be finalized.

### MFR-003: Target Feed Weight Configuration

The application must allow users to specify the desired feed weight for a feeding operation.

The ESP32 must use this value as the stopping target for the weight-based dispensing process.

### MFR-004: Bulk Hopper Monitoring

The application must display the availability of feed inside the bulk hopper.

The displayed status must be based on the HC-SR04 sensor information processed by the ESP32.

When insufficient feed is detected, the application must be able to inform the user.

### MFR-005: Water-Level Monitoring

The application must display the water status of the drinking trough.

The status must reflect the information detected by the float switch and processed by the ESP32.

### MFR-006: Notifications

The application must provide notifications for relevant system conditions.

Confirmed notification requirements:

- Insufficient feed availability in the bulk hopper.
- Relevant water-system status or conditions, as finalized by the team.

The exact notification delivery mechanism and additional notification events remain to be finalized.

### MFR-007: Manual Feeding

The application must provide a manual feeding control.

The ESP32 must validate whether the requested operation is permitted before activating the feeding mechanism.

Manual feeding must not bypass hardware safety checks or the weight-based stopping condition.

### MFR-008: Manual Water Replenishment

The application must provide a manual water replenishment control when permitted by the system.

The ESP32 must retain responsibility for controlling the pump and preventing unsafe operation.

Resolved behavior (OD-017, updated for dual-float P19/P25 control):

- **P25 — Main Water Reservoir float (`PIN_FLOAT_RESERVOIR`, GPIO 25, `INPUT_PULLUP`):** safety monitor / dry-run interlock only. When it debounces to `RESERVOIR_EMPTY`, the pump is forced OFF and the system enters `WATER_TANK_EMPTY_LOCKOUT`, blocking BOTH automatic and manual pump activation until water returns.
- **P19 — Water Tray float (`PIN_FLOAT_TRAY`, GPIO 19, `INPUT_PULLUP`):** automatic refill trigger. When it debounces to `TRAY_LOW` while P25 confirms reservoir water is available and no water fault is active, the ESP32 automatically runs the R385 pump (`WATER_AUTO_REFILLING`) until P19 reports water available again.
- Both floats share the same `FLOAT_ACTIVE_STATE = LOW` polarity and the non-blocking `FLOAT_DEBOUNCE_MS` (1500 ms) leaky-bucket debounce, so ripples/pump vibration cannot chatter the MOSFET. With `INPUT_PULLUP` + hinged levers: pin `HIGH` (lever angled up by water, switch open) = water available; pin `LOW` (lever hanging straight, closed to GND) = no/low water.
- Every pump run — auto or manual — is cut OFF immediately when P19 debounces back to water-available/full, when P25 drops to empty mid-cycle (→ `WATER_TANK_EMPTY_LOCKOUT`), or when continuous runtime exceeds `PUMP_TIMEOUT_MS` (30000 ms → latched `WATER_PUMP_TIMEOUT_FAULT` until `reset_faults`/`'r'`).
- A manual refill request (`refill_water` command or the `w` bench shortcut) is rejected when the emergency stop is latched, the pump timeout fault is active, a refill (auto or manual) is already in progress, the reservoir is empty/locked out, or the water tray already reports water available. When accepted it runs a bounded `PUMP_REFILL_DURATION_MS` (5000 ms) cycle in `WATER_REFILLING`, then returns to `WATER_IDLE`.
- `emergency_stop` cuts the pump OFF immediately and latches both actuators until `reset_faults`.

## 3.3 Mobile Application Information Requirements

The following information must be represented in the application:

| Information | Source |
|---|---|
| Feed weight | Load cells and HX711 |
| Bulk hopper availability | HC-SR04 |
| Water-level status | Float switch |
| Feeding schedule | User configuration |
| Target feed weight | User configuration |
| Feeding operation status | ESP32 |
| Water replenishment status | ESP32 |
| System notifications | System-generated events |

## 3.4 Mobile Application Behavior

The application should:

1. Present monitoring information clearly.
2. Indicate when the displayed information is unavailable or outdated.
3. Provide clear feedback when a configuration or manual command is submitted.
4. Avoid presenting a requested operation as successful before receiving confirmation.
5. Display relevant system conditions and notifications.
6. Prevent invalid configuration values where applicable.

The exact screen layout, navigation structure, application framework, and user authentication requirements are not established by the current project proposal and must be documented separately when decided.

---

# 4. ESP32 Firmware Specification

## 4.1 Purpose

The ESP32-WROOM-32 is the central controller responsible for coordinating the system's sensors and actuators.

The firmware must process sensor information, execute feeding and watering operations, and communicate relevant system information to the mobile application.

## 4.2 Firmware Responsibilities

The firmware must:

- Initialize and monitor connected hardware components.
- Read sensor information.
- Process feeding schedules.
- Execute weight-based feed dispensing.
- Monitor bulk feed availability.
- Prevent feeding when insufficient bulk feed is detected.
- Monitor drinking trough water levels.
- Control water replenishment.
- Handle supported manual commands.
- Report relevant system status to the mobile application.
- Handle abnormal operating conditions safely.

## 4.3 Feeding Subsystem

### 4.3.1 Components

| Component | Specification / Purpose |
|---|---|
| ESP32-WROOM-32 | Main controller |
| DS3231 RTC | Timekeeping for scheduled feeding |
| HC-SR04 | Bulk hopper feed availability monitoring |
| Four 5 kg Load Cells | Feed weight measurement |
| HX711 | Load-cell interface |
| 12V SGM37-3530 DC Gear Motor | Auger motor |
| Auger Screw | Transports feed |
| Auger Housing/Tube | Guides feed movement |
| Bulk Feed Hopper | Stores bulk feed |
| Feed Tray / Weighing Platform | Receives and measures dispensed feed |
| MOSFET Driver Module | Controls the DC gear motor |

### 4.3.2 Automatic Feeding Workflow

1. The ESP32 obtains the current time from the DS3231 RTC.
2. The firmware checks whether a configured feeding schedule has been reached.
3. The ESP32 reads the HC-SR04 sensor to determine bulk hopper feed availability.
4. If sufficient feed is available, the firmware proceeds with the feeding operation.
5. The ESP32 activates the DC gear motor through the MOSFET driver.
6. The motor drives the auger mechanism to transport feed onto the weighing platform.
7. The ESP32 reads the load-cell measurements through the HX711.
8. The firmware compares the measured feed weight with the configured target weight.
9. When the target weight is reached, the ESP32 stops the motor.
10. The system updates the relevant feeding status.

### 4.3.3 Insufficient Feed Workflow

1. The ESP32 reads the HC-SR04 sensor.
2. The sensor information indicates insufficient feed in the bulk hopper.
3. The firmware prevents the feeding motor from operating.
4. The system records or reports the insufficient-feed condition.
5. The mobile application informs the user through the supported notification mechanism.

**Required behavior:** The motor must not be activated when the system determines that insufficient bulk feed is available.

### 4.3.4 Weight Measurement

The system uses four 5 kg load cells connected to an HX711 module.

The firmware must:

- Read the load-cell measurements.
- Process the measurements into a feed weight value.
- Compare the measured weight against the configured target.
- Stop the auger motor when the target is reached.

Load-cell calibration, measurement tolerance, filtering, and acceptable weight error must be established during testing.

### 4.3.5 Feeding Operation Conditions

The firmware must consider:

- Whether the scheduled feeding time has been reached.
- Whether sufficient feed is available in the hopper.
- Whether the current measured weight has reached the target.
- Whether a feeding operation is already active.
- Whether the operation should be stopped.

Additional protections, including motor timeouts and sensor fault handling, must be designed and validated during implementation.

## 4.4 Water Management Subsystem

### 4.4.1 Components

| Component | Specification / Purpose |
|---|---|
| ESP32-WROOM-32 | Main controller |
| Float Switch | Detects water level |
| 12V R385 DC Water Pump | Transfers water |
| Water Reservoir | Stores water |
| Drinking Trough | Receives water |
| Food-Safe Tubing | Transfers water |
| MOSFET Driver Module | Controls the water pump |

### 4.4.2 Automatic Water Replenishment Workflow

Two hinged-lever float switches on `INPUT_PULLUP` pins (other wire to GND, `FLOAT_ACTIVE_STATE = LOW` — HIGH = lever angled up / water available, LOW = lever straight / no water):

- **P25 — Main Water Reservoir** (`PIN_FLOAT_RESERVOIR`): safety monitor only. Debounced `LOW` (no water) → `RESERVOIR_EMPTY` forces the pump OFF and locks out all pump activation (`WATER_TANK_EMPTY_LOCKOUT`) until water returns (debounced `HIGH`).
- **P19 — Water Tray / Drinking Trough** (`PIN_FLOAT_TRAY`): refill trigger. Debounced `LOW` = tray low; debounced `HIGH` = tray water available / full.

Workflow:

1. The P19 float monitors the water level in the drinking trough (debounced 1500 ms).
2. When the tray reaches the lower-level condition (`TRAY_LOW`), and P25 confirms the main reservoir has water, the ESP32 activates the 12V R385 pump through the MOSFET driver (`WATER_AUTO_REFILLING`).
3. The pump transfers water from the reservoir to the drinking trough.
4. As the water level rises, P19 detects the upper-level condition and the ESP32 deactivates the pump immediately.
5. The run also terminates if P25 reports the reservoir empty mid-cycle (→ lockout) or if runtime exceeds the 30 s `PUMP_TIMEOUT_MS` safety ceiling (→ latched fault).
6. The system updates the water status (`tray_water_available`, `tray_float_raw`, `tray_float_debounced`, `water_mode` in `/telemetry` and `device_state`).

### 4.4.3 Water System Requirements

The firmware must:

- Read both float-switch states (P25 reservoir, P19 tray) with identical debounce filtering.
- Activate the pump automatically when the tray needs replenishment and the reservoir has water.
- Stop the pump when the tray reports full, when the reservoir runs dry, or at the 30 s timeout.
- Report the water-system status to the mobile application.

The exact electrical logic of the float switch, including normally open or normally closed configuration, must be verified against the selected hardware.

### 4.4.4 Manual Water Replenishment

The system must support manual water replenishment through the mobile application when permitted.

The ESP32 remains responsible for controlling the pump and respecting the water-level stopping condition.

---

# 5. Hardware Specification

## 5.1 Main Controller

**ESP32-WROOM-32, 38-pin**

Primary responsibilities:

- Sensor acquisition.
- Feeding control.
- Water replenishment control.
- Schedule processing.
- System status management.
- Wi-Fi/IoT communication.

## 5.2 Feeding Hardware

| Hardware | Quantity | Purpose |
|---|---:|---|
| 5 kg Load Cell | 4 | Weight measurement |
| HX711 | As selected | Load-cell interface |
| HC-SR04 | 1 | Bulk feed availability sensing |
| DS3231 RTC | 1 | Feeding schedule timekeeping |
| SGM37-3530 12V DC Gear Motor | 1 | Drives auger |
| Auger Screw | 1 | Feed transportation |
| Auger Housing/Tube | 1 | Guides feed |
| Bulk Feed Hopper | 1 | Feed storage |
| Feed Tray / Weighing Platform | 1 | Receives feed for weighing |
| MOSFET Driver Module | As required | Motor control |

## 5.3 Water Hardware

| Hardware | Quantity | Purpose |
|---|---:|---|
| Float Switch | As required by design | Water-level detection |
| R385 12V DC Water Pump | 1 | Water transfer |
| Water Reservoir | 1 | Water storage |
| Drinking Trough | 1 | Water collection |
| Food-Safe Tubing | As required | Water transportation |
| MOSFET Driver Module | As required | Pump control |

## 5.4 Power and Electrical Components

| Component | Specification / Purpose |
|---|---|
| Switching Power Supply | S-60-12, 12V, 5A, 60W |
| Buck Converter | 5V output |
| Rocker Switch | KCD4 illuminated ON/OFF switch |
| Fuse | Electrical protection |
| Wiring and Connectors | Electrical connections |

The final electrical wiring, current requirements, voltage compatibility, and protection ratings must be verified before operating the complete system.

---

# 6. Communication and Data Integration

## 6.1 General Requirement

The mobile application and ESP32 must exchange configuration and system information through a Wi-Fi/IoT communication mechanism.

The ESP32 is responsible for physical hardware operations. The mobile application is responsible for user interaction.

## 6.2 Information Sent from Mobile Application

The system must support the transfer of the following information:

| Information | Purpose |
|---|---|
| Feeding schedule | Configures automatic feeding time |
| Target feed weight | Sets the desired dispensing weight |
| Manual feeding command | Requests a feeding operation |
| Manual water command | Requests water replenishment |

## 6.3 Information Sent from ESP32

The system must support reporting:

| Information | Purpose |
|---|---|
| Current feed weight | Monitoring |
| Bulk hopper availability | Monitoring and low-feed notification |
| Water-level status | Monitoring |
| Feeding status | Operation monitoring |
| Water pump status | Operation monitoring |
| Relevant system conditions | Notifications and troubleshooting |

## 6.4 Unfinalized Communication Decisions

The following must be decided before implementation:

- Communication protocol.
- Whether communication is direct or uses a backend/cloud intermediary.
- Whether a database is required.
- How configuration changes are stored.
- How the ESP32 receives configuration updates.
- How telemetry is transmitted.
- How the system identifies stale or unavailable data.
- How commands are acknowledged.
- How communication interruption and reconnection are handled.
- Whether feeding schedules must continue operating without Wi-Fi.

No specific API, cloud provider, database, or protocol is assumed by this specification.

## 6.5 Local Network Auto-Discovery

The ESP32 uses a DHCP-assigned LAN address that can change when the router
reassigns leases or the device reconnects. To keep the mobile application
connected without manual reconfiguration, the system implements automatic
local discovery and fast IP re-synchronization.

### Discovery transports

| Layer | Mechanism | Purpose |
|---|---|---|
| UDP broadcast | Probe `COOPCONTROL_DISCOVER` → `255.255.255.255:42109` | Immediate on-demand discovery; works on networks that block multicast |
| UDP beacon | `coopcontrol_announce` JSON broadcast every 5 s | Passive discovery — apps that missed the probe still learn the current IP |
| mDNS / DNS-SD | `_http._tcp` service `coopcontrol.local` with `device_id` TXT record | Standard LAN discovery on platforms that support multicast |

The ESP32 replies to each probe and each beacon with a JSON announce packet:

```json
{"type":"coopcontrol_announce","device_id":"<uuid>","ip":"<lan-ip>","port":80,"firmware":"<version>"}
```

The ESP32 restarts mDNS and re-announces on every `ARDUINO_EVENT_WIFI_STA_GOT_IP`
event, so a DHCP address change is advertised within one loop iteration.

### Endpoint verification

Every discovered candidate `(ip, port)` — from UDP or mDNS — must pass
`GET /health` verification (1500 ms timeout) before the app adopts it. When a
Supabase `device_id` is configured, the `/health` response `device_id` must
match exactly; mismatched devices are rejected. `GET /health` always includes
`device_id`, `firmware`, `uptime_s`, `wifi`, `rssi`, and `time_synced`.

### Fast IP re-synchronization

- Local telemetry polling uses 1500 ms request timeouts.
- The telemetry repository declares the device unavailable after **2
  consecutive failures** (~3 s), triggering an automatic discovery scan.
- When discovery verifies a new `(ip, port)`, the app persists it immediately;
  the ESP32 client reconnects without user input.
- Users can toggle **Automatic LAN Discovery** in the ESP32 Connection dialog,
  trigger **Scan Now** manually, or switch to **Manual** mode with explicit
  host/port entry.

## 6.6 Credential & Endpoint Sync (Stage 2)

### Supabase `devices` columns

`public.devices` carries three additional columns:

| Column | Purpose |
|---|---|
| `local_api_token` | Device-scoped bearer token for local HTTP endpoints (`X-Device-Token`) |
| `last_local_ip` | Most recent LAN IP the ESP32 reported |
| `last_local_port` | Most recent LAN port (default 80) |

Access is restricted: `authenticated` users get `SELECT, UPDATE` under RLS
(own devices via `auth.uid() = user_id`, plus a claim policy letting a signed-in
user take ownership of an unclaimed row where `user_id IS NULL`). `anon` has
**no** `SELECT` on `devices`.

### Device → cloud endpoint sync

The ESP32 resolves its local API token at boot (NVS `coopauth`/`token` →
compile-time `LOCAL_API_TOKEN` if real → freshly generated 32-hex random
token) and POSTs `{p_device_id, p_local_api_token, p_last_local_ip,
p_last_local_port}` to the `sync_device_endpoint` SECURITY DEFINER RPC
(`GRANT EXECUTE` to `anon, authenticated`) on first Wi-Fi connect, on every
`GOT_IP` event, and after pairing — so `last_local_ip` tracks DHCP changes.

### Cloud-assisted LAN IP fallback

The app reads `local_api_token` / `last_local_ip` / `last_local_port` from
`devices` (claiming the row first when `user_id IS NULL`). The synced IP is
probed as a **tertiary discovery candidate** alongside UDP broadcast and mDNS,
verified by the same `GET /health` + `device_id` check. The synced token
replaces the `--dart-define` fallback in ESP32 settings.

### Offline LAN pairing (30-second window)

When the device is unreachable over both LAN and cloud paths, physical access
opens a pairing window: the Serial `p` command sets `pairingActive` for
`PAIRING_WINDOW_MS` (30 s). During the window `POST /v1/pair` accepts an
optional `{"token":"<32-hex>"}` body — or generates a fresh token — persists
it to NVS, closes the window, and queues a Supabase endpoint sync. Outside the
window the endpoint returns `403 {"error":"pairing_closed"}`.

### Runtime configuration fallback

Supabase credentials resolve in order: `--dart-define` flags → bundled
`assets/config/secrets.json` (git-ignored; template at
`secrets.example.json`) → mock mode. This lets plain `flutter run` work
without build flags. Credential sync re-runs on `signedIn`/`initialSession`
auth events so `local_api_token` and `last_local_ip` arrive immediately
after login. LAN discovery uses only UDP broadcast + the cloud fallback IP,
which works on Android Wi-Fi hotspots (no multicast dependency).

## 6.7 Onboard Feeding Schedules (`/v1/schedules`)

Feeding schedules are stored on the ESP32 in NVS (namespace `coopsched`) and
executed autonomously on the device's NTP-synced clock (UTC+8, Philippine
Time). Up to `MAX_FEED_SCHEDULES` (8) schedules are supported; each entry
contains `id` (≤36 chars), `label` (≤32 chars), `hour` (0–23), `minute`
(0–59), `days_mask` (bit 0 = Sunday … bit 6 = Saturday; `127` = every day),
`portion_grams` (10.0–1000.0), and `enabled`.

### `GET /v1/schedules` (no auth)

Returns the stored schedule list plus clock context:

```json
{"api_version":"v1","device_id":"<uuid>","schedule_count":2,
 "time_synced":true,"current_time":"07:30:00","weekday":3,
 "schedules":[{"id":"...","label":"...","hour":7,"minute":30,
               "days_mask":127,"portion_grams":50.0,"enabled":true}]}
```

`current_time`/`weekday` are empty/`-1` while `time_synced` is false.

### `PUT /v1/schedules` (requires `X-Device-Token`)

Replaces the entire schedule list. Body: `{"schedules":[...]}`. All entries
are validated before persisting — a single invalid field rejects the whole
request with `400`. On success the device writes NVS and returns `200` with
the same payload shape as the GET.

### Execution & safety

The scheduler checks once per second and fires at most once per matching
minute through the same `feed_now` path as manual/cloud commands, so the
existing interlocks apply: a schedule is skipped (and logged as
`[SCHED] Skipped`) while the E-stop is latched, a feed or water cycle is
active, or a hardware fault is latched. `GET /v1/status` (unauthenticated)
reports `schedule_count` and `last_feed_trigger` (`serial` / `command` /
`schedule`).

### Mobile app persistence & LAN sync

The Flutter app keeps its own copy of the schedule list (`FeedSchedule`
model, SharedPreferences keys `feed_schedules_v1` +
`feed_schedules_pending_sync`) so edits made away from the coop Wi-Fi are
never lost. `FeedScheduleController` (Riverpod) owns the sync lifecycle:

- **Edit while LIVE** — add/edit/toggle/delete saves locally, then pushes
  `PUT /v1/schedules` immediately; `hasPendingSync` clears on success.
- **Edit while offline** — the change persists locally and
  `hasPendingSync` stays set; the UI shows a "Pending LAN Sync" badge.
- **LOCAL LIVE (re)connect** — when fresh local telemetry arrives after a
  disconnect, pending edits are pushed automatically; when nothing is
  pending, `GET /v1/schedules` runs instead and the device list is imported
  if local storage is empty (fresh install / re-paired board).
- **Manual sync** — the Schedules screen exposes a "Sync to ESP32" button
  that forces a push; failures surface the ESP32's error (e.g. `401`
  unauthorized token, `400` validation) and keep the pending flag set.

The Home dashboard shows a Feeding Schedules summary card (active count,
next feed time, sync badge) that opens the full Schedules screen. A warning
banner appears when the ESP32 reports `time_synced: false`, since NTP time
is required for schedules to fire.

---

# 7. Safety and Error Handling

The ESP32 must remain responsible for protecting physical operations.

The mobile application must not be the sole mechanism preventing unsafe motor or pump operation.

## 7.1 Feeding Protection

Required behavior:

- Do not start feeding when insufficient bulk feed is detected.
- Stop the auger motor when the target weight is reached.
- Do not continue a feeding operation after a valid stopping condition.
- Avoid overlapping feeding operations.

Additional conditions to design and test:

- Load-cell reading failure.
- HX711 communication failure.
- Invalid weight measurements.
- HC-SR04 sensor failure or implausible readings.
- Motor operation timeout.
- Unexpected controller restart during feeding.

## 7.2 Water Protection

Required behavior:

- Stop the pump when the upper-level condition is detected.
- Avoid unnecessary replenishment when the trough is already full.

Additional conditions to design and test:

- Float-switch failure.
- Pump operation timeout.
- Empty reservoir.
- Unexpected controller restart during replenishment.

## 7.3 Communication Protection

The system must define expected behavior when Wi-Fi or the mobile communication connection becomes unavailable.

Physical operations should not depend on a continuous mobile application connection unless the team explicitly establishes that dependency.

The final offline operating behavior must be documented and tested.

---

# 8. Non-Functional Requirements

## 8.1 Reliability

The system should execute feeding and watering operations consistently under normal operating conditions.

## 8.2 Accuracy

The weight measurement and dispensing process should achieve an acceptable measurement error defined through calibration and testing.

## 8.3 Responsiveness

Sensor changes and actuator responses should occur within acceptable time limits established during testing.

## 8.4 Usability

The mobile application should make monitoring and configuration understandable to its intended users.

## 8.5 Maintainability

The software and firmware should be organized so that individual features can be developed, tested, and modified without unnecessarily affecting unrelated functionality.

## 8.6 Safety

The firmware must retain control over hardware safety conditions, including motor stopping and pump stopping.

---

# 9. Testing and Acceptance Criteria

The system must be evaluated at the component level and as an integrated prototype.

Exact numerical acceptance thresholds must be defined by the team before final evaluation.

## 9.1 Feeding Subsystem Tests

| Test | Expected Result |
|---|---|
| Feeding schedule test | Feeding operation is triggered at the configured time |
| Weight measurement test | Load cells provide measurable feed weight information |
| Weight accuracy test | Measurements meet the established tolerance |
| Dispensing test | Auger transports feed to the weighing platform |
| Target weight test | Motor stops when target weight is reached |
| Hopper availability test | HC-SR04 detects the configured feed availability condition |
| Insufficient feed test | Motor does not operate when feed is insufficient |
| Repeated feeding test | Multiple feeding cycles operate consistently |

## 9.2 Water Subsystem Tests

| Test | Expected Result |
|---|---|
| Lower-level detection | Float switch indicates that replenishment is required |
| Pump activation | Pump starts when the lower-level condition is detected |
| Upper-level detection | Float switch detects the upper-level condition |
| Pump stopping | Pump stops when the upper-level condition is detected |
| Repeated replenishment | Water replenishment operates consistently |

## 9.3 Mobile Application Tests

| Test | Expected Result |
|---|---|
| Monitoring test | Application displays available system information |
| Schedule configuration | User can configure feeding schedules |
| Target weight configuration | User can configure target feed weight |
| Manual feeding | Valid manual feeding request is handled |
| Manual watering | Valid manual watering request is handled |
| Notification test | Relevant system notifications are delivered |
| Communication test | Application and hardware exchange information |
| Synchronization test | Displayed information reflects received system updates |

## 9.4 Integration Tests

The integrated system must be tested for:

- Correct communication between the mobile application and ESP32.
- Correct transfer of feeding configurations.
- Correct execution of scheduled feeding.
- Correct execution of weight-based dispensing.
- Correct hopper availability detection.
- Correct automatic water replenishment.
- Correct manual command handling.
- Consistent system status reporting.
- Stability during repeated operation.
- Recovery behavior after temporary Wi-Fi interruption.

---

# 10. Project Scope and Limitations

## 10.1 Included Features

The project includes:

1. Automated scheduled feeding.
2. Weight-based feed dispensing.
3. Auger-based feed transportation.
4. Load-cell and HX711 weight measurement.
5. Bulk hopper availability monitoring through HC-SR04.
6. Protection against feeding when insufficient feed is available.
7. Automatic water replenishment using a float switch and DC pump.
8. Mobile application monitoring.
9. Feeding schedule configuration.
10. Target feed weight configuration.
11. System notifications.
12. Manual feeding and water replenishment controls.
13. ESP32-based hardware control.
14. Wi-Fi/IoT communication.
15. Prototype testing and evaluation.

## 10.2 Excluded Features

The project does not include:

- Temperature and humidity monitoring.
- Ventilation automation.
- Poultry disease diagnosis.
- Medication administration.
- Egg collection and grading.
- Computer vision.
- Automated poultry counting.
- Individual bird identification.
- Feed adjustment based on individual bird weight.
- Full-scale commercial deployment.

These features must not be added to the implementation unless the project scope is formally revised.

---

# 11. Step-by-Step Development Roadmap

The following roadmap is a proposed implementation sequence. It is intended to guide development and does not claim that any stage has already been completed.

## Phase 1: Project Foundation and Hardware Verification

**Goal:** Establish a working development environment and verify the hardware components individually.

Tasks:
- Confirm the ESP32 board and development environment.
- Verify the power supply and voltage requirements.
- Test the HC-SR04.
- Test the load cells and HX711.
- Test the DS3231 RTC.
- Test the DC gear motor and MOSFET driver.
- Test the float switch.
- Test the water pump and MOSFET driver.
- Document pin assignments and wiring.

Expected output:
- Verified hardware components.
- Initial firmware project.
- Hardware wiring documentation.

## Phase 2: Feeding Firmware

**Goal:** Implement the feeding mechanism independently of the mobile application.

Tasks:
- Implement sensor initialization.
- Implement load-cell reading and calibration.
- Implement hopper availability detection.
- Implement RTC-based schedule handling.
- Implement auger motor control.
- Implement target-weight stopping logic.
- Implement insufficient-feed protection.
- Test repeated feeding cycles.

Expected output:
- Working automated feeding subsystem.

## Phase 3: Water Management Firmware

**Goal:** Implement automatic water replenishment.

Tasks:
- Implement float-switch reading.
- Implement lower-level detection.
- Implement pump activation.
- Implement upper-level detection.
- Implement pump stopping.
- Test repeated water replenishment cycles.

Expected output:
- Working automatic water management subsystem.

## Phase 4: Firmware Integration

**Goal:** Combine feeding and watering into one ESP32-controlled system.

Tasks:
- Integrate feeding and water management logic.
- Coordinate sensor monitoring and actuator operations.
- Handle system status.
- Add relevant error handling.
- Test simultaneous system monitoring.
- Test repeated integrated operation.

Expected output:
- Integrated ESP32 firmware.

## Phase 5: Mobile Application Foundation

**Goal:** Establish the mobile application's structure and core interface.

Tasks:
- Establish the application project structure.
- Implement the agreed navigation and screens.
- Implement system monitoring interfaces.
- Implement feeding schedule configuration.
- Implement target feed weight configuration.
- Implement manual control interfaces.

Expected output:
- Functional mobile application interface.

## Phase 6: Mobile Application and ESP32 Communication

**Goal:** Connect the mobile application to the hardware system.

Tasks:
- Finalize the communication architecture.
- Define the communication data contract.
- Implement configuration transfer.
- Implement telemetry transfer.
- Implement manual command handling.
- Implement operation acknowledgements.
- Implement notification handling.
- Test communication interruption and recovery.

Expected output:
- Connected mobile application and ESP32.

## Phase 7: Complete System Testing

**Goal:** Validate the complete prototype.

Tasks:
- Perform feeding subsystem tests.
- Perform water subsystem tests.
- Perform mobile application tests.
- Perform hardware-software integration tests.
- Measure accuracy and response time.
- Evaluate reliability and repeatability.
- Document test results and limitations.

Expected output:
- Tested integrated prototype.
- Evaluation documentation.

## Phase 8: Final Documentation and Demonstration

**Goal:** Prepare the complete project for academic evaluation.

Tasks:
- Finalize system documentation.
- Finalize hardware schematics.
- Document firmware behavior.
- Document mobile application functionality.
- Prepare testing results.
- Prepare the demonstration workflow.

Expected output:
- Complete project documentation and demonstration-ready prototype.

---

# 12. Open Design Decisions

The following items require confirmation before their implementation details can be treated as final.

| ID | Decision | Current Status |
|---|---|---|
| OD-001 | Mobile application framework | Not specified |
| OD-002 | Mobile application screen and navigation structure | Not specified |
| OD-003 | User authentication and account management | Not specified |
| OD-004 | Backend architecture | Not specified |
| OD-005 | Cloud platform or hosting | Not specified |
| OD-006 | Database and data storage | Not specified |
| OD-007 | ESP32 communication protocol | Not specified |
| OD-008 | Direct or intermediary communication between app and ESP32 | Not specified |
| OD-009 | Offline feeding schedule behavior | Requires confirmation |
| OD-010 | Feeding schedule storage and persistence | Requires confirmation |
| OD-011 | Number of configurable feeding schedules | Not specified |
| OD-012 | Minimum and maximum target feed weight | Not specified |
| OD-013 | Load-cell calibration and acceptable weight tolerance | Requires testing |
| OD-014 | HC-SR04 feed availability threshold | Requires calibration |
| OD-015 | Float-switch electrical configuration | Requires hardware verification |
| OD-016 | Manual feeding behavior and restrictions | Requires detailed definition |
| OD-017 | Manual water replenishment behavior and restrictions | Resolved — see MFR-008: bounded 5 s refill (`PUMP_REFILL_DURATION_MS`), reservoir-float lockout, 30 s dry-run timeout (`PUMP_TIMEOUT_MS`), E-stop cutoff |
| OD-018 | Notification delivery mechanism | Not specified |
| OD-019 | System status and error reporting format | Not specified |
| OD-020 | Firmware recovery behavior after power interruption | Requires design |

These decisions must be resolved as development progresses. Until then, implementation must not assume a specific solution.

---

# 13. Development Rules and Project Reference Guidelines

To maintain consistency throughout development:

1. This document serves as the central technical reference for the project.
2. Confirmed project requirements must be distinguished from proposed improvements.
3. Do not introduce features outside the documented project scope without approval.
4. Do not invent hardware components, sensors, communication protocols, APIs, or cloud services.
5. Keep mobile application responsibilities separate from physical hardware control.
6. The ESP32 must remain responsible for sensor processing and actuator control.
7. Preserve hardware safety conditions even when commands originate from the mobile application.
8. Test hardware components independently before integrating them.
9. Test firmware functionality before connecting the mobile application.
10. Update this document whenever the team formally changes a requirement or design decision.
11. Record unresolved decisions rather than silently assuming their answers.
12. Keep implementation documentation consistent with the actual working system.

---

# 14. Current Technical Baseline

The following details are supported by the current project proposal and serve as the initial baseline.

| Area | Current Baseline |
|---|---|
| Main Controller | ESP32-WROOM-32 |
| Feeding Schedule Timekeeping | DS3231 RTC |
| Feed Availability Sensor | HC-SR04 |
| Feed Weight Measurement | Four 5 kg load cells and HX711 |
| Feeding Actuator | 12V SGM37-3530 DC gear motor |
| Feeding Mechanism | Auger screw |
| Water-Level Sensor | Float switch |
| Water Actuator | 12V R385 DC water pump |
| Actuator Control | F5305S MOSFET driver modules |
| Main Power Supply | S-60-12, 12V, 5A, 60W |
| Secondary Power | 5V buck converter |
| User Interface | Cross-platform mobile application |
| Connectivity | Wi-Fi / IoT communication |
| Main Functions | Automated feeding, automatic water replenishment, monitoring, configuration, notifications, and manual controls |

**RTC clarification:** The DS3231 RTC remains part of this technical baseline because it is included in the supplied project proposal. Its removal from an approval-sheet draft does not, by itself, establish that the actual hardware design has changed. If the team decides to remove it from the implemented system, this specification must be updated consistently.

---

# End of Specification

This document is the initial technical reference for the development of the Automated Poultry Feed and Water Management System with Mobile Application Monitoring.

It should evolve alongside the actual implementation, with confirmed changes, completed features, testing results, and unresolved technical decisions documented as the project progresses.