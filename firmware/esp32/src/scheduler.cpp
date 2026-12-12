#include <Arduino.h>
#include <Preferences.h>
#include <math.h>
#include <string.h>

#include "scheduler.h"
#include "app_types.h"
#include "logging.h"
#include "safety_fsm.h"
#include "nvs_guard.h"

static FeedSchedule  feedSchedules[MAX_FEED_SCHEDULES];
static uint8_t       feedScheduleCount    = 0;
static bool          feedSchedulesLoaded  = false;
static Preferences   schedulePrefs;

// Last feed trigger source: "none" | "serial" | "command" | "schedule"
static char          lastFeedTriggerSource[16] = "none";

// One schedule fires at most once per wall-clock minute; the key is derived
// from the synced tm struct so it survives reboots and wraparounds.
static uint32_t      lastTriggeredMinuteKey = 0;
static unsigned long lastSchedTickMs        = 0;

void noteFeedTrigger(const char* src) {
  strncpy(lastFeedTriggerSource, src, sizeof(lastFeedTriggerSource) - 1);
  lastFeedTriggerSource[sizeof(lastFeedTriggerSource) - 1] = '\0';
}

// True once NTP has produced a believable epoch (> 2023-11-14). Same
// threshold used by /health and /telemetry for their time_synced flag.
bool timeIsSynced() {
  return time(nullptr) > 1700000000;
}

// Read the current Philippine-local wall clock. Returns false when the clock
// is not synced or getLocalTime() cannot produce a valid tm — callers must
// treat that as "scheduler idle", never as midnight.
bool getLocalClock(int& hour, int& minute, int& second, int& wday,
                   uint32_t& minuteKey) {
  if (!timeIsSynced()) return false;
  struct tm ti;
  if (!getLocalTime(&ti)) return false;
  hour   = ti.tm_hour;
  minute = ti.tm_min;
  second = ti.tm_sec;
  wday   = ti.tm_wday;                    // 0 = Sunday .. 6 = Saturday
  // Unique per-minute key across years: (year*366 + yday) days * 1440 + tod.
  minuteKey = ((uint32_t)ti.tm_year * 366u + (uint32_t)ti.tm_yday) * 1440u
            + (uint32_t)ti.tm_hour * 60u + (uint32_t)ti.tm_min;
  return true;
}

static bool feedScheduleValid(const FeedSchedule& s) {
  if (s.id[0] == '\0') return false;
  if (s.hour > 23 || s.minute > 59) return false;
  if (s.days_mask == 0 || s.days_mask > 127) return false;
  if (!isfinite(s.portion_grams) ||
      s.portion_grams < SCHEDULE_MIN_PORTION_G ||
      s.portion_grams > SCHEDULE_MAX_PORTION_G) return false;
  return true;
}

// Persist the schedule list to NVS namespace "coopsched". Same fail-closed
// policy as the command journal: when the default-NVS guard tripped at boot,
// nothing is written. Returns true only when NVS accepted the full blob.
bool storeFeedSchedules(const FeedSchedule* list, uint8_t count) {
  NvsGuardStatus nvsGuard;
  nvsGuardGetStatus(&nvsGuard);
  if (nvsGuard.initFailed) {
    logf(LOG_ERROR, "SCHED", "FAULT: default NVS init failed - schedule storage DISABLED");
    return false;
  }
  if (!schedulePrefs.begin("coopsched", false)) {
    logf(LOG_ERROR, "SCHED", "FAULT: Preferences.begin(coopsched) failed");
    return false;
  }
  const size_t blobBytes = (size_t)count * sizeof(FeedSchedule);
  const bool ok =
      schedulePrefs.putUChar("count", count) == 1 &&
      schedulePrefs.putBytes("sched", list, blobBytes) == blobBytes;
  schedulePrefs.end();
  if (!ok) {
    logf(LOG_ERROR, "SCHED", "NVS write FAILED - schedules kept in RAM only");
  }
  return ok;
}

