#pragma once
// ============================================================================
// Persistent command journal (NVS "coopcmd"): at-most-once dedup +
// uncertain-outcome recovery. Mutated by loopTask only.
// ============================================================================

#include <Arduino.h>
#include "app_types.h"

void loadCommandJournal();
bool storeCommandJournal();
bool journalIsLoaded();

int journalFind(const char* id);
int journalAlloc(bool forEstop);
JournalEntry* journalAt(int idx);
void journalMarkAcked(const char* id, bool patchOk);

// Emit one bounded batch of unacknowledged results + the status sentinel.
void emitJournalSyncBatch();

// Sentinel CommandResult.id used by journal_sync batches.
const char* journalSyncStatusId();
