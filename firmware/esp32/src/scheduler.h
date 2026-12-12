#pragma once
// ============================================================================
// Onboard feeding schedules (NVS "coopsched") + NTP-driven scheduler.
// ============================================================================

#include <Arduino.h>
#include <ArduinoJson.h>
#include "app_types.h"

void loadFeedSchedules();
bool storeFeedSchedules(const FeedSchedule* list, uint8_t count);
void updateFeedScheduler(unsigned long now);

bool timeIsSynced();
bool getLocalClock(int& hour, int& minute, int& second, int& wday,
                   uint32_t& minuteKey);

void noteFeedTrigger(const char* src);
uint8_t schedulerCount();
const char* schedulerLastTriggerSource();

void schedulerAppendJson(JsonDocument& doc);

// Replace the whole in-RAM + persisted schedule list. Returns false when NVS
// rejected the write (RAM/NVS are left unchanged).
bool schedulerReplaceAll(const FeedSchedule* list, uint8_t count);
