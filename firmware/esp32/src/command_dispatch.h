#pragma once
// ============================================================================
// Command dispatcher (loopTask only) + local command result cache.
// ============================================================================

#include <Arduino.h>
#include "app_types.h"

void localCmdCacheInit();
int  localCommandFind(const char* id);

// Copy the cached record for `id` when present. Safe cross-module accessor
// (the raw cache array is private to command_dispatch.cpp).
bool getLocalCommandRecord(const char* id, LocalCommandRecord& out);

void handleQueuedCommand(const CommandMsg& msg);
void processCommandQueue();
