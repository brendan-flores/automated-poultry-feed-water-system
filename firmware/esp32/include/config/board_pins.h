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

// Float switch pins (INPUT_PULLUP)
constexpr uint8_t PIN_FLOAT_1   = 25;  // Water trough float switch        (INPUT_PULLUP)
constexpr uint8_t PIN_FLOAT_2   = 19;  // Main reservoir dry-run float     (INPUT_PULLUP)

// HX711 load cell pins
constexpr uint8_t PIN_HX711_DT  = 16;  // HX711 Data (DT)
constexpr uint8_t PIN_HX711_SCK = 4;   // HX711 Clock (SCK)

#endif // BOARD_PINS_H