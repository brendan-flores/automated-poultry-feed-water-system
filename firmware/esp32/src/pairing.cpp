#include <Arduino.h>

#include "pairing.h"
#include "app_types.h"
#include "logging.h"

static bool          pairingActive = false;       // loopTask only
static unsigned long pairingExpiresMs = 0;        // loopTask only
static uint8_t       pairButtonLastRaw = HIGH;    // loopTask only
static bool          pairButtonLatched = false;   // loopTask only
static unsigned long pressCandidateMs = 0;

void pairingInit() {
  pinMode(PIN_PAIR_BUTTON, INPUT_PULLUP);
}

// Open the 30 s offline LAN pairing window. Single entry point for every
// trigger (Serial 'p' command, physical button) so the window state, expiry,
// and logging stay consistent.
void openPairingWindow(const char* source) {
  pairingActive = true;
  pairingExpiresMs = millis() + PAIRING_WINDOW_MS;
  logf(LOG_INFO, "AUTH", ">> pairing window open for 30 s (%s)", source);
}

void closePairingWindow() {
  pairingActive = false;
}

bool pairingIsActive() {
  return pairingActive;
}

// Non-blocking debounced poll of the physical pairing button (active LOW).
// Edge-triggered: one press opens the window once; the button must return
// HIGH before it can trigger again.
static void updatePairingButton(unsigned long now) {
  const uint8_t raw = (uint8_t)digitalRead(PIN_PAIR_BUTTON);
  const bool pressed = (raw == LOW);

  if (pressed != pairButtonLastRaw) {
    pairButtonLastRaw = raw;
    if (pressed) {
      pairButtonLatched = true;   // candidate press; confirm after debounce
    }
  }

  // Debounce: require the raw level to stay LOW for PAIR_BUTTON_DEBOUNCE_MS
  // before accepting the press. Implemented as a candidate timer.
  if (pairButtonLatched && pressed) {
    if (pressCandidateMs == 0) {
      pressCandidateMs = now;
    } else if ((unsigned long)(now - pressCandidateMs) >= PAIR_BUTTON_DEBOUNCE_MS) {
      openPairingWindow("button");
      pairButtonLatched = false;
      pressCandidateMs = 0;
    }
  } else if (!pressed) {
    pairButtonLatched = false;
    pressCandidateMs = 0;
  }
}

// --- Physical pairing button poll + pairing window expiry (30 s) ---
void updatePairing(unsigned long now) {
  updatePairingButton(now);
  if (pairingActive && (long)(now - pairingExpiresMs) >= 0) {
    pairingActive = false;
    logf(LOG_INFO, "AUTH", ">> pairing window expired");
  }
}
