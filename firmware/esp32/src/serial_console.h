#pragma once
// ============================================================================
// Serial bench interface + DEBUG diagnostics heartbeat.
// ============================================================================

#include <Arduino.h>

void printDiagnostics(unsigned long now, bool force);
void handleSerialCommands();
