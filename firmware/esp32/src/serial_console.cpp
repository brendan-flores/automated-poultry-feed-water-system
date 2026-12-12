#include <Arduino.h>
#include <WiFi.h>
#include <ctype.h>

#include "serial_console.h"
#include "app_types.h"
#include "logging.h"
#include "pairing.h"
#include "safety_fsm.h"
#include "scheduler.h"
#include "sensors.h"
#include "status_table.h"

static unsigned long lastDiagPrintMs = 0;

// Compact post-command state line for the Serial bench interface: current
// feed/water states, commanded actuator GPIO levels, and E-stop latch status.
static void printCmdStateLine() {
  logf(LOG_DEBUG, "CMD", "state: feed=%s%s water=%s pump=%s auger=%s estop=%s",
       feedStateName(safetyFeedState()), safetyFeedRequested() ? "[req-pending]" : "",
       waterStateName(safetyWaterState()),
       digitalRead(PIN_PUMP)  ? "ON" : "OFF",
       digitalRead(PIN_AUGER) ? "ON" : "OFF",
       safetyEstopLatched() ? "LATCHED" : "clear");
}

// DEBUG-only heartbeat: one compact line per DIAGNOSTICS_PRINT_INTERVAL_MS.
// `force` bypasses the interval (still gated on DEBUG verbosity).
void printDiagnostics(unsigned long now, bool force) {
  if (!loggingDebugEnabled()) return;
  if (!force && (now - lastDiagPrintMs) < DIAGNOSTICS_PRINT_INTERVAL_MS) return;
  lastDiagPrintMs = now;
  logf(LOG_DEBUG, "SYS", "heartbeat up=%lus feed=%s water=%s wifi=%s",
       now / 1000UL, feedStateName(safetyFeedState()), waterStateName(safetyWaterState()),
       WiFi.status() == WL_CONNECTED ? "up" : "down");
}

void handleSerialCommands() {
  while (Serial.available() > 0) {
    char c = (char)Serial.read();
    if (c == '\r' || c == '\n' || c == ' ') continue;   // swallow terminators
    c = (char)tolower((unsigned char)c);
    logf(LOG_DEBUG, "CMD", "received '%c'", c);

    switch (c) {
      case 'f': { // manual dispense — same guard path as cloud/local commands
        char reason[64];
        if (requestFeed(reason, sizeof(reason))) {
          noteFeedTrigger("serial");
          logf(LOG_INFO, "CMD", ">> serial 'f' feed accepted");
        } else {
          logf(LOG_WARN, "CMD", ">> serial 'f' feed rejected: %s", reason);
        }
        printCmdStateLine();
        break;
      }

      case 'w': { // manual water refill — same guard path as cloud/local commands
        char reason[64];
        if (requestWaterRefill(reason, sizeof(reason))) {
          logf(LOG_INFO, "CMD", ">> serial 'w' refill accepted");
        } else {
          logf(LOG_WARN, "CMD", ">> serial 'w' refill rejected: %s", reason);
        }
        printCmdStateLine();
        break;
      }

      case 't': { // re-tare scale
        const bool ok = tareScale();
        logf(ok ? LOG_INFO : LOG_WARN, "CMD", ">> serial 't' tare %s",
             ok ? "done" : "rejected (scale not ready)");
        printCmdStateLine();
        break;
      }

      case 'r': { // clear water/feed fault lockouts
        resetFaults();
        printCmdStateLine();
        break;
      }

      case 's': { // emergency stop
        emergencyStop();
        printCmdStateLine();
        break;
      }

      case 'd': { // on-demand status table — read-only, no state changes
        logf(LOG_INFO, "CMD", ">> serial 'd' status table");
        requestStatusTable();
        break;
      }

      case 'p': { // open the 30 s offline LAN pairing window
        openPairingWindow("serial");
        break;
      }

      case 'v': { // cycle log verbosity ERROR -> WARN -> INFO -> DEBUG
        cycleLogVerbosity();
        break;
      }

      case '?':
      case 'h':
        logf(LOG_INFO, "CMD", "help: f=feed w=water t=tare r=reset s=E-STOP d=status p=pair v=verbose");
        logf(LOG_INFO, "CMD", "      ?=help  (levels: ERROR WARN INFO DEBUG; default INFO)");
        break;

      default:
        logf(LOG_WARN, "CMD", "unknown command '%c' (try '?')", c);
        break;
    }
  }
}
