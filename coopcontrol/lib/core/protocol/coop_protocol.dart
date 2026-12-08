// coop_protocol.dart - Host-side CoopControl local command protocol
// (Stage 1A).
//
// Canonical serialization for CCREQ1 (command request) and CCACK1
// (command acknowledgment) preimages, plus CRC-32/ISO-HDLC and SHA-256
// helpers. Pure Dart with no Flutter, hardware, or network dependency so
// it can be unit tested on a development computer.
//
// Wire rules (normative):
//   - UTF-8, LF line endings, no trailing newline.
//   - "CCREQ1\n" / "CCACK1\n" magic line, then one "name=value" line per
//     field in the fixed order documented below.
//   - All values are lowercase canonical forms: RFC 4122 lowercase UUID,
//     lowercase hex, or canonical decimal integers (no leading zeros).
//   - Unsigned 64-bit decimal fields are modeled as [BigInt] so the full
//     0..2^64-1 range is preserved (Dart int is signed 64-bit).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;

/// CRC-32/ISO-HDLC (polynomial 0x04C11DB7, reflected, init 0xFFFFFFFF,
/// xorout 0xFFFFFFFF). Check value: crc32IsoHdlc("123456789") == 0xCBF43926.
int crc32IsoHdlc(List<int> data) {
  var crc = 0xFFFFFFFF;
  for (final byte in data) {
    crc ^= byte;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (0xEDB88320 ^ (crc >> 1)) & 0xFFFFFFFF : crc >> 1;
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// Lowercase 8-char hex of the CRC-32/ISO-HDLC of [data].
String crc32IsoHdlcHex(List<int> data) {
  return crc32IsoHdlc(data).toRadixString(16).padLeft(8, '0');
}

/// SHA-256 of [data] as raw bytes.
Uint8List sha256Bytes(List<int> data) {
  return Uint8List.fromList(crypto_pkg.sha256.convert(data).bytes);
}

/// SHA-256 of [data] as 64 lowercase hex characters.
String sha256Hex(List<int> data) {
  return crypto_pkg.sha256.convert(data).toString();
}

bool _isLowerHexChar(int c) =>
    (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66);

/// Exactly [len] lowercase hex characters.
bool _isLowerHex(String s, int len) {
  if (s.length != len) return false;
  for (var i = 0; i < s.length; i++) {
    if (!_isLowerHexChar(s.codeUnitAt(i))) return false;
  }
  return true;
}

/// Maximum unsigned 64-bit value (2^64 - 1).
final BigInt _kMaxUint64 = (BigInt.one << 64) - BigInt.one;

/// Parses a canonical uint64 decimal: "0" or [1-9][0-9]*, value <= 2^64-1.
/// Returns null on any deviation, including overflow.
BigInt? _parseUint64Decimal(String s) {
  if (s.isEmpty || s.length > 20) return null;
  if (s.length > 1 && s.codeUnitAt(0) == 0x30) return null; // no leading zeros
  var v = BigInt.zero;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) return null;
    v = v * BigInt.from(10) + BigInt.from(c - 0x30);
    if (v > _kMaxUint64) return null;
  }
  return v;
}

/// Canonical decimal integer in [1, max] for sequence (uint32 range).
bool _parseSequenceDecimal(String s, void Function(int) assign) {
  final v = _parseUint64Decimal(s);
  if (v == null || v < BigInt.one || v > BigInt.from(kMaxSequence)) {
    return false;
  }
  assign(v.toInt());
  return true;
}

/// Canonical lowercase RFC 4122 UUID: 8-4-4-4-12 lowercase hex with hyphens,
/// version nibble 1-5, variant nibble 8/9/a/b.
bool _isCanonicalUuid(String s) {
  if (s.length != 36) return false;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (i == 8 || i == 13 || i == 18 || i == 23) {
      if (c != 0x2D) return false; // '-'
    } else if (!_isLowerHexChar(c)) {
      return false;
    }
  }
  final ver = s.codeUnitAt(14);
  if (ver < 0x31 || ver > 0x35) return false;
  final variant = s.codeUnitAt(19);
  return variant == 0x38 ||
      variant == 0x39 ||
      variant == 0x61 ||
      variant == 0x62;
}

/// Uppercase ASCII HTTP method token.
bool _isHttpMethod(String s) {
  if (s.isEmpty || s.length > 16) return false;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c < 0x41 || c > 0x5A) return false;
  }
  return true;
}

/// Request path: starts with '/', printable ASCII 0x21-0x7E only, and
/// contains no query '?' or fragment '#'. The exact path bytes are
/// preserved in the preimage; endpoint authorization is out of scope
/// for Stage 1A.
bool _isRequestPath(String s) {
  if (s.length < 2 || s.length > 256 || s.codeUnitAt(0) != 0x2F) {
    return false;
  }
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c < 0x21 || c > 0x7E) return false;
    if (c == 0x3F || c == 0x23) return false; // '?' '#'
  }
  return true;
}

