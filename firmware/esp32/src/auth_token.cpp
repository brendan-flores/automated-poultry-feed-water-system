#include <Arduino.h>
#include <Preferences.h>
#include <esp_system.h>
#include <string.h>

#include "auth_token.h"
#include "logging.h"
#include "secrets.h"

// Fixed 65-byte buffer, always NUL-terminated. Written by loopTask
// (pairing/init) and read by the HTTP handler on loopTask and by the cloud
// task (endpoint sync), so access is guarded by a spinlock.
static char        activeLocalToken[65];
static Preferences authPrefs;
static portMUX_TYPE authMux = portMUX_INITIALIZER_UNLOCKED;

// Generate a fresh 32-char lowercase hex token into `out` (must be >= 33).
static void generateLocalTokenHex(char* out) {
  uint8_t rnd[16];
  esp_fill_random(rnd, sizeof(rnd));
  for (int i = 0; i < 16; i++) {
    snprintf(out + (i * 2), 3, "%02x", rnd[i]);
  }
  out[32] = '\0';
}

static void persistLocalToken(const char* token) {
  authPrefs.begin("coopauth", false);
  authPrefs.putString("token", token);
  authPrefs.end();
}

static void setLocalToken(const char* token) {
  portENTER_CRITICAL(&authMux);
  strncpy(activeLocalToken, token, sizeof(activeLocalToken) - 1);
  activeLocalToken[sizeof(activeLocalToken) - 1] = '\0';
  portEXIT_CRITICAL(&authMux);
}

void initLocalAuthToken() {
  char token[65];
  token[0] = '\0';

  authPrefs.begin("coopauth", true);
  String stored = authPrefs.getString("token", "");
  authPrefs.end();
  if (stored.length() > 0) {
    stored.toCharArray(token, sizeof(token));
    setLocalToken(token);
    return;
  }

  if (LOCAL_API_TOKEN[0] != '\0' &&
      strcmp(LOCAL_API_TOKEN, "change-me-local-device-token") != 0) {
    strncpy(token, LOCAL_API_TOKEN, sizeof(token) - 1);
    token[sizeof(token) - 1] = '\0';
  } else {
    generateLocalTokenHex(token);
  }
  setLocalToken(token);
  persistLocalToken(token);
}

void rotateLocalAuthToken() {
  char token[65];
  generateLocalTokenHex(token);
  setLocalToken(token);
  persistLocalToken(token);
}

bool authHasToken() {
  bool hasToken;
  portENTER_CRITICAL(&authMux);
  hasToken = (activeLocalToken[0] != '\0');
  portEXIT_CRITICAL(&authMux);
  return hasToken;
}

void authCopyToken(char* out, size_t outLen) {
  if (!out || outLen == 0) return;
  portENTER_CRITICAL(&authMux);
  strncpy(out, activeLocalToken, outLen - 1);
  out[outLen - 1] = '\0';
  portEXIT_CRITICAL(&authMux);
}

// Constant-time comparison: the loop always runs over the expected length so
// an attacker cannot learn the prefix length from timing.
bool authVerifyToken(const String& tokenIn) {
  char expected[65];
  authCopyToken(expected, sizeof(expected));
  const size_t expectedLen = strlen(expected);
  if (expectedLen == 0) return true;   // unauthenticated mode

  String token = tokenIn;
  token.trim();
  if (token.length() != expectedLen) return false;

  uint8_t diff = 0;
  for (size_t i = 0; i < expectedLen; i++) {
    diff |= (uint8_t)(token[i] ^ expected[i]);
  }
  return diff == 0;
}
