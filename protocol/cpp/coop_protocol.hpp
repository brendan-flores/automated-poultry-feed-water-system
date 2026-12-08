// coop_protocol.hpp - Host-side CoopControl local command protocol (Stage 1A).
//
// Canonical serialization for CCREQ1 (command request) and CCACK1
// (command acknowledgment) preimages, plus CRC-32/ISO-HDLC and SHA-256
// helpers. This header is platform-independent C++17 and performs no I/O,
// no hardware access, and no ESP32/mbedTLS dependency, so it can be unit
// tested on a development computer.
//
// Wire rules (normative):
//   - UTF-8, LF line endings, no trailing newline.
//   - "CCREQ1\n" / "CCACK1\n" magic line, then one "name=value" line per
//     field in the fixed order documented below.
//   - All values are lowercase canonical forms: RFC 4122 lowercase UUID,
//     lowercase hex, or canonical decimal integers (no leading zeros).
#pragma once

#include <array>
#include <cstdint>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>

#include "sha256.hpp"

namespace coopproto {

// ---------------------------------------------------------------------------
// CRC-32/ISO-HDLC (polynomial 0x04C11DB7, reflected, init 0xFFFFFFFF,
// xorout 0xFFFFFFFF). Check value: crc32("123456789") == 0xCBF43926.
// ---------------------------------------------------------------------------

inline uint32_t crc32IsoHdlc(const void* data, size_t len) {
    // Thread-safe immutable table: magic-static initialization runs once.
    static const std::array<uint32_t, 256> table = [] {
        std::array<uint32_t, 256> t{};
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t c = i;
            for (int k = 0; k < 8; k++) {
                c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            }
            t[i] = c;
        }
        return t;
    }();
    uint32_t crc = 0xFFFFFFFFu;
    const auto* p = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < len; i++) {
        crc = table[(crc ^ p[i]) & 0xFF] ^ (crc >> 8);
    }
    return crc ^ 0xFFFFFFFFu;
}

inline uint32_t crc32IsoHdlc(std::string_view data) {
    return crc32IsoHdlc(data.data(), data.size());
}

inline std::string crc32IsoHdlcHex(std::string_view data) {
    static const char* kHex = "0123456789abcdef";
    const uint32_t crc = crc32IsoHdlc(data);
    std::string out(8, '0');
    for (int i = 0; i < 4; i++) {
        const uint8_t b = uint8_t(crc >> (24 - i * 8));
        out[i * 2] = kHex[b >> 4];
        out[i * 2 + 1] = kHex[b & 0x0F];
    }
    return out;
}

// ---------------------------------------------------------------------------
// Primitive validators. All are pure functions with no locale/timezone/
// platform dependence.
// ---------------------------------------------------------------------------

namespace detail {

inline bool isLowerHexChar(char c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
}

// Exactly `len` lowercase hex characters.
inline bool isLowerHex(std::string_view s, size_t len) {
    if (s.size() != len) return false;
    for (char c : s) {
        if (!isLowerHexChar(c)) return false;
    }
    return true;
}

// Canonical decimal integer: "0" or [1-9][0-9]*, value <= max.
inline bool parseCanonicalDecimal(std::string_view s, uint64_t max, uint64_t& out) {
    if (s.empty() || s.size() > 20) return false;
    if (s.size() > 1 && s[0] == '0') return false;  // no leading zeros
    uint64_t v = 0;
    for (char c : s) {
        if (c < '0' || c > '9') return false;
        const uint64_t d = uint64_t(c - '0');
        if (v > (UINT64_MAX - d) / 10) return false;
        v = v * 10 + d;
    }
    if (v > max) return false;
    out = v;
    return true;
}

// Canonical lowercase RFC 4122 UUID: 8-4-4-4-12 lowercase hex with hyphens,
// version nibble 1-5, variant nibble 8/9/a/b.
inline bool isCanonicalUuid(std::string_view s) {
    if (s.size() != 36) return false;
    for (size_t i = 0; i < 36; i++) {
        const char c = s[i];
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (c != '-') return false;
        } else if (!isLowerHexChar(c)) {
            return false;
        }
    }
    const char ver = s[14];
    if (ver < '1' || ver > '5') return false;
    const char var = s[19];
    if (!(var == '8' || var == '9' || var == 'a' || var == 'b')) return false;
    return true;
}

