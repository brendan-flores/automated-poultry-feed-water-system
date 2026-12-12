#include <Arduino.h>

#include "status_led.h"
#include "app_types.h"
#include "safety_fsm.h"
#include "pairing.h"

static unsigned long lastLedToggleMs = 0;
static bool          ledFaultOn      = false;

void ledInitPins() {
  pinMode(PIN_LED, OUTPUT);
  digitalWrite(PIN_LED, LOW);
}

// --- 3 boot blinks = visual confirmation of standalone (non-USB) boot ---
void ledBootBlink() {
  for (uint8_t i = 0; i < 3; i++) {
    digitalWrite(PIN_LED, HIGH);
    delay(LED_BLINK_MS);
    digitalWrite(PIN_LED, LOW);
    delay(LED_BLINK_MS);
  }
}

void updateStatusLed(unsigned long now) {
  const WaterState waterState = safetyWaterState();
  const FeedState  feedState  = safetyFeedState();
  const bool fault = (waterState == WATER_PUMP_TIMEOUT_FAULT) ||
                     (waterState == WATER_TANK_EMPTY_LOCKOUT)  ||
                     (feedState  == FEED_TIMEOUT_FAULT);
  const bool busy  = (waterState == WATER_REFILLING) ||
                     (waterState == WATER_AUTO_REFILLING) ||
                     (feedState  == FEED_DISPENSING);

  if (fault) {
    // 2 Hz toggle = attention/fault indicator
    if ((now - lastLedToggleMs) >= LED_FAULT_TOGGLE_MS) {
      lastLedToggleMs = now;
      ledFaultOn = !ledFaultOn;
      digitalWrite(PIN_LED, ledFaultOn ? HIGH : LOW);
    }
  } else if (pairingIsActive()) {
    // 4 Hz fast blink while the pairing window is open (button/serial 'p')
    if ((now - lastLedToggleMs) >= LED_PAIRING_TOGGLE_MS) {
      lastLedToggleMs = now;
      ledFaultOn = !ledFaultOn;
      digitalWrite(PIN_LED, ledFaultOn ? HIGH : LOW);
    }
  } else {
    ledFaultOn = false;
    digitalWrite(PIN_LED, busy ? HIGH : LOW);   // solid ON while an actuator runs
  }
}
