#include <Arduino.h>
#include <Preferences.h>
#include <string.h>

#include "command_journal.h"
#include "command_ipc.h"
#include "logging.h"
#include "nvs_guard.h"

// Sentinel CommandResult.id used by journal_sync batches to report how many
// entries remain unacknowledged (reason = decimal count). Never PATCHed.
static const char* JOURNAL_SYNC_STATUS_ID = "__SYNC_STATUS__";

static JournalEntry commandJournal[JOURNAL_MAX_ENTRIES];
static bool         journalLoaded  = false;
static Preferences  journalPrefs;

const char* journalSyncStatusId() {
  return JOURNAL_SYNC_STATUS_ID;
}

bool journalIsLoaded() {
  return journalLoaded;
}

// Persist the journal blob. Returns true only when NVS accepted the full
// write — callers must not claim durable journaling on false.
bool storeCommandJournal() {
  if (!journalLoaded) return false;
  size_t written = journalPrefs.putBytes("journal", commandJournal, sizeof(commandJournal));
  if (written != sizeof(commandJournal)) {
    logf(LOG_ERROR, "JOURNAL", "NVS write FAILED (%u/%u bytes)",
         (unsigned)written, (unsigned)sizeof(commandJournal));
    return false;
  }
  return true;
}

void loadCommandJournal() {
  memset(commandJournal, 0, sizeof(commandJournal));
  journalLoaded = false;

  // Default-NVS startup guard: when boot-time nvs_flash_init() failed, the
  // journal namespace cannot be trusted — do NOT read or write it. Leaving
  // journalLoaded=false makes storeCommandJournal() fail closed: ordinary
  // journaled commands are rejected, while estop still runs and reports an
  // honest "not durably recorded" outcome.
  NvsGuardStatus nvsGuard;
  nvsGuardGetStatus(&nvsGuard);
  if (nvsGuard.initFailed) {
    logf(LOG_ERROR, "JOURNAL", "FAULT: default NVS init failed (err=0x%04x, count=%lu) - journal DISABLED",
         (unsigned)nvsGuard.initError, (unsigned long)nvsGuard.initErrorCount);
    return;
  }

  // begin() itself is fallible (NVS open/commit path): a false return is a
  // storage error, NOT an empty journal — keep the two distinguishable.
  if (!journalPrefs.begin("coopcmd", false)) {
    logf(LOG_ERROR, "JOURNAL", "FAULT: Preferences.begin(coopcmd) failed - journal DISABLED");
    return;
  }

  size_t bytes = journalPrefs.getBytesLength("journal");
  if (bytes == sizeof(commandJournal)) {
    journalPrefs.getBytes("journal", commandJournal, sizeof(commandJournal));
    logf(LOG_INFO, "JOURNAL", ">> loaded command journal");
  } else if (bytes > 0) {
    // Partial/corrupt blob: discard rather than trust half-written state.
    logf(LOG_WARN, "JOURNAL", "corrupt journal blob (%u bytes) - starting empty",
         (unsigned)bytes);
  } else {
    // bytes == 0 after a SUCCESSFUL begin(): the key is genuinely absent
    // (first boot or erased namespace) — distinct from any storage error.
    logf(LOG_INFO, "JOURNAL", "no stored journal - starting empty (healthy NVS)");
  }
  // inFlight is RAM-only reconciliation state — always clear on boot so a
  // mid-sync crash cannot wedge entries in the emitted-but-unacked state.
  for (uint8_t i = 0; i < JOURNAL_MAX_ENTRIES; i++) {
    commandJournal[i].inFlight = 0;
  }
  // Crash recovery: EXECUTING means actuation may or may not have happened —
  // convert to OUTCOME_UNCERTAIN so the stored failure is replayed on
  // redelivery/sync and the physical operation is NEVER re-executed.
  // RESULT_PENDING_ACK entries keep their known result and are reconciled by
  // the journal_sync mechanism after reconnect.
  bool fixed = false;
  for (uint8_t i = 0; i < JOURNAL_MAX_ENTRIES; i++) {
    if (commandJournal[i].id[0] == '\0') continue;
    if (commandJournal[i].state == JOURNAL_EXECUTING) {
      commandJournal[i].state = JOURNAL_OUTCOME_UNCERTAIN;
      commandJournal[i].executed = 0;
      strncpy(commandJournal[i].reason, "interrupted by reboot - outcome uncertain", sizeof(commandJournal[i].reason) - 1);
      fixed = true;
    }
  }
  if (fixed) storeCommandJournal();
  journalLoaded = true;
}

