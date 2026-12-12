#pragma once
// ============================================================================
// Safety state machines and actuator choke points. Runs ONLY on loopTask —
// the sole owner of actuator writes.
// ============================================================================

#include <Arduino.h>
#include "app_types.h"

// Drives PIN_AUGER and PIN_PUMP OUTPUT LOW as the first pin operation.
void actuatorsInitPins();
void setPump(bool on);
void setAuger(bool on);

const char* waterStateName(WaterState s);
const char* waterModeName(WaterState s);
const char* feedStateName(FeedState s);

void updateWaterStateMachine(unsigned long now);
void updateFeedStateMachine(unsigned long now);

bool requestFeed(char* reason, size_t reasonLen);
bool requestWaterRefill(char* reason, size_t reasonLen);
bool executeCommandType(const char* type, char* reason, size_t reasonLen);

void emergencyStop();
void resetFaults();

SystemTelemetry buildTelemetry();

// Read-only state accessors for the LED, table, HTTP and cloud modules.
WaterState safetyWaterState();
FeedState  safetyFeedState();
bool       safetyEstopLatched();
bool       safetyFeedRequested();
