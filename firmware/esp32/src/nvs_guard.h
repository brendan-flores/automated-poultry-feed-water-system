// ============================================================================
// Default-NVS startup guard (Stage 1C-Precondition)
//
// Linker-wrapped safeguards around the Arduino-ESP32 3.3.12 core's automatic
// NVS recovery path. Enabled via:
//   -Wl,--wrap=nvs_flash_init -Wl,--wrap=esp_partition_erase_range
//
// Behaviour:
//   * __wrap_nvs_flash_init calls the real nvs_flash_init(), preserves its
//     exact esp_err_t return value, and records every non-ESP_OK result.
//     ESP_ERR_NVS_NO_FREE_PAGES / ESP_ERR_NVS_NEW_VERSION_FOUND additionally
//     ARM the erase guard (these are the two errors for which the Arduino
//     core automatically erases the whole default NVS partition).
//   * __wrap_esp_partition_erase_range forwards every request unchanged to
//     the real driver EXCEPT the single exact whole-partition erase of the
//     default "nvs" partition issued while the guard is armed. That request
//     is refused with ESP_ERR_INVALID_STATE so the Arduino fallback aborts
//     instead of destroying NVS contents.
//   * Page/sector-level NVS maintenance erases are never blocked.
//   * There is NO runtime bypass: the firmware exposes no command or API that
//     erases the whole default NVS partition. Recovery requires re-flashing
//     or an out-of-band maintenance procedure outside this guard.
//
// Guard state is shared across tasks/cores and is protected by a portMUX
// critical section — volatile alone is not a synchronization mechanism.
// ============================================================================
#pragma once

#include <stdint.h>
#include <stdbool.h>
#include <esp_err.h>

typedef struct {
  bool      initFailed;         // last nvs_flash_init() result != ESP_OK
  esp_err_t initError;          // most recent non-ESP_OK init error (sticky)
  uint32_t  initErrorCount;     // total non-ESP_OK init results this boot
  bool      eraseFallbackArmed; // a trigger init error armed the guard
  bool      eraseBlocked;       // >=1 automatic whole-partition erase refused
} NvsGuardStatus;

// Snapshot the guard state. Safe to call from any task.
void nvsGuardGetStatus(NvsGuardStatus* out);