int journalFind(const char* id) {
  if (!id || id[0] == '\0') return -1;
  for (uint8_t i = 0; i < JOURNAL_MAX_ENTRIES; i++) {
    if (commandJournal[i].id[0] != '\0' &&
        strncmp(commandJournal[i].id, id, sizeof(commandJournal[i].id)) == 0) {
      return (int)i;
    }
  }
  return -1;
}

JournalEntry* journalAt(int idx) {
  if (idx < 0 || idx >= (int)JOURNAL_MAX_ENTRIES) return nullptr;
  return &commandJournal[idx];
}

// Slot range a command type may allocate from. Ordinary commands are confined
// to [0, JOURNAL_ORDINARY_SLOTS); emergency_stop may use the whole array so
// the reserved tail is only reachable by estop.
static uint8_t journalSlotLimit(bool forEstop) {
  return forEstop ? JOURNAL_MAX_ENTRIES : JOURNAL_ORDINARY_SLOTS;
}

// Find a free slot: prefer a never-used (empty) slot, else reuse an
// ACKNOWLEDGED entry within the allowed range. EXECUTING /
// RESULT_PENDING_ACK / OUTCOME_UNCERTAIN entries are NEVER evicted — their
// Supabase rows may still be pending.
int journalAlloc(bool forEstop) {
  const uint8_t limit = journalSlotLimit(forEstop);
  for (uint8_t i = 0; i < limit; i++) {
    if (commandJournal[i].id[0] == '\0') return (int)i;
  }
  for (uint8_t i = 0; i < limit; i++) {
    if (commandJournal[i].state == JOURNAL_ACKNOWLEDGED) {
      memset(&commandJournal[i], 0, sizeof(commandJournal[i]));
      return (int)i;
    }
  }
  return -1;   // allowed region full of unacknowledged entries
}

// Cloud -> loop ack handler (journal owner = loopTask only). A confirmed
// Supabase update transitions the entry to ACKNOWLEDGED (evictable). An
// unconfirmed PATCH clears inFlight so the entry is re-emitted by the next
// journal_sync — it stays RESULT_PENDING_ACK / OUTCOME_UNCERTAIN.
void journalMarkAcked(const char* id, bool patchOk) {
  if (!id || id[0] == '\0') return;
  int idx = journalFind(id);
  if (idx < 0) return;
  JournalEntry& e = commandJournal[idx];
  e.inFlight = 0;
  if (patchOk &&
      (e.state == JOURNAL_RESULT_PENDING_ACK || e.state == JOURNAL_OUTCOME_UNCERTAIN)) {
    e.state = JOURNAL_ACKNOWLEDGED;
    if (!storeCommandJournal()) {
      logf(LOG_WARN, "JOURNAL", "ack persist failed for %s (RAM state kept)", id);
    } else {
      logf(LOG_DEBUG, "JOURNAL", "command %s acknowledged by Supabase", id);
    }
  }
}

// Emit one bounded batch of unacknowledged journal results for cloud
// reconciliation, then a sentinel status message carrying the count of
// entries STILL unacknowledged (including in-flight ones). Entries already
// emitted-but-unacked (inFlight) are skipped so the same result is never
// submitted twice concurrently; failed acks clear inFlight for the next
// journal_sync cycle.
void emitJournalSyncBatch() {
  uint8_t emitted = 0;
  uint8_t remaining = 0;
  for (uint8_t i = 0; i < JOURNAL_MAX_ENTRIES; i++) {
    JournalEntry& e = commandJournal[i];
    if (e.id[0] == '\0') continue;
    const bool unacked = (e.state == JOURNAL_RESULT_PENDING_ACK ||
                          e.state == JOURNAL_OUTCOME_UNCERTAIN);
    if (!unacked) continue;
    remaining++;
    if (!e.inFlight && emitted < RESULT_QUEUE_LENGTH &&
        sendCommandResult(e.id, e.executed != 0, e.reason)) {
      e.inFlight = 1;
      emitted++;
    }
  }

  // Sentinel: tells the cloud task how many entries remain unacknowledged
  // after this batch. remaining==0 => reconciliation cycle complete.
  CommandResult s;
  memset(&s, 0, sizeof(s));
  strncpy(s.id, JOURNAL_SYNC_STATUS_ID, sizeof(s.id) - 1);
  s.executed = false;
  snprintf(s.reason, sizeof(s.reason), "%u", (unsigned)remaining);
  ipcSendCommandResultMsg(s);

  if (emitted > 0 || remaining > 0) {
    logf(LOG_DEBUG, "JOURNAL", "sync batch: emitted %u, %u unacked",
         emitted, remaining);
  }
}
