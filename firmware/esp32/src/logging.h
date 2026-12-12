#pragma once
// ============================================================================
// Serial logger: the ONLY path to Serial output. Every line is formatted into
// a local buffer and written with a single Serial.write while holding
// logMutex, so lines from loopTask, the cloud task and the Wi-Fi event task
// can never interleave. Nothing here may be called from an ISR.
// ============================================================================

#include <Arduino.h>
#include "app_types.h"

enum LogLevel : uint8_t { LOG_ERROR = 0, LOG_WARN = 1, LOG_INFO = 2, LOG_DEBUG = 3 };

// Creates logMutex; must run first in setup().
void loggingInit();

void logf(LogLevel lvl, const char* tag, const char* fmt, ...);
void logRawLine(const char* s);
void logTimestamp(char* out, size_t len);
const char* logLevelName(LogLevel l);

// One-time ">> NTP synced" event, called from loop().
void checkNtpSyncEvent();

// 'v' command: cycle ERROR -> WARN -> INFO -> DEBUG and report the new level.
void cycleLogVerbosity();
bool loggingDebugEnabled();

// Change-detection helpers (shared with the Wi-Fi reconnect tracker).
int  dedupObserve(DedupState& s, const char* cond, unsigned long now);
void dedupClear(DedupState& s);
void dedupStats(const DedupState& s, unsigned long now, char* out, size_t n);

// Flap guard evaluation (shared by sensor health and the status table).
FlapEvent flapEval(FlapGuard& g, bool bad, unsigned long now);
