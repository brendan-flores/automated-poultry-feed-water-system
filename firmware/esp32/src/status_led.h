#pragma once
// ============================================================================
// Non-blocking onboard LED feedback.
// ============================================================================

#include <Arduino.h>

void ledInitPins();
void ledBootBlink();
void updateStatusLed(unsigned long now);