// Uppercase ASCII HTTP method token.
inline bool isHttpMethod(std::string_view s) {
    if (s.empty() || s.size() > 16) return false;
    for (char c : s) {
        if (c < 'A' || c > 'Z') return false;
    }
    return true;
}

// Request path: starts with '/', printable ASCII 0x21-0x7E only
// (no whitespace, no control characters, no CR/LF, no query '?' or
// fragment '#'). The exact path bytes are preserved in the preimage;
// endpoint authorization is out of scope for Stage 1A.
inline bool isRequestPath(std::string_view s) {
    if (s.size() < 2 || s.size() > 256 || s[0] != '/') return false;
    for (char c : s) {
        if (c < 0x21 || c > 0x7E) return false;
        if (c == '?' || c == '#') return false;
    }
    return true;
}

// Terminal result values accepted in CCACK1.
inline bool isAckResult(std::string_view s) {
    return s == "accepted" || s == "rejected" || s == "not_executed" ||
           s == "uncertain";
}

inline void require(bool cond, const char* what) {
    if (!cond) throw std::invalid_argument(what);
}

}  // namespace detail

// ---------------------------------------------------------------------------
// CCREQ1 - canonical command request preimage.
//
//   CCREQ1\n
//   device_id=<uuid>\n
//   key_id=<32 lowercase hex>\n
//   grant_serial=<uint64 decimal>\n
//   sequence=<uint32 decimal, 0xFFFFFFFF reserved>\n
//   timestamp=<uint64 decimal unix seconds>\n
//   method=<uppercase ascii>\n
//   path=</request path>\n
//   body_sha256=<64 lowercase hex>
//
// No trailing newline. UTF-8/ASCII only.
// ---------------------------------------------------------------------------

struct Ccreq1Fields {
    std::string device_id;
    std::string key_id;        // 32 lowercase hex chars (16 bytes)
    uint64_t grant_serial = 0;
    uint32_t sequence = 0;     // 0xFFFFFFFF is reserved and rejected
    uint64_t timestamp = 0;   // decimal unix seconds
    std::string method;        // uppercase ASCII
    std::string path;          // e.g. "/v1/commands"
    std::string body_sha256;   // 64 lowercase hex chars
};

constexpr uint64_t kMaxSequence = 0xFFFFFFFEull;  // 0xFFFFFFFF reserved

inline std::string buildCcreq1(const Ccreq1Fields& f) {
    detail::require(detail::isCanonicalUuid(f.device_id), "device_id");
    detail::require(detail::isLowerHex(f.key_id, 32), "key_id");
    detail::require(f.grant_serial >= 1, "grant_serial");
    detail::require(f.sequence >= 1 && f.sequence <= kMaxSequence,
                    "sequence");
    detail::require(f.timestamp >= 1, "timestamp");
    detail::require(detail::isLowerHex(f.body_sha256, 64), "body_sha256");
    detail::require(detail::isHttpMethod(f.method), "method");
    detail::require(detail::isRequestPath(f.path), "path");

    std::string out = "CCREQ1\n";
    out += "device_id=" + f.device_id + "\n";
    out += "key_id=" + f.key_id + "\n";
    out += "grant_serial=" + std::to_string(f.grant_serial) + "\n";
    out += "sequence=" + std::to_string(f.sequence) + "\n";
    out += "timestamp=" + std::to_string(f.timestamp) + "\n";
    out += "method=" + f.method + "\n";
    out += "path=" + f.path + "\n";
    out += "body_sha256=" + f.body_sha256;
    return out;
}

