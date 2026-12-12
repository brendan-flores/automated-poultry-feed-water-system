#include <Arduino.h>
#include <string.h>

#include "command_ipc.h"
#include "logging.h"

static QueueHandle_t commandQueue   = nullptr;   // CommandMsg, loop consumes
static QueueHandle_t estopQueue     = nullptr;   // CommandMsg, loop consumes FIRST
static QueueHandle_t resultQueue    = nullptr;   // CommandResult, cloud consumes
static QueueHandle_t ackQueue       = nullptr;   // AckMsg, cloud -> loop
static QueueHandle_t telemetryQueue = nullptr;   // SystemTelemetry, len 1

// Emergency-stop overflow slot (single producer = cloud task, consumer =
// loopTask). Used only when estopQueue itself is full: the command ID is
// preserved and the command still goes through handleQueuedCommand() —
// journaling included — so no unjournaled path remains for estop.
static volatile bool estopOverflowPending = false;
static char          estopOverflowId[40];
static uint8_t       estopOverflowOrigin = 0;
// Guards the estopOverflowPending/estopOverflowId pair (producer: cloud task,
// consumer: loopTask). portENTER_CRITICAL is held only for a 40-byte copy.
static portMUX_TYPE  estopOverflowMux = portMUX_INITIALIZER_UNLOCKED;

bool ipcInit() {
  commandQueue   = xQueueCreate(COMMAND_QUEUE_LENGTH, sizeof(CommandMsg));
  estopQueue     = xQueueCreate(ESTOP_QUEUE_LENGTH, sizeof(CommandMsg));
  resultQueue    = xQueueCreate(RESULT_QUEUE_LENGTH, sizeof(CommandResult));
  ackQueue       = xQueueCreate(RESULT_QUEUE_LENGTH, sizeof(AckMsg));
  telemetryQueue = xQueueCreate(1, sizeof(SystemTelemetry));   // overwrite-style
  return commandQueue && estopQueue && resultQueue && ackQueue && telemetryQueue;
}

bool ipcReady() {
  return commandQueue && estopQueue && resultQueue && ackQueue && telemetryQueue;
}

// Submit a command to the main-loop dispatcher. emergency_stop goes to the
// dedicated estopQueue (drained before the normal queue, still journaled and
// result-tracked). If estopQueue is full the command ID moves to a single
// overflow slot — still journaled via handleQueuedCommand — so the physical
// stop is never silently lost and never bypasses tracking. Returns true when
// a CommandResult will be produced (estop always does).
bool submitCommandToLoop(const char* id, const char* type, uint8_t origin) {
  CommandMsg m;
  memset(&m, 0, sizeof(m));
  strncpy(m.id, id ? id : "", sizeof(m.id) - 1);
  strncpy(m.type, type ? type : "", sizeof(m.type) - 1);
  m.origin = origin;

  const bool isEstop = (strcmp(type, "emergency_stop") == 0);

  if (isEstop) {
    if (estopQueue && xQueueSend(estopQueue, &m, 0) == pdPASS) {
      return true;
    }
    // estopQueue full: preserve the ID in the overflow slot (critical section
    // so the flag/id pair is atomic vs. the loopTask consumer).
    portENTER_CRITICAL(&estopOverflowMux);
    strncpy(estopOverflowId, m.id, sizeof(estopOverflowId) - 1);
    estopOverflowId[sizeof(estopOverflowId) - 1] = '\0';
    estopOverflowOrigin = origin;
    estopOverflowPending = true;
    portEXIT_CRITICAL(&estopOverflowMux);
    logf(LOG_WARN, "NET", "estopQueue full - estop %s parked in overflow slot", id);
    return true;   // handleQueuedCommand will still produce a result
  }

  if (commandQueue && xQueueSend(commandQueue, &m, 0) == pdPASS) {
    return true;
  }

  logf(LOG_WARN, "NET", "command queue overflow - dropped %s id=%s", type, id);
  return false;
}

