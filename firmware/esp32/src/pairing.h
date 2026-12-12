#pragma once
// ============================================================================
// Physical pairing button (GPIO 23) + 30 s offline LAN pairing window.
// ============================================================================

#include <Arduino.h>

void pairingInit();
void openPairingWindow(const char* source);
void closePairingWindow();
bool pairingIsActive();

// Non-blocking debounced button poll + wraparound-safe window expiry.
void updatePairing(unsigned long now);