// Strictly parse a canonical CCREQ1 preimage. Returns nullopt on any
// deviation: wrong magic, wrong field set/order, CRLF, trailing newline,
// uppercase hex, non-canonical decimals, invalid UUID, bad digest length,
// or invalid method/path.
inline std::optional<Ccreq1Fields> parseCcreq1(std::string_view text) {
    static const char* kNames[] = {
        "device_id", "key_id", "grant_serial", "sequence",
        "timestamp", "method", "path", "body_sha256"
    };
    std::string body(text);
    if (body.rfind("CCREQ1\n", 0) != 0) return std::nullopt;

    Ccreq1Fields f;
    size_t pos = 7;  // strlen("CCREQ1\n")
    for (int i = 0; i < 8; i++) {
        const std::string prefix = std::string(kNames[i]) + "=";
        if (body.compare(pos, prefix.size(), prefix) != 0) return std::nullopt;
        const size_t valStart = pos + prefix.size();
        size_t nl = body.find('\n', valStart);
        const bool last = (i == 7);
        if (last) {
            if (nl != std::string::npos) return std::nullopt;  // trailing newline
        } else {
            if (nl == std::string::npos) return std::nullopt;
        }
        const std::string_view value = std::string_view(body).substr(
            valStart, (last ? body.size() : nl) - valStart);
        uint64_t num = 0;
        switch (i) {
            case 0: if (!detail::isCanonicalUuid(value)) return std::nullopt; f.device_id = value; break;
            case 1: if (!detail::isLowerHex(value, 32)) return std::nullopt; f.key_id = value; break;
            case 2: if (!detail::parseCanonicalDecimal(value, UINT64_MAX, num) || num == 0) return std::nullopt; f.grant_serial = num; break;
            case 3: if (!detail::parseCanonicalDecimal(value, kMaxSequence, num) || num == 0) return std::nullopt; f.sequence = uint32_t(num); break;
            case 4: if (!detail::parseCanonicalDecimal(value, UINT64_MAX, num) || num == 0) return std::nullopt; f.timestamp = num; break;
            case 5: if (!detail::isHttpMethod(value)) return std::nullopt; f.method = value; break;
            case 6: if (!detail::isRequestPath(value)) return std::nullopt; f.path = value; break;
            case 7: if (!detail::isLowerHex(value, 64)) return std::nullopt; f.body_sha256 = value; break;
        }
        if (!last) pos = nl + 1;
    }
    return f;
}

// ---------------------------------------------------------------------------
// CCACK1 - canonical command acknowledgment preimage.
//
//   CCACK1\n
//   device_id=<uuid>\n
//   key_id=<32 lowercase hex>\n
//   grant_serial=<uint64 decimal>\n
//   command_id=<uuid>\n
//   request_fingerprint=<64 lowercase hex>\n
//   result=<terminal result>\n
//   result_at=<uint64 decimal>\n
//   timestamp=<uint64 decimal>
//
// No trailing newline. grant_serial must be positive. result_at = 0 means
// the result timestamp is unknown; timestamp = 0 is the explicit sentinel
// for an acknowledgment generated without trusted wall-clock time.
// ---------------------------------------------------------------------------

struct Ccack1Fields {
    std::string device_id;
    std::string key_id;
    uint64_t grant_serial = 0;
    std::string command_id;
    std::string request_fingerprint;  // 64 lowercase hex chars
    std::string result;               // e.g. "accepted"
    uint64_t result_at = 0;
    uint64_t timestamp = 0;
};