// Load schedules from NVS at boot. Invalid/corrupt entries are dropped
// individually so one bad row cannot take down the whole schedule set.
void loadFeedSchedules() {
  memset(feedSchedules, 0, sizeof(feedSchedules));
  feedScheduleCount   = 0;
  feedSchedulesLoaded = false;

  NvsGuardStatus nvsGuard;
  nvsGuardGetStatus(&nvsGuard);
  if (nvsGuard.initFailed) {
    logf(LOG_ERROR, "SCHED", "FAULT: default NVS init failed - schedules DISABLED");
    return;
  }
  if (!schedulePrefs.begin("coopsched", true)) {
    logf(LOG_ERROR, "SCHED", "FAULT: Preferences.begin(coopsched) read failed - starting empty");
    feedSchedulesLoaded = true;
    return;
  }
  const uint8_t count = schedulePrefs.getUChar("count", 0);
  const size_t   bytes = schedulePrefs.getBytesLength("sched");
  if (count == 0) {
    schedulePrefs.end();
    feedSchedulesLoaded = true;
    logf(LOG_INFO, "SCHED", "no stored schedules - starting empty (healthy NVS)");
    return;
  }
  if (count > MAX_FEED_SCHEDULES || bytes != (size_t)count * sizeof(FeedSchedule)) {
    schedulePrefs.end();
    feedSchedulesLoaded = true;
    logf(LOG_WARN, "SCHED", "corrupt schedule blob (count=%u, bytes=%u) - starting empty",
         (unsigned)count, (unsigned)bytes);
    return;
  }

  FeedSchedule tmp[MAX_FEED_SCHEDULES];
  const size_t got = schedulePrefs.getBytes("sched", tmp, bytes);
  schedulePrefs.end();
  if (got != bytes) {
    feedSchedulesLoaded = true;
    logf(LOG_ERROR, "SCHED", "NVS read FAILED - starting empty");
    return;
  }

  uint8_t kept = 0;
  for (uint8_t i = 0; i < count; i++) {
    // Force NUL termination in case the blob was written by other firmware.
    tmp[i].id[SCHEDULE_ID_MAX_LEN]     = '\0';
    tmp[i].label[SCHEDULE_LABEL_MAX_LEN] = '\0';
    if (feedScheduleValid(tmp[i])) {
      feedSchedules[kept++] = tmp[i];
    } else {
      logf(LOG_WARN, "SCHED", "dropped invalid stored schedule %u (id=\"%s\")",
           (unsigned)i, tmp[i].id);
    }
  }
  feedScheduleCount   = kept;
  feedSchedulesLoaded = true;
  logf(LOG_INFO, "SCHED", ">> loaded %u/%u feeding schedules from NVS",
       (unsigned)kept, (unsigned)count);
}

// --- JSON helpers -----------------------------------------------------------

void schedulerAppendJson(JsonDocument& doc) {
  JsonArray arr = doc["schedules"].to<JsonArray>();
  for (uint8_t i = 0; i < feedScheduleCount; i++) {
    const FeedSchedule& s = feedSchedules[i];
    JsonObject o = arr.add<JsonObject>();
    o["id"]            = s.id;
    o["label"]         = s.label;
    o["hour"]          = (int)s.hour;
    o["minute"]        = (int)s.minute;
    o["days_mask"]     = (int)s.days_mask;
    o["portion_grams"] = (double)s.portion_grams;
    o["enabled"]       = s.enabled;
  }
}

uint8_t schedulerCount() {
  return feedScheduleCount;
}

const char* schedulerLastTriggerSource() {
  return lastFeedTriggerSource;
}

bool schedulerReplaceAll(const FeedSchedule* list, uint8_t count) {
  if (!storeFeedSchedules(list, count)) return false;
  memcpy(feedSchedules, list, sizeof(feedSchedules));
  feedScheduleCount   = count;
  feedSchedulesLoaded = true;
  logf(LOG_INFO, "SCHED", ">> schedule list updated via PUT /v1/schedules (%u entries)",
       (unsigned)count);
  return true;
}

// --- Scheduler execution -----------------------------------------------------

// Fire one matched schedule through the same feed_now path (requestFeed ->
// feedRequested -> FEED_DISPENSING) so every existing safety interlock still
// applies. lastTriggeredMinuteKey is claimed BEFORE the interlock checks so a
// skipped schedule cannot re-fire within the same minute.
static void fireScheduledFeed(const FeedSchedule& s, uint32_t minuteKey) {
  lastTriggeredMinuteKey = minuteKey;

  const char* skip = nullptr;
  char skipBuf[80];
  if (safetyEstopLatched()) {
    skip = "e-stop latched";
  } else if (safetyFeedState() != FEED_IDLE) {
    skip = "feed cycle active or fault";
  } else if (safetyWaterState() != WATER_IDLE) {
    skip = "water cycle active or fault";
  } else {
    char reason[64];
    if (requestFeed(reason, sizeof(reason))) {
      noteFeedTrigger("schedule");
      logf(LOG_INFO, "SCHED", ">> triggered schedule %s (%s) - %.1f g portion",
           s.id, s.label[0] != '\0' ? s.label : "-",
           (double)s.portion_grams);
      return;
    }
    snprintf(skipBuf, sizeof(skipBuf), "%s", reason);
    skip = skipBuf;
  }
  logf(LOG_INFO, "SCHED", "schedule %s skipped (%s)", s.id, skip);
}

// Called once per loop() pass; internally throttled to 1 Hz and gated on the
// NTP-synced clock. Never blocks — getLocalTime(0) only reads cached time.
void updateFeedScheduler(unsigned long now) {
  if (!feedSchedulesLoaded || feedScheduleCount == 0) {
    lastSchedTickMs = now;
    return;
  }
  if (now - lastSchedTickMs < 1000UL) return;   // check once per second
  lastSchedTickMs = now;

  int hour, minute, second, wday;
  uint32_t minuteKey;
  if (!getLocalClock(hour, minute, second, wday, minuteKey)) return;
  if (minuteKey == lastTriggeredMinuteKey) return;   // already fired this minute

  for (uint8_t i = 0; i < feedScheduleCount; i++) {
    const FeedSchedule& s = feedSchedules[i];
    if (!s.enabled) continue;
    if (s.hour != hour || s.minute != minute) continue;
    if (((s.days_mask >> wday) & 0x01) == 0) continue;
    fireScheduledFeed(s, minuteKey);
    return;   // at most one scheduled feed per minute
  }
}
