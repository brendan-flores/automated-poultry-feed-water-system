#ifndef BOARD_PINS_H
#define BOARD_PINS_H

// ============================================================================
// 1) EXACT VERIFIED HARDWARE PINOUT (Do NOT change)
// ============================================================================

// Onboard and MOSFET driver pins
constexpr uint8_t PIN_LED       = 2;   // Onboard Blue LED
constexpr uint8_t PIN_PUMP      = 13;  // HW-548 MOSFET -> R385 12V pump  (Active HIGH)
constexpr uint8_t PIN_AUGER     = 14;  // HW-548 MOSFET -> SGM37 12V auger (Active HIGH)

// HC-SR04 ultrasonic sensor pins
constexpr uint8_t PIN_TRIG      = 27;  // HC-SR04 Trigger
constexpr uint8_t PIN_ECHO      = 26;  // HC-SR04 Echo via 1k/2k divider

// Float switch pins (INPUT_PULLUP hinged levers, other wire to GND) —
// FLOAT_ACTIVE_STATE LOW: HIGH = lever angled up / water available,
// LOW = lever straight / no water
//   P25: Main water reservoir — safety monitor / dry-run interlock
//   P19: Water tray — automatic refill trigger for the R385 pump
constexpr uint8_t PIN_FLOAT_RESERVOIR = 25;  // Main reservoir float switch (WATER_AVAILABLE / RESERVOIR_EMPTY)
constexpr uint8_t PIN_FLOAT_TRAY      = 19;  // Water tray float switch (WATER_AVAILABLE / TRAY_LOW)

// HX711 load cell pins
constexpr uint8_t PIN_HX711_DT  = 16;  // HX711 Data (DT)
constexpr uint8_t PIN_HX711_SCK = 4;   // HX711 Clock (SCK)

// Momentary pairing button (physical trigger for the 30 s LAN pairing window)
constexpr uint8_t PIN_PAIR_BUTTON = 23;  // Momentary pairing button to GND (INPUT_PULLUP, Active LOW)

#endif // BOARD_PINS_H