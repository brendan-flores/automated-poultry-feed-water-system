#include <Arduino.h>
#include <HX711.h>

// --- Verified Pin Definitions (Micro-USB = Row 1, Antenna = Row 19) ---
constexpr uint8_t PIN_LED       = 2;   // P2  (Left Row 5)   - Onboard Blue LED
constexpr uint8_t PIN_PUMP      = 13;  // P13 (Right Row 5)  - R385 Water Pump MOSFET
constexpr uint8_t PIN_AUGER     = 14;  // P14 (Right Row 8)  - SGM37 Auger Motor MOSFET
constexpr uint8_t PIN_TRIG      = 27;  // P27 (Right Row 9)  - HC-SR04 Trig
constexpr uint8_t PIN_ECHO      = 26;  // P26 (Right Row 10) - HC-SR04 Echo (1k/2k divider)
constexpr uint8_t PIN_FLOAT_1   = 25;  // P25 (Right Row 11) - Liquid Float Switch 1
constexpr uint8_t PIN_FLOAT_2   = 19;  // P19 (Left Row 12)  - Liquid Float Switch 2
constexpr uint8_t PIN_HX711_DT  = 16;  // P16 (Left Row 8)   - HX711 Data (DT)
constexpr uint8_t PIN_HX711_SCK = 4;   // P4  (Left Row 7)   - HX711 Clock (SCK)

// Adjust this value once you calibrate with a known gram weight
constexpr float SCALE_CALIBRATION_FACTOR = 420.0f;

HX711 scale;

unsigned long lastSensorLogMs = 0;
unsigned long cycleStartMs    = 0;

float readUltrasonicCm() {
  digitalWrite(PIN_TRIG, LOW);
  delayMicroseconds(2);
  digitalWrite(PIN_TRIG, HIGH);
  delayMicroseconds(10);
  digitalWrite(PIN_TRIG, LOW);

  // 30 ms timeout (~5 m max) prevents blocking if the sensor is disconnected
  unsigned long duration = pulseIn(PIN_ECHO, HIGH, 30000UL);
  if (duration == 0) {
    return -1.0f;
  }
  return (duration * 0.0343f) / 2.0f;
}

void setup() {
  // Force both 12V MOSFET gates LOW immediately on boot
  pinMode(PIN_AUGER, OUTPUT);
  digitalWrite(PIN_AUGER, LOW);
  pinMode(PIN_PUMP, OUTPUT);
  digitalWrite(PIN_PUMP, LOW);

  pinMode(PIN_LED, OUTPUT);

  // INPUT_PULLUP works safely whether or not external 10k pull-ups are installed
  pinMode(PIN_FLOAT_1, INPUT_PULLUP);
  pinMode(PIN_FLOAT_2, INPUT_PULLUP);

  pinMode(PIN_TRIG, OUTPUT);
  pinMode(PIN_ECHO, INPUT);

  Serial.begin(115200);
  delay(300);
  Serial.println("\n=== FULL SYSTEM HARDWARE INTEGRATION TEST ===");
  Serial.println("Tip: Send 't' in Serial Monitor to re-tare the load cell.");

  // 3 startup blinks confirm standalone AC boot visually without USB
  for (int i = 0; i < 3; i++) {
    digitalWrite(PIN_LED, HIGH);
    delay(150);
    digitalWrite(PIN_LED, LOW);
    delay(150);
  }

  // Initialize and zero the HX711 load cell amplifier
  scale.begin(PIN_HX711_DT, PIN_HX711_SCK);
  scale.set_scale(SCALE_CALIBRATION_FACTOR);
  delay(200);
  if (scale.wait_ready_timeout(1000)) {
    scale.tare();
    Serial.println("[OK] HX711 tared and ready.");
  } else {
    Serial.println("[WARN] HX711 not ready at boot - check P16/P4 and 3.3V wiring.");
  }

  cycleStartMs = millis();
}

void loop() {
  unsigned long now = millis();

  // Allow live re-taring via Serial Monitor ('t')
  if (Serial.available() > 0) {
    char cmd = Serial.read();
    if (cmd == 't' || cmd == 'T') {
      if (scale.is_ready()) {
        scale.tare();
        Serial.println("[INFO] Scale re-tared to 0.0 g.");
      }
    }
  }

  // --- 1. Non-Blocking 12-Second Actuator Cycle ---
  // 0-3s: Auger ON | 3-6s: Pump ON | 6-12s: Both OFF (idle sensor check)
  unsigned long phase = (now - cycleStartMs) % 12000UL;
  const char* actuatorState = "IDLE";

  if (phase < 3000UL) {
    digitalWrite(PIN_AUGER, HIGH);
    digitalWrite(PIN_PUMP, LOW);
    digitalWrite(PIN_LED, HIGH);
    actuatorState = "AUGER ON";
  } else if (phase < 6000UL) {
    digitalWrite(PIN_AUGER, LOW);
    digitalWrite(PIN_PUMP, HIGH);
    digitalWrite(PIN_LED, LOW);
    actuatorState = "PUMP ON";
  } else {
    digitalWrite(PIN_AUGER, LOW);
    digitalWrite(PIN_PUMP, LOW);
    digitalWrite(PIN_LED, LOW);
    actuatorState = "IDLE";
  }

  // --- 2. Read & Print All Sensors Every 1 Second ---
  if (now - lastSensorLogMs >= 1000UL) {
    lastSensorLogMs = now;

    // Float Switches: 1 = Open (switch up), 0 = Closed to GND (switch down)
    int float1 = digitalRead(PIN_FLOAT_1);
    int float2 = digitalRead(PIN_FLOAT_2);

    // Ultrasonic Distance (cm)
    float distCm = readUltrasonicCm();

    // Load Cell Weight (grams)
    float weightGrams = scale.is_ready() ? scale.get_units(3) : -999.0f;

    Serial.printf("State: %-8s | Float1(P25): %d | Float2(P19): %d | Hopper: %5.1f cm | Bowl: %6.1f g\n",
                  actuatorState, float1, float2, distCm, weightGrams);
  }
}
