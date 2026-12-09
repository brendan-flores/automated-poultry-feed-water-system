import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:coopcontrol/core/networking/esp32_client.dart';
import 'package:coopcontrol/data/models/device_command.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response response(int status, Map<String, dynamic> body) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

void main() {
  group('Esp32Client.postCommand', () {
    test('parses executed outcome and sends device token', () async {
      late Map<String, String>? headers;
      final client = Esp32Client(
        host: 'coopcontrol.local',
        token: 'secret-token',
      );
      http.runWithClient(() async {
        headers = {
          'content-type': 'application/json',
          'x-device-token': 'secret-token',
        };
        final result = await client.postCommand(
          id: 'cmd-1',
          type: CommandType.feedNow,
        );
        expect(result.status, CommandStatus.executed);
        expect(result.isTerminal, isTrue);
        expect(headers, containsPair('x-device-token', 'secret-token'));
      }, () => MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/v1/commands');
        expect(jsonDecode(request.body), {'id': 'cmd-1', 'type': 'feed_now'});
        expect(request.headers['x-device-token'], 'secret-token');
        return response(200, {
          'api_version': 'v1',
          'id': 'cmd-1',
          'type': 'feed_now',
          'state': 'executed',
          'executed': true,
          'reason': 'accepted',
        });
      }));
    });

    test('parses rejected outcome', () async {
      final client = Esp32Client(host: '10.0.0.2');
      await http.runWithClient(() async {
        final result = await client.postCommand(
          id: 'cmd-2',
          type: CommandType.tareScale,
        );
        expect(result.status, CommandStatus.rejected);
        expect(result.reason, 'scale not ready');
      }, () => MockClient((request) async => response(200, {
        'id': 'cmd-2',
        'type': 'tare_scale',
        'state': 'rejected',
        'executed': false,
        'reason': 'scale not ready',
      })));
    });

    test('parses 202 accepted outcome', () async {
      final client = Esp32Client(host: '10.0.0.2');
      await http.runWithClient(() async {
        final result = await client.postCommand(
          id: 'cmd-3',
          type: CommandType.resetFaults,
        );
        expect(result.status, CommandStatus.accepted);
        expect(result.reason, 'queued');
      }, () => MockClient((request) async => response(202, {
        'id': 'cmd-3',
        'type': 'reset_faults',
        'state': 'accepted',
        'executed': false,
        'reason': 'queued',
      })));
    });

    test('maps 401 to authentication exception', () async {
      final client = Esp32Client(host: '10.0.0.2', token: 'bad');
      await http.runWithClient(() async {
        expect(
          () => client.postCommand(id: 'cmd-4', type: CommandType.feedNow),
          throwsA(
            isA<Esp32Exception>().having(
              (e) => e.message,
              'message',
              'Invalid or missing local device token',
            ),
          ),
        );
      }, () => MockClient((request) async => response(401, {'error': 'unauthorized'})));
    });

    test('surfaces 400 invalid_json as client exception, not uncertain', () async {
      final client = Esp32Client(host: '10.0.0.2');
      await http.runWithClient(() async {
        expect(
          () => client.postCommand(id: 'cmd-7', type: CommandType.feedNow),
          throwsA(
            isA<Esp32ClientException>()
                .having((e) => e.statusCode, 'statusCode', 400)
                .having((e) => e.serverError, 'serverError', 'invalid_json')
                .having(
                  (e) => e.message,
                  'message',
                  contains('invalid_json'),
                ),
          ),
        );
      }, () => MockClient((request) async =>
          response(400, {'error': 'invalid_json'})));
    });

    test('surfaces 422 unsupported_command as client exception', () async {
      final client = Esp32Client(host: '10.0.0.2');
      await http.runWithClient(() async {
        expect(
          () => client.postCommand(
            id: 'cmd-8',
            type: CommandType.refillWater,
          ),
          throwsA(
            isA<Esp32ClientException>()
                .having((e) => e.statusCode, 'statusCode', 422)
                .having(
                  (e) => e.serverError,
                  'serverError',
                  'unsupported_command',
                ),
          ),
        );
      }, () => MockClient((request) async =>
          response(422, {'error': 'unsupported_command'})));
    });

    test('falls back to command status after transport timeout', () async {
      final client = Esp32Client(host: '10.0.0.2');
      await http.runWithClient(() async {
        final result = await client.postCommand(
          id: 'cmd-5',
          type: CommandType.emergencyStop,
        );
        expect(result.status, CommandStatus.executed);
        expect(result.reason, 'executed by ESP32');
      }, () => MockClient((request) async {
        if (request.method == 'POST') throw TimeoutException('timed out');
        expect(request.url.queryParameters['id'], 'cmd-5');
        return response(200, {
          'id': 'cmd-5',
          'type': 'emergency_stop',
          'state': 'executed',
          'executed': true,
          'reason': 'executed by ESP32',
        });
      }));
    });

    test('returns uncertain when post and status lookup fail', () async {
      final client = Esp32Client(host: '10.0.0.2');
      await http.runWithClient(() async {
        final result = await client.postCommand(
          id: 'cmd-6',
          type: CommandType.feedNow,
        );
        expect(result.status, CommandStatus.uncertain);
        expect(
          result.reason,
          'No confirmation from ESP32 — check live telemetry before retrying',
        );
      }, () => MockClient((request) async {
        if (request.method == 'POST') throw const SocketException('offline');
        throw const SocketException('offline');
      }));
    });
  });
}
