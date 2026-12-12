#pragma once
// ============================================================================
// Compact ASCII status table (rendered into one buffer, written atomically).
// ============================================================================

#include <Arduino.h>

void requestStatusTable();
void statusTableLine(uint8_t idx, char* out, size_t n);
void updateStatusTable(unsigned long now);