inline std::string buildCcack1(const Ccack1Fields& f) {
    detail::require(detail::isCanonicalUuid(f.device_id), "device_id");
    detail::require(detail::isLowerHex(f.key_id, 32), "key_id");
    detail::require(f.grant_serial >= 1, "grant_serial");
    detail::require(detail::isCanonicalUuid(f.command_id), "command_id");
    detail::require(detail::isLowerHex(f.request_fingerprint, 64),
                    "request_fingerprint");
    detail::require(detail::isAckResult(f.result), "result");

    std::string out = "CCACK1\n";
    out += "device_id=" + f.device_id + "\n";
    out += "key_id=" + f.key_id + "\n";
    out += "grant_serial=" + std::to_string(f.grant_serial) + "\n";
    out += "command_id=" + f.command_id + "\n";
    out += "request_fingerprint=" + f.request_fingerprint + "\n";
    out += "result=" + f.result + "\n";
    out += "result_at=" + std::to_string(f.result_at) + "\n";
    out += "timestamp=" + std::to_string(f.timestamp);
    return out;
}

inline std::optional<Ccack1Fields> parseCcack1(std::string_view text) {
    static const char* kNames[] = {
        "device_id", "key_id", "grant_serial", "command_id",
        "request_fingerprint", "result", "result_at", "timestamp"
    };
    std::string body(text);
    if (body.rfind("CCACK1\n", 0) != 0) return std::nullopt;

    Ccack1Fields f;
    size_t pos = 7;
    for (int i = 0; i < 8; i++) {
        const std::string prefix = std::string(kNames[i]) + "=";
        if (body.compare(pos, prefix.size(), prefix) != 0) return std::nullopt;
        const size_t valStart = pos + prefix.size();
        size_t nl = body.find('\n', valStart);
        const bool last = (i == 7);
        if (last) {
            if (nl != std::string::npos) return std::nullopt;
        } else {
            if (nl == std::string::npos) return std::nullopt;
        }
        const std::string_view value = std::string_view(body).substr(
            valStart, (last ? body.size() : nl) - valStart);
        uint64_t num = 0;
        switch (i) {
            case 0: if (!detail::isCanonicalUuid(value)) return std::nullopt; f.device_id = value; break;
            case 1: if (!detail::isLowerHex(value, 32)) return std::nullopt; f.key_id = value; break;
            case 2: if (!detail::parseCanonicalDecimal(value, UINT64_MAX, num) || num == 0) return std::nullopt; f.grant_serial = num; break;
            case 3: if (!detail::isCanonicalUuid(value)) return std::nullopt; f.command_id = value; break;
            case 4: if (!detail::isLowerHex(value, 64)) return std::nullopt; f.request_fingerprint = value; break;
            case 5: if (!detail::isAckResult(value)) return std::nullopt; f.result = value; break;
            case 6: if (!detail::parseCanonicalDecimal(value, UINT64_MAX, num)) return std::nullopt; f.result_at = num; break;
            case 7: if (!detail::parseCanonicalDecimal(value, UINT64_MAX, num)) return std::nullopt; f.timestamp = num; break;
        }
        if (!last) pos = nl + 1;
    }
    return f;
}

// ---------------------------------------------------------------------------
// Digests
// ---------------------------------------------------------------------------

// SHA-256 over the exact canonical JSON body bytes -> 64 lowercase hex.
// This hashes the supplied bytes verbatim; it does NOT canonicalize JSON.
// Future request producers are responsible for emitting canonical JSON;
// any byte difference (whitespace, key order, encoding) changes the hash.
inline std::string bodySha256Hex(std::string_view body) {
    return sha256Hex(body);
}

// Request fingerprint: SHA-256 of the CCREQ1 preimage -> 64 lowercase hex.
inline std::string requestFingerprint(const std::string& ccreq1Preimage) {
    return sha256Hex(ccreq1Preimage);
}

// CCACK1 digest: SHA-256 of the CCACK1 preimage -> 64 lowercase hex.
inline std::string ackDigest(const std::string& ccack1Preimage) {
    return sha256Hex(ccack1Preimage);
}

}  // namespace coopproto