/// Terminal result values accepted in CCACK1.
bool _isAckResult(String s) {
  return s == 'accepted' ||
      s == 'rejected' ||
      s == 'not_executed' ||
      s == 'uncertain';
}

void _require(bool cond, String what) {
  if (!cond) throw ArgumentError.value(null, what, 'invalid canonical field');
}

/// Maximum admitted sequence value; 0xFFFFFFFF is reserved.
const int kMaxSequence = 0xFFFFFFFE;

/// Fields of a canonical CCREQ1 command request.
class Ccreq1Fields {
  Ccreq1Fields({
    required this.deviceId,
    required this.keyId,
    required this.grantSerial,
    required this.sequence,
    required this.timestamp,
    required this.method,
    required this.path,
    required this.bodySha256,
  });

  final String deviceId;
  final String keyId; // 32 lowercase hex chars (16 bytes)
  final BigInt grantSerial; // uint64; must be positive for a new command
  final int sequence; // uint32 in [1, 0xFFFFFFFE]; 0xFFFFFFFF reserved
  final BigInt timestamp; // uint64 unix seconds; must be positive
  final String method; // uppercase ASCII
  final String path; // e.g. "/v1/commands" (no query or fragment)
  final String bodySha256; // 64 lowercase hex chars
}

/// Builds the CCREQ1 preimage. Throws [ArgumentError] on invalid fields.
String buildCcreq1(Ccreq1Fields f) {
  _require(_isCanonicalUuid(f.deviceId), 'device_id');
  _require(_isLowerHex(f.keyId, 32), 'key_id');
  _require(f.grantSerial > BigInt.zero && f.grantSerial <= _kMaxUint64,
      'grant_serial');
  _require(f.sequence >= 1 && f.sequence <= kMaxSequence, 'sequence');
  _require(f.timestamp > BigInt.zero && f.timestamp <= _kMaxUint64,
      'timestamp');
  _require(_isLowerHex(f.bodySha256, 64), 'body_sha256');
  _require(_isHttpMethod(f.method), 'method');
  _require(_isRequestPath(f.path), 'path');

  final lines = <String>[
    'CCREQ1',
    'device_id=${f.deviceId}',
    'key_id=${f.keyId}',
    'grant_serial=${f.grantSerial}',
    'sequence=${f.sequence}',
    'timestamp=${f.timestamp}',
    'method=${f.method}',
    'path=${f.path}',
    'body_sha256=${f.bodySha256}',
  ];
  return lines.join('\n');
}

/// Strictly parses a canonical CCREQ1 preimage. Returns null on any
/// deviation: wrong magic, wrong field set/order, CRLF, trailing newline,
/// uppercase hex, non-canonical decimals, non-positive grant serial /
/// sequence / timestamp, invalid UUID, bad digest length, or invalid
/// method/path.
Ccreq1Fields? parseCcreq1(String text) {
  const names = <String>[
    'device_id',
    'key_id',
    'grant_serial',
    'sequence',
    'timestamp',
    'method',
    'path',
    'body_sha256',
  ];
  if (!text.startsWith('CCREQ1\n')) return null;

  var pos = 'CCREQ1\n'.length;
  final values = <String>[];
  for (var i = 0; i < names.length; i++) {
    final prefix = '${names[i]}=';
    if (!text.startsWith(prefix, pos)) return null;
    final valStart = pos + prefix.length;
    final nl = text.indexOf('\n', valStart);
    final isLast = i == names.length - 1;
    if (isLast) {
      if (nl != -1) return null; // trailing newline
      values.add(text.substring(valStart));
    } else {
      if (nl == -1) return null;
      values.add(text.substring(valStart, nl));
      pos = nl + 1;
    }
  }

  final v = values;
  BigInt? grantSerial, timestamp;
  int? sequence;
  if (!_isCanonicalUuid(v[0])) return null;
  if (!_isLowerHex(v[1], 32)) return null;
  grantSerial = _parseUint64Decimal(v[2]);
  if (grantSerial == null || grantSerial == BigInt.zero) return null;
  if (!_parseSequenceDecimal(v[3], (x) => sequence = x)) return null;
  timestamp = _parseUint64Decimal(v[4]);
  if (timestamp == null || timestamp == BigInt.zero) return null;
  if (!_isHttpMethod(v[5])) return null;
  if (!_isRequestPath(v[6])) return null;
  if (!_isLowerHex(v[7], 64)) return null;

  return Ccreq1Fields(
    deviceId: v[0],
    keyId: v[1],
    grantSerial: grantSerial,
    sequence: sequence!,
    timestamp: timestamp,
    method: v[5],
    path: v[6],
    bodySha256: v[7],
  );
}

