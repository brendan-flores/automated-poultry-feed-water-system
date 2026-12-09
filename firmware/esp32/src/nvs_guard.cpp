// ============================================================================
// Default-NVS startup guard implementation — see nvs_guard.h for the contract.
//
// The __wrap_/__real_ symbols below are resolved by the linker via
// -Wl,--wrap=nvs_flash_init -Wl,--wrap=esp_partition_erase_range (see
// platformio.ini). They MUST keep C linkage: the callers live in prebuilt
// ESP-IDF / Arduino-core objects whose references are unmangled.
// ============================================================================
#include "nvs_guard.h"
#include "nvs_guard_predicate.h"

#include <nvs_flash.h>
#include <esp_partition.h>
#include <esp_err.h>
#include <esp_log.h>
#include <freertos/FreeRTOS.h>

extern "C" {
esp_err_t __real_nvs_flash_init(void);
esp_err_t __real_esp_partition_erase_range(const esp_partition_t* partition,
                                           size_t offset, size_t size);
esp_err_t __wrap_nvs_flash_init(void);
esp_err_t __wrap_esp_partition_erase_range(const esp_partition_t* partition,
                                           size_t offset, size_t size);
}

static const char* TAG = "nvs_guard";

// Guard state — shared across tasks/cores. Every access is inside the
// sGuardMux critical section; plain (non-atomic, non-volatile) fields are
// correct because the lock provides the synchronization.
typedef struct {
  bool      initFailed;
  esp_err_t initError;
  uint32_t  initErrorCount;
  bool      eraseArmed;
  bool      eraseBlocked;
} GuardState;

static GuardState   sState;
static portMUX_TYPE sGuardMux = portMUX_INITIALIZER_UNLOCKED;

extern "C" esp_err_t __wrap_nvs_flash_init(void) {
  const esp_err_t err = __real_nvs_flash_init();

  bool isTrigger = false;
  if (err != ESP_OK) {
    isTrigger = (err == ESP_ERR_NVS_NO_FREE_PAGES ||
                 err == ESP_ERR_NVS_NEW_VERSION_FOUND);
    portENTER_CRITICAL(&sGuardMux);
    sState.initFailed     = true;
    sState.initError      = err;
    sState.initErrorCount++;
    if (isTrigger) {
      sState.eraseArmed = true;
    }
    portEXIT_CRITICAL(&sGuardMux);
    if (isTrigger) {
      ESP_LOGE(TAG, "nvs_flash_init failed: %s - automatic erase fallback ARMED (will be blocked)",
               esp_err_to_name(err));
    } else {
      ESP_LOGE(TAG, "nvs_flash_init failed: %s", esp_err_to_name(err));
    }
  } else {
    portENTER_CRITICAL(&sGuardMux);
    sState.initFailed = false;   // last result healthy
    portEXIT_CRITICAL(&sGuardMux);
  }
  return err;              // exact esp_err_t preserved for the caller
}

extern "C" esp_err_t __wrap_esp_partition_erase_range(
    const esp_partition_t* partition, size_t offset, size_t size) {
  // Identity by partition-table metadata + whole-partition request shape;
  // the length must equal THIS partition's actual runtime size.
  const bool isAutoEraseTarget =
      partition != nullptr &&
      coopcmd::nvs_guard_pred::isDefaultNvsPartition(
          partition->type, partition->subtype, partition->label) &&
      coopcmd::nvs_guard_pred::isWholePartitionErase(
          (uint32_t)offset, (uint32_t)size, partition->size);

  bool   blocked  = false;
  esp_err_t armedErr = ESP_OK;
  if (isAutoEraseTarget) {
    portENTER_CRITICAL(&sGuardMux);
    if (sState.eraseArmed) {
      sState.eraseBlocked = true;
      blocked   = true;
      armedErr  = sState.initError;
    }
    portEXIT_CRITICAL(&sGuardMux);
  }

  if (blocked) {
    ESP_LOGE(TAG,
             "BLOCKED whole-partition erase of default NVS partition "
             "(type=0x%02x sub=0x%02x label='%s' part=0x%lx+0x%lx erase=0x%lx+0x%lx) "
             "armed by nvs_flash_init error 0x%x",
             (unsigned)partition->type, (unsigned)partition->subtype,
             partition->label ? partition->label : "(null)",
             (unsigned long)partition->address, (unsigned long)partition->size,
             (unsigned long)offset, (unsigned long)size,
             (unsigned)armedErr);
    return ESP_ERR_INVALID_STATE;
  }

  // Every other erase — page-level NVS maintenance, other partitions,
  // unrelated requests — forwards unchanged. There is intentionally no
  // bypass: the automatic-erase guard has no runtime override.
  return __real_esp_partition_erase_range(partition, offset, size);
}

void nvsGuardGetStatus(NvsGuardStatus* out) {
  if (out == nullptr) return;
  portENTER_CRITICAL(&sGuardMux);
  out->initFailed         = sState.initFailed;
  out->initError          = sState.initError;
  out->initErrorCount     = sState.initErrorCount;
  out->eraseFallbackArmed = sState.eraseArmed;
  out->eraseBlocked       = sState.eraseBlocked;
  portEXIT_CRITICAL(&sGuardMux);
}