bool ipcSendCommandResultMsg(const CommandResult& r) {
  if (!resultQueue) return false;
  return xQueueSend(resultQueue, &r, 0) == pdPASS;
}

// Returns true when the result was actually queued — callers marking
// inFlight must only do so on true.
bool sendCommandResult(const char* id, bool executed, const char* reason) {
  if (!resultQueue || !id || id[0] == '\0') return false;
  CommandResult r;
  memset(&r, 0, sizeof(r));
  strncpy(r.id, id, sizeof(r.id) - 1);
  r.executed = executed;
  strncpy(r.reason, reason ? reason : "", sizeof(r.reason) - 1);
  // Drop on full: the journal still holds the result and will replay it when
  // the cloud task redelivers the still-pending command.
  return xQueueSend(resultQueue, &r, 0) == pdPASS;
}

// Tell the journal owner (loopTask) whether the Supabase PATCH succeeded.
void sendJournalAck(const char* id, bool patchOk) {
  if (!ackQueue || !id || id[0] == '\0') return;
  AckMsg a;
  memset(&a, 0, sizeof(a));
  strncpy(a.id, id, sizeof(a.id) - 1);
  a.patchOk = patchOk;
  xQueueSend(ackQueue, &a, 0);   // drop on full: entry stays unacknowledged,
                                 // retried via redelivery/journal_sync
}

// Wait for the dispatcher to report this command's result. Non-matching
// (stale) results are discarded — their commands remain 'pending' in Supabase
// and will be redelivered, where the journal replays the stored outcome.
bool awaitCommandResult(const char* id, CommandResult* out) {
  const uint32_t start = millis();
  for (;;) {
    CommandResult r;
    if (ipcTryReceiveResult(r, 50)) {
      if (strcmp(r.id, id) == 0) {
        *out = r;
        return true;
      }
      // stale result for a different command — drop it
    }
    if ((uint32_t)(millis() - start) >= COMMAND_RESULT_TIMEOUT_MS) {
      return false;
    }
  }
}

bool ipcTryReceiveEstop(CommandMsg& msg) {
  if (!estopQueue) return false;
  return xQueueReceive(estopQueue, &msg, 0) == pdPASS;
}

// Consume the single estop overflow slot, if one is pending. Fills msg with
// type "emergency_stop" and the preserved origin.
bool ipcConsumeEstopOverflow(CommandMsg& msg) {
  if (!estopOverflowPending) return false;
  portENTER_CRITICAL(&estopOverflowMux);
  estopOverflowPending = false;
  strncpy(msg.id, estopOverflowId, sizeof(msg.id) - 1);
  msg.id[sizeof(msg.id) - 1] = '\0';
  portEXIT_CRITICAL(&estopOverflowMux);
  memset(msg.type, 0, sizeof(msg.type));
  strncpy(msg.type, "emergency_stop", sizeof(msg.type) - 1);
  msg.origin = estopOverflowOrigin;
  return true;
}

bool ipcTryReceiveAck(AckMsg& ack) {
  if (!ackQueue) return false;
  return xQueueReceive(ackQueue, &ack, 0) == pdPASS;
}

bool ipcTryReceiveCommand(CommandMsg& msg) {
  if (!commandQueue) return false;
  return xQueueReceive(commandQueue, &msg, 0) == pdPASS;
}

bool ipcTryReceiveResult(CommandResult& out, uint32_t timeoutMs) {
  if (!resultQueue) return false;
  return xQueueReceive(resultQueue, &out, pdMS_TO_TICKS(timeoutMs)) == pdPASS;
}

bool ipcOverwriteTelemetry(const SystemTelemetry& t) {
  if (!telemetryQueue) return false;
  return xQueueOverwrite(telemetryQueue, &t) == pdPASS;
}

bool ipcReceiveTelemetry(SystemTelemetry& out, uint32_t timeoutMs) {
  if (!telemetryQueue) return false;
  return xQueueReceive(telemetryQueue, &out, pdMS_TO_TICKS(timeoutMs)) == pdPASS;
}
