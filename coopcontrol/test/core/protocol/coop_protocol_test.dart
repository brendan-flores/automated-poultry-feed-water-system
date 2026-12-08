// coop_protocol_test.dart - Host-side unit tests for the CoopControl
// Stage 1A protocol. Loads the shared golden vectors from
// ../protocol/test-vectors/golden_vectors.json (run `flutter test` from
// the coopcontrol package directory).

import 'dart:convert';
import 'dart:io';

import 'package:coopcontrol/core/protocol/coop_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _loadGolden() {
  final file = File('../protocol/test-vectors/golden_vectors.json');
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

BigInt _uint64(dynamic v) => BigInt.parse(v.toString());

Ccreq1Fields _goldenRequest(Map<String, dynamic> g) => Ccreq1Fields(
      deviceId: g['device_id'] as String,
      keyId: g['key_id'] as String,
      grantSerial: _uint64(g['grant_serial']),
      sequence: g['sequence'] as int,
      timestamp: _uint64(g['request_timestamp']),
      method: g['method'] as String,
      path: g['path'] as String,
      bodySha256: g['body_sha256'] as String,
    );

Ccack1Fields _goldenAck(Map<String, dynamic> g) => Ccack1Fields(
      deviceId: g['device_id'] as String,
      keyId: g['key_id'] as String,
      grantSerial: _uint64(g['grant_serial']),
      commandId: g['command_id'] as String,
      requestFingerprint: g['request_fingerprint'] as String,
      result: g['ack_result'] as String,
      resultAt: _uint64(g['result_at']),
      timestamp: _uint64(g['ack_timestamp']),
    );

String _crlf(String s) => s.replaceAll('\n', '\r\n');