/// Fields of a canonical CCACK1 command acknowledgment.
class Ccack1Fields {
  Ccack1Fields({
    required this.deviceId,
    required this.keyId,
    required this.grantSerial,
    required this.commandId,
    required this.requestFingerprint,
    required this.result,
    required this.resultAt,
    required this.timestamp,
  });

  final String deviceId;
  final String keyId;
  final BigInt grantSerial; // uint64; must be positive
  final String commandId;
  final String requestFingerprint; // 64 lowercase hex chars
  final String result; // one of: accepted, rejected, not_executed, uncertain
  final BigInt resultAt; // uint64; 0 = unknown result timestamp
  final BigInt timestamp; // uint64; 0 = ack generated without trusted clock
}

/// Builds the CCACK1 preimage. Throws [ArgumentError] on invalid fields.
String buildCcack1(Ccack1Fields f) {
  _require(_isCanonicalUuid(f.deviceId), 'device_id');
  _require(_isLowerHex(f.keyId, 32), 'key_id');
  _require(f.grantSerial > BigInt.zero && f.grantSerial <= _kMaxUint64,
      'grant_serial');
  _require(_isCanonicalUuid(f.commandId), 'command_id');
  _require(_isLowerHex(f.requestFingerprint, 64), 'request_fingerprint');
  _require(_isAckResult(f.result), 'result');
  _require(f.resultAt >= BigInt.zero && f.resultAt <= _kMaxUint64, 'result_at');
  _require(f.timestamp >= BigInt.zero && f.timestamp <= _kMaxUint64,
      'timestamp');

  final lines = <String>[
    'CCACK1',
    'device_id=${f.deviceId}',
    'key_id=${f.keyId}',
    'grant_serial=${f.grantSerial}',
    'command_id=${f.commandId}',
    'request_fingerprint=${f.requestFingerprint}',
    'result=${f.result}',
    'result_at=${f.resultAt}',
    'timestamp=${f.timestamp}',
  ];
  return lines.join('\n');
}

/// Strictly parses a canonical CCACK1 preimage. Returns null on any
/// deviation.
Ccack1Fields? parseCcack1(String text) {
  const names = <String>[
    'device_id',
    'key_id',
    'grant_serial',
    'command_id',
    'request_fingerprint',
    'result',
    'result_at',
    'timestamp',
  ];
  if (!text.startsWith('CCACK1\n')) return null;

  var pos = 'CCACK1\n'.length;
  final values = <String>[];
  for (var i = 0; i < names.length; i++) {
    final prefix = '${names[i]}=';
    if (!text.startsWith(prefix, pos)) return null;
    final valStart = pos + prefix.length;
    final nl = text.indexOf('\n', valStart);
    final isLast = i == names.length - 1;
    if (isLast) {
      if (nl != -1) return null;
      values.add(text.substring(valStart));
    } else {
      if (nl == -1) return null;
      values.add(text.substring(valStart, nl));
      pos = nl + 1;
    }
  }

  final v = values;
  BigInt? grantSerial, resultAt, timestamp;
  if (!_isCanonicalUuid(v[0])) return null;
  if (!_isLowerHex(v[1], 32)) return null;
  grantSerial = _parseUint64Decimal(v[2]);
  if (grantSerial == null || grantSerial == BigInt.zero) return null;
  if (!_isCanonicalUuid(v[3])) return null;
  if (!_isLowerHex(v[4], 64)) return null;
  if (!_isAckResult(v[5])) return null;
  resultAt = _parseUint64Decimal(v[6]);
  if (resultAt == null) return null;
  timestamp = _parseUint64Decimal(v[7]);
  if (timestamp == null) return null;

  return Ccack1Fields(
    deviceId: v[0],
    keyId: v[1],
    grantSerial: grantSerial,
    commandId: v[3],
    requestFingerprint: v[4],
    result: v[5],
    resultAt: resultAt,
    timestamp: timestamp,
  );
}

/// SHA-256 over the exact supplied body bytes -> 64 lowercase hex.
///
/// This helper does NOT canonicalize JSON: it hashes the bytes verbatim.
/// Future request producers are responsible for emitting canonical JSON;
/// any byte difference (whitespace, key order, encoding) changes the hash.
String bodySha256Hex(List<int> body) => sha256Hex(body);

/// Request fingerprint: SHA-256 of the CCREQ1 preimage -> 64 lowercase hex.
String requestFingerprint(String ccreq1Preimage) =>
    sha256Hex(utf8.encode(ccreq1Preimage));

/// CCACK1 digest: SHA-256 of the CCACK1 preimage -> 64 lowercase hex.
String ackDigest(String ccack1Preimage) =>
    sha256Hex(utf8.encode(ccack1Preimage));
