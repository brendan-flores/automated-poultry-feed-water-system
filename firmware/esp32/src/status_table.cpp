#include <Arduino.h>
#include <WiFi.h>
#include <string.h>

#include "status_table.h"
#include "app_types.h"
#include "logging.h"
#include "pairing.h"
#include "safety_fsm.h"
#include "scheduler.h"
#include "sensors.h"
#include "cloud_sync.h"

// serial_fmt.h provides static formatters for both the log prefix and the
// status table. This TU only uses the table formatters, so intentionally
// suppress the unused-function diagnostics for the header's log helper.
#pragma GCC diagnostic ignored "-Wunused-function"
#include "serial_fmt.h"

static unsigned long lastTableMs = 0;
static bool          tablePending = false;   // 'd' / post-boot -> emit table ASAP

static constexpr uint8_t STATUS_TABLE_LINES = 11;   // header + 9 rows + footer

// idx 0..10 -> header, Wi-Fi, Cloud, Scale, Hopper, Reservoir, Tray, Pump,
// Auger, Safety(+Pairing), footer. Formatters live in serial_fmt.h.
void statusTableLine(uint8_t idx, char* out, size_t n) {
  switch (idx) {
    case 0: {
      char ts[16];
      logTimestamp(ts, sizeof(ts));
      tableHeaderLine(out, n, ts);
      break;
    }

    case 1: {   // Wi-Fi
      const bool up = (WiFi.status() == WL_CONNECTED);
      char det[56];
      if (up) {
        snprintf(det, sizeof(det), "%s  %d dBm  NTP: %s",
                 WiFi.localIP().toString().c_str(), WiFi.RSSI(),
                 timeIsSynced() ? "yes" : "no");
      } else {
        snprintf(det, sizeof(det), "down  NTP: %s", timeIsSynced() ? "yes" : "no");
      }
      tableRow(out, n, "Wi-Fi", up ? "OK" : "DOWN", det);
      break;
    }

    case 2: {   // Cloud: worst failing channel wins; counters from NetReportState
      const CloudNetSnapshot net = cloudGetNetSnapshot();
      const NetReportState* worst = nullptr;
      const char* wname = "";
      if (net.get.failActive) {
        worst = &net.get; wname = "GET";
      } else if (net.patch.failActive) {
        worst = &net.patch; wname = "PATCH";
      } else if (net.endpoint.failActive) {
        worst = &net.endpoint; wname = "EP";
      }
      char det[64];
      if (worst) {
        char lastok[16];
        if (worst->lastOkMs == 0) {
          snprintf(lastok, sizeof(lastok), "never");
        } else {
          snprintf(lastok, sizeof(lastok), "%lum",
                   (millis() - worst->lastOkMs) / 60000UL);
        }
        snprintf(det, sizeof(det), "%s HTTP %d x%lu (lastOK %s) | ep:%s",
                 wname, worst->lastCode, (unsigned long)worst->failCount,
                 lastok, net.endpoint.failActive ? "FAIL" : "OK");
      } else {
        // WAIT until the first real HTTP result — "OK" before any request
        // would be a lie (the boot table used to show Cloud OK prematurely).
        const bool anyResult = net.get.printed || net.patch.printed ||
                               net.endpoint.printed;
        if (!anyResult) {
          snprintf(det, sizeof(det), "no cloud request yet");
        } else {
          snprintf(det, sizeof(det), "GET/PATCH/EP OK");
        }
        tableRow(out, n, "Cloud", anyResult ? "OK" : "WAIT", det);
        break;
      }
      tableRow(out, n, "Cloud", worst ? "FAIL" : "OK", det);
      break;
    }

    case 3: {   // Scale (HX711 bowl)
      char det[64];
      det[0] = '\0';
      const char* st;
      const FlapGuard& dataGuard = sensorsScaleDataGuard();
      const FlapGuard& readyGuard = sensorsScaleReadyGuard();
      const unsigned flaps =
          (unsigned)dataGuard.flapCount + (unsigned)readyGuard.flapCount;
      const bool dataBadNow = dataGuard.badStreak >= FLAP_BAD_ON;
      const bool rdyBadNow  = readyGuard.badStreak >= FLAP_BAD_ON;
      const bool suppressed = dataGuard.suppressed || readyGuard.suppressed;
      // badStreak >= FLAP_BAD_ON means the last evals were still bad even
      // while the guard suppresses log lines — don't mask a live fault.
      if (suppressed && !dataBadNow && !rdyBadNow) {
        st = "FLAP";
        snprintf(det, sizeof(det), "unstable flaps=%u/60s", flaps);
      } else if (dataGuard.badReported ||
                 (dataGuard.suppressed && dataBadNow)) {
        st = "FAULT";
        snprintf(det, sizeof(det), "no data (DT=P%d SCK=P%d)",
                 PIN_HX711_DT, PIN_HX711_SCK);
      } else if (readyGuard.badReported ||
                 (readyGuard.suppressed && rdyBadNow)) {
        st = "NOT_RDY";
        snprintf(det, sizeof(det), "HX711 not ready");
      } else if (sensorsLastScaleReadMs() == 0UL) {
        st = "WAIT";
        snprintf(det, sizeof(det), "no sample yet");
      } else if (!sensorsScaleOk()) {
        st = "NO_DATA";
        snprintf(det, sizeof(det), "stale sample");
      } else if (scaleRawIsBad(sensorsLastScaleRaw())) {
        // Suspect pattern seen but fault not latched yet (< FLAP_BAD_ON evals)
        st = "SUSPECT";
        snprintf(det, sizeof(det), "raw=%ld (float line?)", sensorsLastScaleRaw());
      } else {
        st = "OK";
        snprintf(det, sizeof(det), "%.1f g", (double)sensorsBowlGrams());
      }
      if (!SCALE_CALIBRATED && strlen(det) + 6 < sizeof(det)) {
        strncat(det, " UNCAL", sizeof(det) - strlen(det) - 1);
      }
      if (flaps > 0 && strlen(det) + 10 < sizeof(det)) {
        char fb[16];
        snprintf(fb, sizeof(fb), " flaps=%u", flaps);
        strncat(det, fb, sizeof(det) - strlen(det) - 1);
      }
      tableRow(out, n, "Scale", st, det);
      break;
    }

    case 4: {   // Hopper (HC-SR04)
      char det[64];
      const char* st;
      const FlapGuard& guard = sensorsHopperGuard();
      if (!sensorsHopperCycleDone()) {
        st = "WAIT";
        snprintf(det, sizeof(det), "no cycle yet");
      } else if (guard.suppressed && guard.badStreak < FLAP_BAD_ON) {
        st = "FLAP";
        snprintf(det, sizeof(det), "unstable flaps=%u/60s",
                 (unsigned)guard.flapCount);
      } else if (guard.badReported || guard.suppressed) {
        st = "FAULT";
        snprintf(det, sizeof(det), "%u/3 pings (TRIG=P%d ECHO=P%d)",
                 (unsigned)sensorsHopperLastCycleValid(), PIN_TRIG, PIN_ECHO);
      } else if (sensorsHopperLastCycleValid() < 3) {
        // Degraded but not yet latched as a fault
        st = "WARN";
        snprintf(det, sizeof(det), "%u/3 pings (TRIG=P%d ECHO=P%d)",
                 (unsigned)sensorsHopperLastCycleValid(), PIN_TRIG, PIN_ECHO);
      } else {
        st = "OK";
        snprintf(det, sizeof(det), "%.1f cm / %.0f%%",
                 (double)sensorsHopperCm(), (double)sensorsHopperPercent());
      }
      if (guard.flapCount > 0 && strlen(det) + 10 < sizeof(det)) {
        char fb[16];
        snprintf(fb, sizeof(fb), " flaps=%u", (unsigned)guard.flapCount);
        strncat(det, fb, sizeof(det) - strlen(det) - 1);
      }
      tableRow(out, n, "Hopper", st, det);
      break;
    }

    case 5: {   // Reservoir float (P25)
      char det[24];
      const bool empty = sensorsReservoirEmpty();
      snprintf(det, sizeof(det), "float P%d %s", PIN_FLOAT_RESERVOIR,
               empty ? "LOW" : "HIGH");
      tableRow(out, n, "Reservoir", empty ? "EMPTY" : "WATER", det);
      break;
    }

    case 6: {   // Tray float (P19)
      char det[24];
      const bool low = sensorsTrayLow();
      snprintf(det, sizeof(det), "float P%d %s", PIN_FLOAT_TRAY,
               low ? "LOW" : "HIGH");
      tableRow(out, n, "Tray", low ? "LOW" : "WATER", det);
      break;
    }

    case 7: {   // Pump (P13)
      char det[56];
      snprintf(det, sizeof(det), "water=%s mode=%s",
               waterStateName(safetyWaterState()), waterModeName(safetyWaterState()));
      tableRow(out, n, "Pump", digitalRead(PIN_PUMP) ? "ON" : "OFF", det);
      break;
    }

    case 8: {   // Auger (P14)
      char det[24];
      snprintf(det, sizeof(det), "feed=%s", feedStateName(safetyFeedState()));
      tableRow(out, n, "Auger", digitalRead(PIN_AUGER) ? "ON" : "OFF", det);
      break;
    }

    case 9: {   // Safety + pairing
      char det[72];
      det[0] = '\0';
      const bool estop = safetyEstopLatched();
      const WaterState water = safetyWaterState();
      const FeedState  feed  = safetyFeedState();
      strncat(det, estop ? "estop=YES " : "estop=no ",
              sizeof(det) - strlen(det) - 1);
      char faults[40];
      faults[0] = '\0';
      if (estop)                                        strncat(faults, "E-STOP ",    sizeof(faults) - strlen(faults) - 1);
      if (water == WATER_PUMP_TIMEOUT_FAULT)            strncat(faults, "PUMP_TMO ",  sizeof(faults) - strlen(faults) - 1);
      if (water == WATER_TANK_EMPTY_LOCKOUT)            strncat(faults, "RES_LOCK ",  sizeof(faults) - strlen(faults) - 1);
      if (feed  == FEED_TIMEOUT_FAULT)                  strncat(faults, "FEED_TMO",   sizeof(faults) - strlen(faults) - 1);
      if (faults[0] == '\0') strncpy(faults, "none", sizeof(faults) - 1);
      faults[sizeof(faults) - 1] = '\0';
      strncat(det, "faults=", sizeof(det) - strlen(det) - 1);
      strncat(det, faults, sizeof(det) - strlen(det) - 1);
      strncat(det, pairingIsActive() ? "  Pairing: OPEN" : "  Pairing: closed",
              sizeof(det) - strlen(det) - 1);
      const bool hasFault = estop ||
                            water == WATER_PUMP_TIMEOUT_FAULT ||
                            water == WATER_TANK_EMPTY_LOCKOUT ||
                            feed  == FEED_TIMEOUT_FAULT;
      tableRow(out, n, "Safety", hasFault ? "FAULT" : "OK", det);
      break;
    }

    default:   // idx 10 -> footer
      tableFooterLine(out, n);
      break;
  }
}