void main() {
  late Map<String, dynamic> g;

  setUpAll(() {
    g = _loadGolden();
  });

  group('hash known-answer tests', () {
    test('SHA-256("abc")', () {
      expect(sha256Hex(utf8.encode('abc')), g['sha256_abc']);
    });
    test('SHA-256("")', () {
      expect(sha256Hex(utf8.encode('')), g['sha256_empty']);
    });
    test('SHA-256 multi-block', () {
      expect(
          sha256Hex(utf8.encode(g['sha256_multiblock_input'] as String)),
          g['sha256_multiblock']);
    });
    test('CRC-32/ISO-HDLC("123456789")', () {
      expect(crc32IsoHdlc(utf8.encode('123456789')), 0xCBF43926);
      expect(crc32IsoHdlcHex(utf8.encode('123456789')), g['crc32_123456789']);
    });
  });

  group('golden vectors', () {
    test('body SHA-256', () {
      expect(bodySha256Hex(utf8.encode(g['body'] as String)),
          g['body_sha256']);
    });

    test('body hash is over exact bytes (no JSON canonicalization)', () {
      // Key order changes the hash.
      expect(sha256Hex(utf8.encode('{"a":1,"b":2}')),
          isNot(sha256Hex(utf8.encode('{"b":2,"a":1}'))));
      // Whitespace changes the hash.
      expect(sha256Hex(utf8.encode('{"a":1}')),
          isNot(sha256Hex(utf8.encode('{ "a":1 }'))));
    });

    test('CCREQ1 preimage and fingerprint', () {
      final pre = buildCcreq1(_goldenRequest(g));
      expect(pre, g['ccreq1_preimage']);
      expect(pre.endsWith('\n'), isFalse);
      expect(pre.contains('\r'), isFalse);
      expect(requestFingerprint(pre), g['request_fingerprint']);
    });

    test('CCACK1 preimage and digest', () {
      final pre = buildCcack1(_goldenAck(g));
      expect(pre, g['ccack1_preimage']);
      expect(pre.endsWith('\n'), isFalse);
      expect(pre.contains('\r'), isFalse);
      expect(ackDigest(pre), g['ccack1_digest']);
    });
  });

  group('round-trip', () {
    test('CCREQ1 parse/build identity', () {
      final parsed = parseCcreq1(g['ccreq1_preimage'] as String);
      expect(parsed, isNotNull);
      expect(parsed!.deviceId, g['device_id']);
      expect(parsed.keyId, g['key_id']);
      expect(parsed.grantSerial, _uint64(g['grant_serial']));
      expect(parsed.sequence, g['sequence']);
      expect(parsed.timestamp, _uint64(g['request_timestamp']));
      expect(parsed.method, g['method']);
      expect(parsed.path, g['path']);
      expect(parsed.bodySha256, g['body_sha256']);
      expect(buildCcreq1(parsed), g['ccreq1_preimage']);
    });

    test('CCACK1 parse/build identity', () {
      final parsed = parseCcack1(g['ccack1_preimage'] as String);
      expect(parsed, isNotNull);
      expect(parsed!.commandId, g['command_id']);
      expect(parsed.requestFingerprint, g['request_fingerprint']);
      expect(parsed.result, g['ack_result']);
      expect(parsed.resultAt, _uint64(g['result_at']));
      expect(parsed.timestamp, _uint64(g['ack_timestamp']));
      expect(buildCcack1(parsed), g['ccack1_preimage']);
    });
  });

  group('malformed CCREQ1', () {
    late String good;
    setUp(() => good = g['ccreq1_preimage'] as String);

    test('rejects CRLF', () {
      expect(parseCcreq1(_crlf(good)), isNull);
    });
    test('rejects trailing LF', () {
      expect(parseCcreq1('$good\n'), isNull);
    });
    test('rejects trailing CRLF', () {
      expect(parseCcreq1('$good\r\n'), isNull);
    });
    test('rejects wrong magic', () {
      expect(parseCcreq1('COOPCMD/1\n${good.substring(7)}'), isNull);
    });
    test('rejects truncated body_sha256', () {
      expect(parseCcreq1(good.substring(0, good.length - 1)), isNull);
    });
    test('rejects uppercase key_id hex', () {
      final p = good.indexOf('key_id=') + 7;
      expect(parseCcreq1('${good.substring(0, p)}A${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects uppercase body_sha256 hex', () {
      final p = good.lastIndexOf('body_sha256=') + 12;
      expect(parseCcreq1('${good.substring(0, p)}B${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects 63-char digest', () {
      final p = good.lastIndexOf('body_sha256=') + 12;
      expect(
          parseCcreq1(
              good.substring(0, p + 63) + good.substring(p + 64)),
          isNull);
    });
    test('rejects non-hex digest', () {
      final p = good.lastIndexOf('body_sha256=') + 12;
      expect(parseCcreq1('${good.substring(0, p)}g${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects uppercase device_id', () {
      final p = good.indexOf('device_id=') + 10;
      expect(parseCcreq1('${good.substring(0, p)}A${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects bad UUID version', () {
      final p = good.indexOf('device_id=') + 10 + 14;
      expect(parseCcreq1('${good.substring(0, p)}0${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects UUID without hyphen', () {
      final p = good.indexOf('device_id=') + 10 + 8;
      expect(parseCcreq1('${good.substring(0, p)}0${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects leading-zero sequence', () {
      final p = good.indexOf('sequence=') + 9;
      expect(parseCcreq1('${good.substring(0, p)}0${good.substring(p)}'),
          isNull);
    });
    test('rejects +timestamp', () {
      final p = good.indexOf('timestamp=') + 10;
      expect(parseCcreq1('${good.substring(0, p)}+${good.substring(p)}'),
          isNull);
    });
    test('rejects reserved sequence 0xFFFFFFFF', () {
      final a = good.indexOf('sequence=') + 9;
      final b = good.indexOf('\n', a);
      expect(
          parseCcreq1(
              '${good.substring(0, a)}4294967295${good.substring(b)}'),
          isNull);
    });
    test('rejects zero grant_serial/sequence/timestamp', () {
      for (final field in ['grant_serial', 'sequence', 'timestamp']) {
        final nameEnd = good.indexOf('$field=') + field.length + 1;
        final eol = good.indexOf('\n', nameEnd);
        final bad =
            '${good.substring(0, nameEnd)}0${good.substring(eol)}';
        expect(parseCcreq1(bad), isNull, reason: field);
      }
    });
    test('rejects reordered fields', () {
      final a = good.indexOf('sequence=');
      final b = good.indexOf('timestamp=');
      final aEnd = good.indexOf('\n', a);
      final bEnd = good.indexOf('\n', b);
      final lineA = good.substring(a, aEnd);
      final lineB = good.substring(b, bEnd);
      expect(
          parseCcreq1(
              '${good.substring(0, a)}$lineB\n$lineA${good.substring(bEnd)}'),
          isNull);
    });
    test('rejects missing field', () {
      final p = good.indexOf('grant_serial=');
      final e = good.indexOf('\n', p);
      expect(parseCcreq1('${good.substring(0, p)}${good.substring(e + 1)}'),
          isNull);
    });
    test('rejects lowercase method', () {
      final p = good.indexOf('method=') + 7;
      expect(parseCcreq1('${good.substring(0, p)}p${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects path without leading slash', () {
      final p = good.lastIndexOf('path=') + 5;
      expect(parseCcreq1('${good.substring(0, p)}v${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects path with space', () {
      final p = good.lastIndexOf('body_sha256=');
      expect(parseCcreq1('${good.substring(0, p)} ${good.substring(p)}'),
          isNull);
    });
    test('rejects path with query string', () {
      final p = good.lastIndexOf('path=') + 5;
      final e = good.indexOf('\n', p);
      expect(
          parseCcreq1(
              '${good.substring(0, p)}/v1/commands?x=1${good.substring(e)}'),
          isNull);
    });
    test('rejects path with fragment', () {
      final p = good.lastIndexOf('path=') + 5;
      final e = good.indexOf('\n', p);
      expect(
          parseCcreq1(
              '${good.substring(0, p)}/v1/commands#frag${good.substring(e)}'),
          isNull);
    });
  });

  group('malformed CCACK1', () {
    late String good;
    setUp(() => good = g['ccack1_preimage'] as String);

    test('rejects CRLF', () {
      expect(parseCcack1(_crlf(good)), isNull);
    });
    test('rejects trailing LF', () {
      expect(parseCcack1('$good\n'), isNull);
    });
    test('rejects wrong magic', () {
      expect(parseCcack1('CCREQ1\n${good.substring(7)}'), isNull);
    });
    test('rejects uppercase fingerprint hex', () {
      final p = good.indexOf('request_fingerprint=') + 20;
      expect(parseCcack1('${good.substring(0, p)}C${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects leading-zero result_at', () {
      final p = good.indexOf('result_at=') + 10;
      expect(parseCcack1('${good.substring(0, p)}0${good.substring(p)}'),
          isNull);
    });
    test('rejects bad command_id version', () {
      final p = good.indexOf('command_id=') + 11 + 14;
      expect(parseCcack1('${good.substring(0, p)}9${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects uppercase result token', () {
      final p = good.indexOf('result=') + 7;
      expect(parseCcack1('${good.substring(0, p)}A${good.substring(p + 1)}'),
          isNull);
    });
    test('rejects non-terminal result tokens', () {
      for (final badResult in ['ok', '9lives', 'done', 'success', 'failed']) {
        final p = good.indexOf('result=') + 7;
        final e = good.indexOf('\n', p);
        final bad =
            '${good.substring(0, p)}$badResult${good.substring(e)}';
        expect(parseCcack1(bad), isNull, reason: badResult);
      }
    });
    test('accepts all four terminal results', () {
      for (final okResult in [
        'accepted',
        'rejected',
        'not_executed',
        'uncertain'
      ]) {
        final p = good.indexOf('result=') + 7;
        final e = good.indexOf('\n', p);
        final ok = '${good.substring(0, p)}$okResult${good.substring(e)}';
        expect(parseCcack1(ok), isNotNull, reason: okResult);
      }
    });
    test('rejects space in timestamp', () {
      final p = good.indexOf('timestamp=') + 10;
      expect(parseCcack1('${good.substring(0, p)} ${good.substring(p)}'),
          isNull);
    });
  });

  group('uint64 boundaries', () {
    final int64MaxPlus1 = BigInt.parse('9223372036854775808');
    final uint64Max = BigInt.parse('18446744073709551615');
    final uint64MaxPlus1 = '18446744073709551616';

    test('CCREQ1 serializes and parses UINT64_MAX / INT64_MAX+1', () {
      final f = _goldenRequest(g);
      final req = Ccreq1Fields(
        deviceId: f.deviceId,
        keyId: f.keyId,
        grantSerial: uint64Max,
        sequence: f.sequence,
        timestamp: int64MaxPlus1,
        method: f.method,
        path: f.path,
        bodySha256: f.bodySha256,
      );
      final pre = buildCcreq1(req);
      expect(pre, contains('grant_serial=18446744073709551615'));
      expect(pre, contains('timestamp=9223372036854775808'));
      final parsed = parseCcreq1(pre);
      expect(parsed, isNotNull);
      expect(parsed!.grantSerial, uint64Max);
      expect(parsed.timestamp, int64MaxPlus1);
    });

    test('CCREQ1 rejects zero grant_serial/sequence/timestamp', () {
      final f = _goldenRequest(g);
      Ccreq1Fields mod({
        BigInt? grantSerial,
        int? sequence,
        BigInt? timestamp,
      }) =>
          Ccreq1Fields(
            deviceId: f.deviceId,
            keyId: f.keyId,
            grantSerial: grantSerial ?? f.grantSerial,
            sequence: sequence ?? f.sequence,
            timestamp: timestamp ?? f.timestamp,
            method: f.method,
            path: f.path,
            bodySha256: f.bodySha256,
          );
      expect(() => buildCcreq1(mod(grantSerial: BigInt.zero)),
          throwsArgumentError);
      expect(() => buildCcreq1(mod(sequence: 0)), throwsArgumentError);
      expect(() => buildCcreq1(mod(timestamp: BigInt.zero)),
          throwsArgumentError);
      // Parser-level rejection.
      final good = g['ccreq1_preimage'] as String;
      for (final field in ['grant_serial', 'sequence', 'timestamp']) {
        final nameEnd = good.indexOf('$field=') + field.length + 1;
        final eol = good.indexOf('\n', nameEnd);
        final bad = '${good.substring(0, nameEnd)}0${good.substring(eol)}';
        expect(parseCcreq1(bad), isNull, reason: field);
      }
    });

    test('CCACK1 full 0..UINT64_MAX range round-trips', () {
      final f = _goldenAck(g);
      final ack = Ccack1Fields(
        deviceId: f.deviceId,
        keyId: f.keyId,
        grantSerial: int64MaxPlus1,
        commandId: f.commandId,
        requestFingerprint: f.requestFingerprint,
        result: f.result,
        resultAt: BigInt.zero, // untrusted-clock sentinel allowed
        timestamp: uint64Max,
      );
      final pre = buildCcack1(ack);
      expect(pre, contains('result_at=0'));
      expect(pre, contains('timestamp=18446744073709551615'));
      final parsed = parseCcack1(pre);
      expect(parsed, isNotNull);
      expect(parsed!.resultAt, BigInt.zero);
      expect(parsed.timestamp, uint64Max);
      expect(parsed.grantSerial, int64MaxPlus1);
    });

    test('CCACK1 INT64_MAX+1 result_at round-trips', () {
      final f = _goldenAck(g);
      final ack = Ccack1Fields(
        deviceId: f.deviceId,
        keyId: f.keyId,
        grantSerial: f.grantSerial,
        commandId: f.commandId,
        requestFingerprint: f.requestFingerprint,
        result: f.result,
        resultAt: int64MaxPlus1,
        timestamp: f.timestamp,
      );
      final parsed = parseCcack1(buildCcack1(ack));
      expect(parsed, isNotNull);
      expect(parsed!.resultAt, int64MaxPlus1);
    });

    test('parsers reject values above UINT64_MAX', () {
      final ackGood = g['ccack1_preimage'] as String;
      final p = ackGood.indexOf('grant_serial=') + 13;
      final e = ackGood.indexOf('\n', p);
      final bad =
          '${ackGood.substring(0, p)}$uint64MaxPlus1${ackGood.substring(e)}';
      expect(parseCcack1(bad), isNull);
    });

    test('CCACK1 grant_serial must be positive; zero sentinels valid', () {
      final f = _goldenAck(g);
      Ccack1Fields mod({BigInt? grantSerial, BigInt? resultAt, BigInt? timestamp}) =>
          Ccack1Fields(
            deviceId: f.deviceId,
            keyId: f.keyId,
            grantSerial: grantSerial ?? f.grantSerial,
            commandId: f.commandId,
            requestFingerprint: f.requestFingerprint,
            result: f.result,
            resultAt: resultAt ?? f.resultAt,
            timestamp: timestamp ?? f.timestamp,
          );

      expect(() => buildCcack1(mod(grantSerial: BigInt.zero)),
          throwsArgumentError);
      final good = g['ccack1_preimage'] as String;
      final p = good.indexOf('grant_serial=') + 13;
      final e = good.indexOf('\n', p);
      expect(parseCcack1('${good.substring(0, p)}0${good.substring(e)}'),
          isNull);

      // result_at=0 (unknown result timestamp) and timestamp=0 (ack
      // without trusted wall-clock time) remain valid.
      final parsed = parseCcack1(
          buildCcack1(mod(resultAt: BigInt.zero, timestamp: BigInt.zero)));
      expect(parsed, isNotNull);
      expect(parsed!.resultAt, BigInt.zero);
      expect(parsed.timestamp, BigInt.zero);
    });
  });

  group('field sensitivity', () {
    test('every CCREQ1 field changes preimage and fingerprint', () {
      final base = _goldenRequest(g);
      final basePre = buildCcreq1(base);
      final baseFp = requestFingerprint(basePre);

      void check(Ccreq1Fields f) {
        final pre = buildCcreq1(f);
        expect(pre, isNot(basePre));
        expect(requestFingerprint(pre), isNot(baseFp));
      }

      Ccreq1Fields mod({
        String? deviceId,
        String? keyId,
        BigInt? grantSerial,
        int? sequence,
        BigInt? timestamp,
        String? method,
        String? path,
        String? bodySha256,
      }) =>
          Ccreq1Fields(
            deviceId: deviceId ?? base.deviceId,
            keyId: keyId ?? base.keyId,
            grantSerial: grantSerial ?? base.grantSerial,
            sequence: sequence ?? base.sequence,
            timestamp: timestamp ?? base.timestamp,
            method: method ?? base.method,
            path: path ?? base.path,
            bodySha256: bodySha256 ?? base.bodySha256,
          );

      check(mod(deviceId: '0${base.deviceId.substring(1)}'));
      check(mod(keyId: '0${base.keyId.substring(1)}'));
      check(mod(grantSerial: base.grantSerial + BigInt.one));
      check(mod(sequence: base.sequence + 1));
      check(mod(timestamp: base.timestamp + BigInt.one));
      check(mod(method: 'GET'));
      check(mod(path: '${base.path}/x'));
      check(mod(bodySha256: '0${base.bodySha256.substring(1)}'));
    });

    test('every CCACK1 field changes preimage and digest', () {
      final base = _goldenAck(g);
      final basePre = buildCcack1(base);
      final baseDig = ackDigest(basePre);

      void check(Ccack1Fields f) {
        final pre = buildCcack1(f);
        expect(pre, isNot(basePre));
        expect(ackDigest(pre), isNot(baseDig));
      }

      Ccack1Fields mod({
        String? deviceId,
        String? keyId,
        BigInt? grantSerial,
        String? commandId,
        String? requestFingerprint,
        String? result,
        BigInt? resultAt,
        BigInt? timestamp,
      }) =>
          Ccack1Fields(
            deviceId: deviceId ?? base.deviceId,
            keyId: keyId ?? base.keyId,
            grantSerial: grantSerial ?? base.grantSerial,
            commandId: commandId ?? base.commandId,
            requestFingerprint:
                requestFingerprint ?? base.requestFingerprint,
            result: result ?? base.result,
            resultAt: resultAt ?? base.resultAt,
            timestamp: timestamp ?? base.timestamp,
          );

      check(mod(commandId: '0${base.commandId.substring(1)}'));
      check(mod(requestFingerprint: '0${base.requestFingerprint.substring(1)}'));
      check(mod(result: 'rejected'));
      check(mod(resultAt: base.resultAt + BigInt.one));
      check(mod(timestamp: base.timestamp + BigInt.one));
      check(mod(grantSerial: base.grantSerial + BigInt.one));
      check(mod(deviceId: '0${base.deviceId.substring(1)}'));
      check(mod(keyId: '0${base.keyId.substring(1)}'));
    });
  });

  group('determinism and builder validation', () {
    test('builders are deterministic', () {
      final req = _goldenRequest(g);
      expect(buildCcreq1(req), buildCcreq1(req));
      final ack = _goldenAck(g);
      expect(buildCcack1(ack), buildCcack1(ack));
    });

    test('buildCcreq1 rejects reserved sequence', () {
      final f = _goldenRequest(g);
      expect(
          () => buildCcreq1(Ccreq1Fields(
              deviceId: f.deviceId,
              keyId: f.keyId,
              grantSerial: f.grantSerial,
              sequence: 0xFFFFFFFF,
              timestamp: f.timestamp,
              method: f.method,
              path: f.path,
              bodySha256: f.bodySha256)),
          throwsArgumentError);
    });

    test('buildCcack1 rejects bad fingerprint', () {
      final f = _goldenAck(g);
      expect(
          () => buildCcack1(Ccack1Fields(
              deviceId: f.deviceId,
              keyId: f.keyId,
              grantSerial: f.grantSerial,
              commandId: f.commandId,
              requestFingerprint: 'zz',
              result: f.result,
              resultAt: f.resultAt,
              timestamp: f.timestamp)),
          throwsArgumentError);
    });

    test('builders reject query/fragment paths and bad methods', () {
      final f = _goldenRequest(g);
      Ccreq1Fields modPath(String p) => Ccreq1Fields(
            deviceId: f.deviceId,
            keyId: f.keyId,
            grantSerial: f.grantSerial,
            sequence: f.sequence,
            timestamp: f.timestamp,
            method: f.method,
            path: p,
            bodySha256: f.bodySha256,
          );
      expect(() => buildCcreq1(modPath('/v1/commands?x=1')),
          throwsArgumentError);
      expect(() => buildCcreq1(modPath('/v1/commands#f')),
          throwsArgumentError);
      expect(() => buildCcreq1(modPath('v1/commands')), throwsArgumentError);
      final badMethod = Ccreq1Fields(
        deviceId: f.deviceId,
        keyId: f.keyId,
        grantSerial: f.grantSerial,
        sequence: f.sequence,
        timestamp: f.timestamp,
        method: 'post',
        path: f.path,
        bodySha256: f.bodySha256,
      );
      expect(() => buildCcreq1(badMethod), throwsArgumentError);
    });
  });
}
