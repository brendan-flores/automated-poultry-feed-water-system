// ============================================================================
// Host-side unit test for the NVS startup-guard erase predicate.
//
// Compiles nvs_guard_predicate.h (pure C++, no ESP-IDF dependency) and checks
// the exact blocking decision used by __wrap_esp_partition_erase_range:
//   BLOCK  <=>  isDefaultNvsPartition(type, subtype, label)
//            && isWholePartitionErase(eraseOffset, eraseSize, partition->size)
// (the caller additionally requires the guard to be armed; arming is covered
// by firmware review, not this predicate test).
//
// Partition identity is by METADATA (type/subtype/label) plus request shape —
// flash address and size are deliberately NOT part of identity, so the tests
// below prove the block still fires when the partition geometry changes.
//
// Build & run (MSVC):
//   cl /EHsc /W4 test\nvs_guard_predicate.cpp /Fe:nvs_guard_predicate_test.exe
//   nvs_guard_predicate_test.exe
// ============================================================================

// Host-only: under an Arduino/ESP32 build this translation unit is empty so a
// stray `pio test -e esp32dev` cannot introduce a duplicate main().
#ifndef ARDUINO

#include <cstdio>
#include <cstring>

#include "../src/nvs_guard_predicate.h"

using coopcmd::nvs_guard_pred::isDefaultNvsPartition;
using coopcmd::nvs_guard_pred::isWholePartitionErase;

static int failures = 0;

static void check(bool cond, const char* name) {
  if (cond) {
    std::printf("PASS  %s\n", name);
  } else {
    std::printf("FAIL  %s\n", name);
    failures++;
  }
}

// Mirrors __wrap_esp_partition_erase_range's decision: partition metadata +
// erase request evaluated against the partition's ACTUAL runtime size.
static bool wouldBlock(uint32_t type, uint32_t subtype, const char* label,
                       uint32_t partSize,
                       uint32_t eraseOffset, uint32_t eraseSize) {
  return isDefaultNvsPartition(type, subtype, label) &&
         isWholePartitionErase(eraseOffset, eraseSize, partSize);
}

int main() {
  // --- The automatic whole-partition erase of default NVS: BLOCK ---
  // Current table geometry (0x9000 / 0x5000).
  check(wouldBlock(0x01, 0x02, "nvs", 0x5000, 0, 0x5000) == true,
        "default nvs @0x9000/0x5000 + full erase -> BLOCK");
  // CHANGED GEOMETRY: same metadata, different address and size — must still
  // block, proving identity does not depend on hard-coded 0x9000/0x5000.
  check(wouldBlock(0x01, 0x02, "nvs", 0x6000, 0, 0x6000) == true,
        "default nvs @moved/0x6000 + full erase -> BLOCK (geometry-independent)");
  check(wouldBlock(0x01, 0x02, "nvs", 0x8000, 0, 0x8000) == true,
        "default nvs @moved/0x8000 + full erase -> BLOCK (geometry-independent)");

  // --- Partial / page-level erases of default NVS: FORWARD ---
  check(wouldBlock(0x01, 0x02, "nvs", 0x5000, 0, 0x1000) == false,
        "default nvs + first-page erase (0,0x1000) -> FORWARD");
  check(wouldBlock(0x01, 0x02, "nvs", 0x5000, 0x1000, 0x1000) == false,
        "default nvs + mid-partition page erase (0x1000,0x1000) -> FORWARD");
  check(wouldBlock(0x01, 0x02, "nvs", 0x5000, 0, 0x4000) == false,
        "default nvs + partial-length erase (0,0x4000) -> FORWARD");
  check(wouldBlock(0x01, 0x02, "nvs", 0x5000, 0x1000, 0x4000) == false,
        "default nvs + tail partial erase -> FORWARD");

  // --- The separate "journal" partition (subtype nvs): FORWARD even for a
  //     whole-partition erase — label is the discriminator ---
  check(wouldBlock(0x01, 0x02, "journal", 0x1F000, 0, 0x1F000) == false,
        "journal partition + full erase -> FORWARD");
  check(wouldBlock(0x01, 0x02, "journal", 0x1F000, 0, 0x1000) == false,
        "journal partition + page erase -> FORWARD");

  // --- Other data partitions in the table: FORWARD ---
  check(wouldBlock(0x01, 0x04, "nvs_keys", 0x1000, 0, 0x1000) == false,
        "nvs_keys partition + full erase -> FORWARD");
  check(wouldBlock(0x01, 0x00, "otadata", 0x2000, 0, 0x2000) == false,
        "otadata partition + full erase -> FORWARD");
  check(wouldBlock(0x01, 0x03, "coredump", 0x10000, 0, 0x10000) == false,
        "coredump partition + full erase -> FORWARD");
  check(wouldBlock(0x01, 0x82, "spiffs", 0x160000, 0, 0x160000) == false,
        "spiffs partition + full erase -> FORWARD");

  // --- Identity checks on partition metadata ---
  check(isDefaultNvsPartition(0x01, 0x02, "nvs") == true,
        "identity: DATA/NVS/'nvs' -> true");
  check(isDefaultNvsPartition(0x01, 0x02, "NVS") == false,
        "identity: wrong label case -> false");
  check(isDefaultNvsPartition(0x01, 0x02, "nvs_keys") == false,
        "identity: different NVS-subtype label -> false");
  check(isDefaultNvsPartition(0x01, 0x02, nullptr) == false,
        "identity: null label -> false");
  check(isDefaultNvsPartition(0x00, 0x02, "nvs") == false,
        "identity: app type -> false");
  check(isDefaultNvsPartition(0x01, 0x01, "nvs") == false,
        "identity: wrong subtype -> false");
  check(isDefaultNvsPartition(0x01, 0x04, "nvs_keys") == false,
        "identity: nvs_keys subtype -> false");

  // --- Whole-partition edge cases ---
  check(isWholePartitionErase(0, 0x5000, 0x5000) == true,
        "whole erase: (0, size) -> true");
  check(isWholePartitionErase(0, 0x5000, 0) == false,
        "whole erase: zero-size partition -> false");
  check(isWholePartitionErase(4, 0x5000, 0x5000) == false,
        "whole erase: nonzero offset -> false");
  check(isWholePartitionErase(0, 0x4FFF, 0x5000) == false,
        "whole erase: one byte short -> false");
  check(isWholePartitionErase(0, 0x5001, 0x5000) == false,
        "whole erase: one byte over -> false");

  if (failures == 0) {
    std::printf("\nALL TESTS PASSED\n");
    return 0;
  }
  std::printf("\n%d TEST(S) FAILED\n", failures);
  return 1;
}

#endif // ARDUINO
