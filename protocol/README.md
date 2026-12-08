# CoopControl Stage 1A — Host-Only Command Protocol

Canonical serialization and digest helpers for the local-first command
protocol. Host-side only: no ESP32, NVS, GPIO, HTTP, or Supabase code.

## Layout

- `cpp/coop_protocol.hpp` — C++17 header-only implementation (CRC-32,
  SHA-256 wrapper, CCREQ1/CCACK1 builders and strict parsers).
- `cpp/sha256.hpp` — SHA-256 built on Jeffrey Walton's public-domain
  reference block function (noloader/SHA-Intrinsics).
- `cpp/test/main.cpp` — host unit tests.
- `cpp/run_tests.bat` — builds and runs the C++ tests with MSVC.
- `test-vectors/golden_vectors.json` — single source of truth for the
  approved golden vectors, shared by the C++ and Dart test suites.
- `../../coopcontrol/lib/core/protocol/coop_protocol.dart` — Dart
  implementation (uses package:crypto for SHA-256).
- `../../coopcontrol/test/core/protocol/coop_protocol_test.dart` — Dart
  tests (`flutter test` from `coopcontrol/`).

## Wire format

Preimages are UTF-8/ASCII, LF-separated `name=value` lines under a
`CCREQ1`/`CCACK1` magic line, with no trailing newline. Field order and
names are fixed; see the builders in each implementation. The Dart and C++
implementations must produce byte-identical preimages; both test suites
assert against `test-vectors/golden_vectors.json`.

Note: Dart `int` is signed 64-bit, so decimal fields are limited to
int64 range on the Dart side (all protocol-realistic values — unix
seconds, grant serials, sequences — are far below this).
