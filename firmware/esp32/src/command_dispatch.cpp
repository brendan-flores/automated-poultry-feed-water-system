#include <Arduino.h>
#include <string.h>

#include "command_dispatch.h"
#include "command_ipc.h"
#include "command_journal.h"
#include "safety_fsm.h"
#include "logging.h"

static LocalCommandRecord localCmdCache[LOCAL_CMD_CACHE_SIZE];
static uint8_t           localCmdCacheNext = 0;

static const char* commandOriginName(uint8_t origin) {
  switch (origin) {
    case CMD_ORIGIN_LOCAL:  return "LOCAL";
    case CMD_ORIGIN_SERIAL: return "SERIAL";
    default:                return "CLOUD";
  }
}

void localCmdCacheInit() {
  memset(localCmdCache, 0, sizeof(localCmdCache));
  localCmdCacheNext = 0;
}

int localCommandFind(const char* id) {
  if (!id || id[0] == '\0') return -1;
  for (uint8_t i = 0; i < LOCAL_CMD_CACHE_SIZE; i++) {
    if (localCmdCache[i].id[0] != '\0' &&
        strcmp(localCmdCache[i].id, id) == 0) {
      return i;
    }
  }
  return -1;
}

static LocalCommandRecord& localCommandSlot(const char* id) {
  int found = localCommandFind(id);
  if (found >= 0) return localCmdCache[found];
  LocalCommandRecord& slot = localCmdCache[localCmdCacheNext];
  localCmdCacheNext = (localCmdCacheNext + 1) % LOCAL_CMD_CACHE_SIZE;
  memset(&slot, 0, sizeof(slot));
  strncpy(slot.id, id, sizeof(slot.id) - 1);
  return slot;
}

bool getLocalCommandRecord(const char* id, LocalCommandRecord& out) {
  const int found = localCommandFind(id);
  if (found < 0) return false;
  out = localCmdCache[found];
  return true;
}

