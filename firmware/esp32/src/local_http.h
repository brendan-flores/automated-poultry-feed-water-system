#pragma once
// ============================================================================
// Local HTTP server (WebServer) and route handlers.
// Handlers run on loopTask via handleLocalHttpClient(); they are short and
// never touch actuators or perform blocking sensor acquisitions.
// ============================================================================

#include <Arduino.h>

void setupLocalHttpServer();
void handleLocalHttpClient();

void handleHealth();
void handleTelemetry();
void handlePostCommand();
void handleGetCommand();
void handlePair();
void handleGetSchedules();
void handlePutSchedules();
void handleStatus();
void handleNotFound();
