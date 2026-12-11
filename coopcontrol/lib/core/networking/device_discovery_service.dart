import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'esp32_client.dart';

/// UDP port the ESP32 listens on for discovery probes/beacons.
/// Mirrors UDP_DISCOVERY_PORT in firmware/esp32/include/config/system_config.h.
const int kUdpDiscoveryPort = 42109;

/// UDP payload the app broadcasts to solicit an immediate announce reply.
const String kUdpDiscoverProbe = 'COOPCONTROL_DISCOVER';

/// A candidate ESP32 endpoint learned from a UDP announce or an mDNS service.
class DiscoveredDevice {
  final String ip;
  final int port;
  final String deviceId;
  final String firmware;

  /// True when the announce/beacon reports the 30 s pairing window is open.
  final bool pairingOpen;

  const DiscoveredDevice({
    required this.ip,
    this.port = 80,
    this.deviceId = '',
    this.firmware = '',
    this.pairingOpen = false,
  });

  String get endpointKey => '$ip:$port';
}

/// A candidate that passed GET /health verification (device_id matched when
/// an expected id is configured).
class VerifiedEndpoint {
  final String host;
  final int port;
  final String deviceId;
  final String firmware;

  /// True when GET /health reported the pairing window is open.
  final bool pairingOpen;

  const VerifiedEndpoint({
    required this.host,
    required this.port,
    this.deviceId = '',
    this.firmware = '',
    this.pairingOpen = false,
  });
}

/// Probes a candidate (ip, port) via GET /health. Returns the health snapshot
/// or null when the candidate is unreachable or fails verification.
typedef HealthProbe = Future<Esp32Health?> Function(String ip, int port);

/// Injectable stream factories — tests substitute fakes so no real sockets or
/// multicast are needed.
typedef CandidateStreamFactory = Stream<DiscoveredDevice> Function();

/// Multi-layer LAN discovery for the ESP32:
///   1. UDP broadcast probe + announce/beacon listener (RawDatagramSocket)
///   2. Cloud-synced `devices.last_local_ip` fallback candidate
/// Every candidate is verified with GET /health (1500 ms timeout) and must
/// match [expectedDeviceId] when one is configured.
class DeviceDiscoveryService {
  /// Supabase device_id the ESP32 must report; empty/null = accept any.
  final String? expectedDeviceId;

  /// How long a scan collects candidates before giving up.
  final Duration scanTimeout;

  /// Last-known LAN endpoint synced from Supabase (`devices.last_local_ip`),
  /// probed as a tertiary candidate when UDP/mDNS find nothing.
  final String? cloudFallbackHost;
  final int cloudFallbackPort;

  /// Injectable /health probe (defaults to a real Esp32Client call).
  final HealthProbe? healthProbe;

  /// Injectable UDP candidate stream (defaults to real socket I/O).
  final CandidateStreamFactory? udpStreamFactory;

  DeviceDiscoveryService({
    this.expectedDeviceId,
    this.scanTimeout = const Duration(seconds: 4),
    this.cloudFallbackHost,
    this.cloudFallbackPort = 80,
    this.healthProbe,
    this.udpStreamFactory,
  });

  /// Returns true when [deviceId] satisfies the configured expectation.
  bool matchesDeviceId(String? deviceId) {
    final expected = expectedDeviceId;
    if (expected == null || expected.isEmpty) return true;
    return deviceId == expected;
  }