// Handle one queued command end-to-end: dedup check -> journal EXECUTING ->
// execute -> journal RESULT_PENDING_ACK -> report. At-most-once for actuating
// commands; the entry only becomes evictable after Supabase acknowledges.
void handleQueuedCommand(const CommandMsg& msg) {
  if (msg.origin == CMD_ORIGIN_LOCAL) {
    if (localCommandFind(msg.id) >= 0) {
      logf(LOG_DEBUG, "CMD", "duplicate local id=%s -> cached outcome", msg.id);
      return;
    }
    LocalCommandRecord& record = localCommandSlot(msg.id);
    logf(LOG_INFO, "CMD", ">> cmd %s id=%s origin=LOCAL received", msg.type, msg.id);
    strncpy(record.type, msg.type, sizeof(record.type) - 1);
    record.state[0] = '\0';
    record.executed = false;
    record.reason[0] = '\0';
    record.updatedMs = millis();
    strncpy(record.state, "accepted", sizeof(record.state) - 1);

    char reason[64];
    bool executed = executeCommandType(msg.type, reason, sizeof(reason));
    strncpy(record.state, executed ? "executed" : "rejected", sizeof(record.state) - 1);
    record.executed = executed;
    strncpy(record.reason, reason, sizeof(record.reason) - 1);
    record.updatedMs = millis();
    logf(executed ? LOG_INFO : LOG_WARN, "CMD",
         ">> local %s id=%s -> %s (%s)", msg.type, msg.id,
         record.state, record.reason);
    return;
  }

  // Control message (not a hardware command, never journaled): emit one
  // bounded batch of unacknowledged journal results + status sentinel.
  if (strcmp(msg.type, "journal_sync") == 0) {
    emitJournalSyncBatch();
    return;
  }

  const bool hasId = (msg.id[0] != '\0');
  const bool isEstop = (strcmp(msg.type, "emergency_stop") == 0);
  logf(LOG_INFO, "CMD", ">> cmd %s id=%s origin=%s received",
       msg.type, hasId ? msg.id : "-", commandOriginName(msg.origin));

  // Duplicate delivery (PATCH failed earlier, poll overlap, path switch):
  // replay the stored result WITHOUT repeating the physical operation.
  if (hasId) {
    int found = journalFind(msg.id);
    if (found >= 0) {
      const JournalEntry* e = journalAt(found);
      if (e) {
        sendCommandResult(e->id, e->executed != 0, e->reason);
        logf(LOG_INFO, "CMD", ">> duplicate %s id=%s -> replayed stored result (%s)",
             msg.type, msg.id, e->executed ? "done" : "failed");
      }
      return;
    }
  }

  char reason[64];
  bool executed = false;

  if (hasId) {
    int slot = journalAlloc(isEstop);
    if (slot < 0) {
      if (isEstop) {
        // SAFETY EXCEPTION: journal storage exhausted — physical stop still
        // happens, and the outcome is reported honestly as unjournaled.
        emergencyStop();
        sendCommandResult(msg.id, true,
          "executed; journal storage exhausted - outcome not durably recorded");
        logf(LOG_ERROR, "CMD", ">> ESTOP %s executed unjournaled (journal full)", msg.id);
        return;
      }
      sendCommandResult(msg.id, false, "command journal full of unacknowledged entries");
      logf(LOG_WARN, "CMD", "journal full - rejected %s id=%s", msg.type, msg.id);
      return;
    }
    JournalEntry* ep = journalAt(slot);
    if (!ep) return;
    JournalEntry& e = *ep;
    strncpy(e.id, msg.id, sizeof(e.id) - 1);
    e.state = JOURNAL_EXECUTING;
    e.executed = 0;
    e.inFlight = 0;
    e.reason[0] = '\0';

    // EXECUTING must be durable BEFORE any hardware action. If NVS fails:
    // ordinary commands are refused (at-most-once cannot be guaranteed);
    // estop still executes with an honest unjournaled result.
    if (!storeCommandJournal()) {
      if (isEstop) {
        emergencyStop();
        e.state = JOURNAL_RESULT_PENDING_ACK;
        e.executed = 1;
        // Report honestly: distinguish "journal never loaded" (NVS guard /
        // begin failure) from a mid-session write failure. Neither claims
        // durable persistence.
        strncpy(e.reason,
                journalIsLoaded()
                    ? "executed; journal persistence failure - not durably recorded"
                    : "executed; journal unavailable (NVS fault) - not durably recorded",
                sizeof(e.reason) - 1);
        sendCommandResult(e.id, true, e.reason);
        logf(LOG_ERROR, "CMD", ">> ESTOP %s executed; %s", msg.id,
             journalIsLoaded() ? "NVS persistence failed" : "journal unavailable (NVS fault)");
        return;
      }
      memset(&e, 0, sizeof(e));   // drop the unpersisted record entirely
      sendCommandResult(msg.id, false, "journal persistence failure");
      logf(LOG_ERROR, "CMD", "NVS failure - rejected %s id=%s", msg.type, msg.id);
      return;
    }

    executed = executeCommandType(msg.type, reason, sizeof(reason));

    e.state = JOURNAL_RESULT_PENDING_ACK;
    e.executed = executed ? 1 : 0;
    strncpy(e.reason, reason, sizeof(e.reason) - 1);
    if (!storeCommandJournal()) {
      logf(LOG_WARN, "JOURNAL", "result persist failed for %s (RAM state kept)", msg.id);
    }
    sendCommandResult(e.id, executed, e.reason);
    logf(executed ? LOG_INFO : LOG_WARN, "CMD", ">> %s id=%s -> %s (%s)",
         msg.type, msg.id, executed ? "done" : "failed", reason);
  } else {
    // Sources without a durable ID execute without journaling. When the
    // journal could not be loaded (NVS guard / begin failure) the dedup store
    // cannot be trusted: refuse ordinary unjournaled commands rather than
    // actuating without any record. emergency_stop is exempt — safety always
    // wins, and its outcome is still reported/logged.
    if (!journalIsLoaded() && !isEstop) {
      logf(LOG_WARN, "CMD", "journal unavailable - rejected unjournaled %s", msg.type);
      return;
    }
    executed = executeCommandType(msg.type, reason, sizeof(reason));
    logf(executed ? LOG_INFO : LOG_WARN, "CMD", ">> unjournaled %s -> %s (%s)",
         msg.type, executed ? "done" : "failed", reason);
  }
}

// Drain queues every loop() pass, in priority order:
//   1. estopQueue       - emergency stops jump ahead of ordinary commands
//   2. estop overflow   - estop that arrived while estopQueue was full (ID kept)
//   3. ackQueue         - cloud PATCH acknowledgments -> journal state updates
//   4. commandQueue     - ordinary journaled commands
// Every estop still passes through handleQueuedCommand() — journaled and
// result-tracked; there is no unjournaled estop path.
void processCommandQueue() {
  CommandMsg msg;
  while (ipcTryReceiveEstop(msg)) {
    handleQueuedCommand(msg);
  }
  if (ipcConsumeEstopOverflow(msg)) {
    handleQueuedCommand(msg);
  }
  AckMsg ack;
  while (ipcTryReceiveAck(ack)) {
    journalMarkAcked(ack.id, ack.patchOk);
  }
  while (ipcTryReceiveCommand(msg)) {
    handleQueuedCommand(msg);
  }
}
