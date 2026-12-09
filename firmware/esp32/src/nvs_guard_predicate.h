// ============================================================================
// NVS startup-guard predicates — pure, dependency-free logic shared by the
// firmware wrapper (nvs_guard.cpp) and the host-side unit test.
//
// These functions decide whether an esp_partition_erase_range() request is
// the AUTOMATIC whole-partition erase of the DEFAULT "nvs" partition that the
// Arduino core issues after nvs_flash_init() returns ESP_ERR_NVS_NO_FREE_PAGES
// or ESP_ERR_NVS_NEW_VERSION_FOUND. They contain no ESP-IDF types so the exact
// same code can be compiled and exercised on a host.
// ============================================================================
#pragma once

#include <stdint.h>
#include <string.h>

// Mirrors ESP_PARTITION_TYPE_DATA / ESP_PARTITION_SUBTYPE_DATA_NVS from
// esp_partition.h (kept as literals so this header stays host-compilable).
#define COOP_NVS_GUARD_TYPE_DATA        0x01u
#define COOP_NVS_GUARD_SUBTYPE_DATA_NVS 0x02u

// The protected partition is identified by its partition-table METADATA —
// type DATA, subtype NVS, exact label "nvs" — NOT by hard-coded flash
// geometry. The separate "journal" partition shares the NVS subtype but has
// a different label and is never matched. Geometry-independent on purpose:
// the guard must keep working if the table layout ever moves.
#define COOP_NVS_GUARD_DEFAULT_LABEL  "nvs"

namespace coopcmd {
namespace nvs_guard_pred {

inline bool labelIs(const char* label, const char* expected) {
  return label != nullptr && expected != nullptr && strcmp(label, expected) == 0;
}

// True only for the default NVS partition: type DATA, subtype DATA_NVS,
// label exactly "nvs". Address and size are deliberately NOT checked —
// identity comes from metadata, and the erase-range check below validates
// the request against the partition's actual runtime size.
inline bool isDefaultNvsPartition(uint32_t type, uint32_t subtype,
                                  const char* label) {
  return type == COOP_NVS_GUARD_TYPE_DATA &&
         subtype == COOP_NVS_GUARD_SUBTYPE_DATA_NVS &&
         labelIs(label, COOP_NVS_GUARD_DEFAULT_LABEL);
}

// True only when the erase request covers the ENTIRE partition
// (offset 0, length == the partition's actual size). Page- and
// sector-level NVS maintenance erases never satisfy this.
inline bool isWholePartitionErase(uint32_t eraseOffset, uint32_t eraseSize,
                                  uint32_t partitionSize) {
  return partitionSize != 0u && eraseOffset == 0u && eraseSize == partitionSize;
}

}  // namespace nvs_guard_pred
}  // namespace coopcmd