  /// Parse a UDP payload into a [DiscoveredDevice]. Returns null for anything
  /// that is not a `coopcontrol_announce` JSON packet.
  static DiscoveredDevice? parseAnnouncePacket(String payload) {
    final trimmed = payload.trim();
    if (!trimmed.startsWith('{')) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['type'] != 'coopcontrol_announce') return null;
      final ip = decoded['ip'] as String?;
      if (ip == null || ip.isEmpty) return null;
      return DiscoveredDevice(
        ip: ip,
        port: (decoded['port'] as num?)?.toInt() ?? 80,
        deviceId: decoded['device_id'] as String? ?? '',
        firmware: decoded['firmware'] as String? ?? '',
        pairingOpen: decoded['pairing_open'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  /// Run one discovery pass for the BOUND controller. Returns null
  /// immediately when no expected device id is configured — the app never
  /// auto-connects to an unpaired controller.
  Future<VerifiedEndpoint?> discover() async {
    final expected = expectedDeviceId;
    if (expected == null || expected.isEmpty) return null;

    final candidates = <String, DiscoveredDevice>{};
    final completer = Completer<VerifiedEndpoint?>();
    final subs = <StreamSubscription<DiscoveredDevice>>[];
    Timer? timeout;

    void onCandidate(DiscoveredDevice d) {
      if (completer.isCompleted) return;
      if (!Esp32SettingsHost.isValidHost(d.ip)) return;
      if (candidates.containsKey(d.endpointKey)) return;
      candidates[d.endpointKey] = d;
      _verify(d).then((verified) {
        if (verified != null && !completer.isCompleted) {
          completer.complete(verified);
        }
      });
    }

    subs.add(_udpStream().listen(onCandidate));

    // Tertiary candidate: the last LAN endpoint the ESP32 synced to Supabase.
    // Still verified via /health like every other candidate.
    final fbHost = cloudFallbackHost;
    if (fbHost != null && fbHost.isNotEmpty) {
      onCandidate(
        DiscoveredDevice(ip: fbHost, port: cloudFallbackPort),
      );
    }

    timeout = Timer(scanTimeout, () {
      if (!completer.isCompleted) completer.complete(null);
    });

    final result = await completer.future;
    timeout.cancel();
    for (final sub in subs) {
      await sub.cancel();
    }
    return result;
  }

  Future<VerifiedEndpoint?> _verify(DiscoveredDevice d) async {
    if (d.deviceId.isNotEmpty && !matchesDeviceId(d.deviceId)) return null;
    try {
      final health = await (healthProbe ?? _defaultHealthProbe)(d.ip, d.port);
      if (health == null) return null;
      if (!matchesDeviceId(health.deviceId)) return null;
      return VerifiedEndpoint(
        host: d.ip,
        port: d.port,
        deviceId: health.deviceId,
        firmware: health.firmware,
        pairingOpen: health.pairingOpen || d.pairingOpen,
      );
    } catch (_) {
      return null;
    }
  }

  /// Pairing-mode scan: broadcast a discovery probe, collect every candidate
  /// on the LAN for [scanTimeout], then probe each via GET /health and return
  /// all endpoints whose pairing window is currently open
  /// (`pairing_open == true`) with a non-empty device_id. Candidates whose
  /// beacon already advertised `pairing_open` are probed first.
  /// Unlike [discover], this does NOT require [expectedDeviceId] — pairing
  /// exists precisely to bind a not-yet-paired controller.
  Future<List<VerifiedEndpoint>> discoverPairableDevices() async {
    final candidates = <String, DiscoveredDevice>{};
    final sub = _udpStream().listen((d) {
      if (!Esp32SettingsHost.isValidHost(d.ip)) return;
      if (candidates.containsKey(d.endpointKey)) return;
      candidates[d.endpointKey] = d;
    });

    await Future.delayed(scanTimeout);
    await sub.cancel();

    // Prioritize beacons that already advertise an open pairing window.
    final ordered = candidates.values.toList()
      ..sort(
        (a, b) =>
            (b.pairingOpen ? 1 : 0) - (a.pairingOpen ? 1 : 0),
      );

    final probe = healthProbe ?? _defaultPairHealthProbe;
    final verified = await Future.wait(
      ordered.map((d) async {
        try {
          final health = await probe(d.ip, d.port);
          if (health == null) return null;
          if (!health.pairingOpen || health.deviceId.isEmpty) return null;
          return VerifiedEndpoint(
            host: d.ip,
            port: d.port,
            deviceId: health.deviceId,
            firmware: health.firmware,
            pairingOpen: true,
          );
        } catch (_) {
          return null;
        }
      }),
    );
    return verified.whereType<VerifiedEndpoint>().toList();
  }

  Future<Esp32Health?> _defaultHealthProbe(String ip, int port) async {
    try {
      final client = Esp32Client(
        host: ip,
        port: port,
        timeout: const Duration(milliseconds: 1500),
        expectedDeviceId:
            (expectedDeviceId != null && expectedDeviceId!.isNotEmpty)
            ? expectedDeviceId
            : null,
      );
      return await client.getHealth();
    } catch (_) {
      return null;
    }
  }

  /// /health probe for pairing scans — deliberately no expectedDeviceId so
  /// any controller with an open pairing window is discoverable.
  Future<Esp32Health?> _defaultPairHealthProbe(String ip, int port) async {
    try {
      final client = Esp32Client(
        host: ip,
        port: port,
        timeout: const Duration(milliseconds: 1500),
      );
      return await client.getHealth();
    } catch (_) {
      return null;
    }
  }

  // ------------------------------------------------------------------
  // UDP LAN probe & beacon listener
  // ------------------------------------------------------------------

  Stream<DiscoveredDevice> _udpStream() {
    if (udpStreamFactory != null) return udpStreamFactory!();
    return _realUdpStream();
  }

  Stream<DiscoveredDevice> _realUdpStream() {
    late StreamController<DiscoveredDevice> controller;
    RawDatagramSocket? socket;

    controller = StreamController<DiscoveredDevice>(
      onListen: () async {
        try {
          socket = await RawDatagramSocket.bind(
            InternetAddress.anyIPv4,
            0,
            reuseAddress: true,
          );
        } catch (_) {
          // Broadcast/multicast may be blocked (VPN, hotspot, emulator).
          return;
        }
        socket!.broadcastEnabled = true;
        socket!.listen((event) {
          if (event != RawSocketEvent.read) return;
          final datagram = socket!.receive();
          if (datagram == null) return;
          final device = parseAnnouncePacket(
            utf8.decode(datagram.data, allowMalformed: true),
          );
          if (device != null) controller.add(device);
        });
        // Probe once; the ESP32 also emits a beacon every 5 s while connected.
        try {
          socket!.send(
            utf8.encode(kUdpDiscoverProbe),
            InternetAddress('255.255.255.255'),
            kUdpDiscoveryPort,
          );
        } catch (_) {}
      },
      onCancel: () async {
        socket?.close();
        socket = null;
        await controller.close();
      },
    );
    return controller.stream;
  }
}

/// Host validation helper kept here so the discovery layer can reject
/// malformed announce payloads without importing the settings controller.
abstract final class Esp32SettingsHost {
  static bool isValidHost(String host) {
    final h = host.trim();
    if (h.isEmpty || h.length > 253) return false;
    if (h.contains(' ')) return false;
    final ipv4 = RegExp(r'^(\d{1,3}\.){3}\d{1,3}$');
    if (ipv4.hasMatch(h)) {
      return h.split('.').every((o) => int.parse(o) <= 255);
    }
    return RegExp(
      r'^[A-Za-z0-9]([A-Za-z0-9\-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9\-]*[A-Za-z0-9])?)*$',
    ).hasMatch(h);
  }
}
