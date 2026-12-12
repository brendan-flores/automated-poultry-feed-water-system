#pragma once
// ============================================================================
// FreeRTOS queue ownership and inter-task command/telemetry messaging.
// ============================================================================

#include <Arduino.h>
#include "app_types.h"

// Creates all five queues. Returns true when every queue was created.
bool ipcInit();
bool ipcReady();

// Submit a command to the main-loop dispatcher. emergency_stop goes to the
// dedicated estopQueue (drained first, still journaled and result-tracked).
bool submitCommandToLoop(const char* id, const char* type,
                         uint8_t origin = CMD_ORIGIN_CLOUD);

// Result reporting: loopTask -> cloud task.
bool sendCommandResult(const char* id, bool executed, const char* reason);
bool ipcSendCommandResultMsg(const CommandResult& r);
bool awaitCommandResult(const char* id, CommandResult* out);

// Cloud -> loop journal acknowledgment.
void sendJournalAck(const char* id, bool patchOk);

// Non-blocking queue helpers (loopTask/cloud consumers).
bool ipcTryReceiveEstop(CommandMsg& msg);
bool ipcConsumeEstopOverflow(CommandMsg& msg);
bool ipcTryReceiveAck(AckMsg& ack);
bool ipcTryReceiveCommand(CommandMsg& msg);
bool ipcTryReceiveResult(CommandResult& out, uint32_t timeoutMs);

// Replaceable single-slot telemetry snapshot (loopTask -> cloud task).
bool ipcOverwriteTelemetry(const SystemTelemetry& t);
bool ipcReceiveTelemetry(SystemTelemetry& out, uint32_t timeoutMs);