void requestStatusTable() {
  tablePending = true;   // emit the whole table on the next updateStatusTable call
}

// The entire table is rendered into ONE buffer and written with ONE
// Serial.write under a single mutex hold, so no event line can ever split it.
// Worst-case UART block: ~737 payload bytes at 115200 baud ~= 64 ms of drain
// time; only the bytes beyond the 256-byte TX ring actually stall loopTask
// (~40 ms), once per STATUS_TABLE_INTERVAL_MS or per 'd' press. That is far
// below the 15 s/30 s actuator timeouts and 1500 ms float debounce, so the
// safety loop is unaffected.
void updateStatusTable(unsigned long now) {
  if (!tablePending) {
    if ((now - lastTableMs) < STATUS_TABLE_INTERVAL_MS) return;
    lastTableMs = now;
  }
  tablePending = false;

  static char tableBuf[STATUS_TABLE_LINES * (TABLE_ROW_PAYLOAD + 1) + 1];
  size_t off = 0;
  for (uint8_t i = 0; i < STATUS_TABLE_LINES; i++) {
    char line[96];
    statusTableLine(i, line, sizeof(line));
    const size_t l = strlen(line);
    if (l != TABLE_ROW_PAYLOAD) {
      // Width invariant broken — skip the row rather than emit a misaligned
      // table. Should be unreachable; the host test + this assert cover it.
      logf(LOG_ERROR, "SYS", "status table row %u width %u != %u",
           (unsigned)i, (unsigned)l, (unsigned)TABLE_ROW_PAYLOAD);
      continue;
    }
    memcpy(tableBuf + off, line, l);
    off += l;
  }
  tableBuf[off] = '\0';
  logRawLine(tableBuf);
}
