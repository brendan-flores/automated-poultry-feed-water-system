#pragma once
// ============================================================================
// Runtime local-API token (NVS-backed) with cross-core-safe access.
// ============================================================================

#include <Arduino.h>

// Boot-time token resolution:
//   1. NVS "coopauth"/"token" wins (survives reflash and re-pairing).
//   2. Otherwise seed from LOCAL_API_TOKEN when it is a real token.
//   3. Otherwise generate a random 32-hex token.
void initLocalAuthToken();

// Generate a fresh 32-char lowercase hex token (16 random bytes) and persist
// it to NVS "coopauth"/"token".
void rotateLocalAuthToken();

bool authHasToken();
bool authVerifyToken(const String& token);          // constant-time XOR compare
void authCopyToken(char* out, size_t outLen);
