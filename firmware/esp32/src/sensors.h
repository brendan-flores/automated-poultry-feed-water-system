#pragma once
// ============================================================================
// Sensors: HX711 bowl scale, dual float switches, HC-SR04 hopper monitor.
// Owns all sensor state; other modules read it through the getters below.
// ============================================================================

#include <Arduino.h>
#include "app_types.h"

void sensorsInitPins();
void sensorsInitScale();

// Debouncer (generic, reused for both float switches).
DebouncedInput makeDebouncedInput(uint8_t pin, unsigned long debounceMs);
bool debounceUpdate(DebouncedInput& in, unsigned long now);

// Debounce both float switches; call once per loop() pass.
void sensorsUpdateFloatDebounce(unsigned long now);

bool reservoirIsEmpty();
bool trayIsLow();

// HX711 polling (called from the feed state machine).
void updateBowlWeight(unsigned long now);
bool tareScale();

// HC-SR04 staggered sampling and HX711 health reporting.
void updateHopperMonitor(unsigned long now);
void updateSensorHealth(unsigned long now);

// --- read-only accessors -----------------------------------------------
bool          sensorsReservoirEmpty();
bool          sensorsTrayLow();
uint8_t       sensorsReservoirRaw();
uint8_t       sensorsReservoirDebounced();
uint8_t       sensorsTrayRaw();
uint8_t       sensorsTrayDebounced();
float         sensorsHopperCm();
float         sensorsHopperPercent();
float         sensorsBowlGrams();
bool          sensorsScaleOk();
bool          sensorsScaleReady();           // HX711 is_ready() (no conversion)
long          sensorsLastScaleRaw();
unsigned long sensorsLastScaleReadMs();
unsigned long sensorsLastHopperMs();
uint8_t       sensorsHopperLastCycleValid();
bool          sensorsHopperCycleDone();
bool          scaleRawIsBad(long raw);

const FlapGuard& sensorsScaleDataGuard();
const FlapGuard& sensorsScaleReadyGuard();
const FlapGuard& sensorsHopperGuard();
