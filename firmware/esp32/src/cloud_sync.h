#pragma once
// ============================================================================
// Supabase REST sync (pinned Core 0 task) + cloud status reporting.
// ============================================================================

#include <Arduino.h>
#include "app_types.h"

// Owned by main.cpp; read by the cloud task to avoid hardware coupling.
bool wifiIsConnected();

struct CloudNetSnapshot {
  NetReportState get;
  NetReportState patch;
  NetReportState endpoint;
};

void cloudStartTask();
void supabaseTask(void* param);

// Endpoint-sync request flag (loopTask/event task -> cloud task).
void cloudRequestEndpointSync();
bool cloudConsumeEndpointSync();

// Synchronized copy for the status table.
CloudNetSnapshot cloudGetNetSnapshot();

// Optional BARE_BOARD_CLOUD_TEST boot banner + test PATCH/GET pair.
void runBareBoardCloudTest();
