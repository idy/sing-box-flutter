import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sing_box_flutter/sing_box_flutter.dart';
import 'package:sing_box_flutter/sing_box_flutter_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.idy.sing_box_flutter/methods');
  final calls = <MethodCall>[];
  final plugin = SingBoxFlutter();
  final originalPlatform = SingBoxFlutterPlatform.instance;

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'requestPermission') return true;
      return null;
    });
  });

  tearDown(() {
    SingBoxFlutterPlatform.instance = originalPlatform;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('initialization never starts a connection', () async {
    await plugin.initialize(
      applicationId: 'dev.idy.example',
      appGroup: 'group.dev.idy.example',
      providerBundleIdentifier: 'dev.idy.example.PacketTunnel',
    );
    expect(calls.map((call) => call.method), ['initialize']);
    expect(calls.single.arguments, {
      'appGroup': 'group.dev.idy.example',
      'providerBundleIdentifier': 'dev.idy.example.PacketTunnel',
      'notificationTitle': 'sing-box',
    });
  });

  test('legacy platform initialization overrides keep their contract',
      () async {
    final legacy = _LegacyPlatform();
    SingBoxFlutterPlatform.instance = legacy;
    await plugin.initialize(
      applicationId: 'dev.example.host',
      appGroup: 'group.dev.example.host',
      providerBundleIdentifier: 'dev.example.host.PacketTunnel',
      notificationTitle: 'Legacy host',
    );
    expect(legacy.initialization, {
      'appGroup': 'group.dev.example.host',
      'providerBundleIdentifier': 'dev.example.host.PacketTunnel',
      'notificationTitle': 'Legacy host',
    });
  });

  test('application identity is delivered through the optional capability',
      () async {
    final identified = _ApplicationPlatform();
    SingBoxFlutterPlatform.instance = identified;
    expect(() => plugin.initialize(), throwsArgumentError);
    expect(identified.applicationInitialization, isNull);
    await plugin.initialize(
      applicationId: 'dev.example.host',
      notificationTitle: 'Identified host',
    );
    expect(identified.applicationInitialization, {
      'applicationId': 'dev.example.host',
      'notificationTitle': 'Identified host',
    });
    expect(identified.initialization, isNull);
  });

  test('invalid JSON never reaches native code or leaks config in errors', () {
    const secret = '{"auth_key":"tskey-secret-that-must-not-leak"';
    expect(
      () => plugin.start(config: secret),
      throwsA(isA<FormatException>().having(
        (error) => error.toString().contains('tskey-secret'),
        'contains credentials',
        isFalse,
      )),
    );
    expect(calls, isEmpty);
  });

  test('non-object JSON and invalid names are rejected before starting', () {
    for (final config in ['[]', 'null', '42', '"text"']) {
      expect(() => plugin.checkConfig(config), throwsFormatException);
    }
    expect(() => plugin.start(config: '{}', name: ''), throwsArgumentError);
    expect(() => plugin.initialize(appGroup: ' '), throwsArgumentError);
    expect(
        () => plugin.initialize(applicationId: 'app/id'), throwsArgumentError);
    expect(calls, isEmpty);
  });

  test(
      'permission, start, resetNetwork and explicit stop are separate operations',
      () async {
    expect(await plugin.requestPermission(), isTrue);
    await plugin.start(config: '{"inbounds":[]}', name: 'Example');
    await plugin.resetNetwork();
    await plugin.stop();
    expect(calls.map((call) => call.method), [
      'requestPermission',
      'start',
      'resetNetwork',
      'stop',
    ]);
    expect(calls[1].arguments, {
      'config': '{"inbounds":[]}',
      'name': 'Example',
    });
  });

  test('status parsing preserves each native lifecycle state and health fields',
      () {
    for (final state in VpnConnectionState.values) {
      final status = SingBoxEvent.fromMap({
        'type': 'status',
        'state': state.name,
      }) as VpnStatus;
      expect(status.state, state);
      expect(status.isConnected, state == VpnConnectionState.connected);
      expect(status.status, isNull);
      expect(status.networkPaused, isFalse);
      expect(status.devicePaused, isFalse);
      expect(status.reasserting, isFalse);
      expect(status.defaultInterface, isNull);
      expect(status.networkPath, isNull);
    }

    final enriched = VpnStatus.fromMap({
      'type': 'status',
      'state': 'connected',
      'status': 'network_paused',
      'networkPaused': true,
      'devicePaused': true,
      'reasserting': true,
      'defaultInterface': 'pdp_ip0',
      'networkPath':
          'satisfied utun4#15(other) ipv4=true ipv6=false [preserve=pdp_ip0#7]',
    });
    expect(enriched.isConnected, isTrue);
    expect(enriched.status, 'network_paused');
    expect(enriched.networkPaused, isTrue);
    expect(enriched.devicePaused, isTrue);
    expect(enriched.reasserting, isTrue);
    expect(enriched.defaultInterface, 'pdp_ip0');
    expect(
      enriched.networkPath,
      'satisfied utun4#15(other) ipv4=true ipv6=false [preserve=pdp_ip0#7]',
    );

    final reasserting = VpnStatus.fromMap({
      'type': 'status',
      'state': 'connected',
      'status': 'reasserting',
      'reasserting': true,
    });
    expect(reasserting.isConnected, isTrue);
    expect(reasserting.state, VpnConnectionState.connected);
    expect(reasserting.status, 'reasserting');
    expect(reasserting.reasserting, isTrue);
    expect(reasserting.devicePaused, isFalse);

    final emptyOptional = VpnStatus.fromMap({
      'type': 'status',
      'state': 'connected',
      'status': '',
      'networkPaused': false,
      'devicePaused': false,
      'defaultInterface': '',
      'networkPath': '',
    });
    expect(emptyOptional.status, isNull);
    expect(emptyOptional.defaultInterface, isNull);
    expect(emptyOptional.networkPath, isNull);
  });

  test('sanitized lifecycle log events decode cleanly without breaking status',
      () {
    for (final message in const [
      'default_interface_changed',
      'sleep',
      'wake',
      'network_reset',
      'network_paused',
    ]) {
      final event = SingBoxEvent.fromMap({
        'type': 'log',
        'level': 'info',
        'message': message,
      });
      expect(event, isA<SingBoxLog>());
      final log = event as SingBoxLog;
      expect(log.level, 'info');
      expect(log.message, message);
    }
  });

  test('unknown native events and states do not masquerade as disconnected',
      () {
    expect(
      () => SingBoxEvent.fromMap({'type': 'unknown'}),
      throwsFormatException,
    );
    expect(
      () => VpnStatus.fromMap({'state': 'unknown'}),
      throwsFormatException,
    );
    expect(
      () => VpnStatus.fromMap({'state': 'connected', 'message': 1}),
      throwsFormatException,
    );
    expect(
      () => VpnStatus.fromMap({'state': 'connected', 'networkPaused': 'yes'}),
      throwsFormatException,
    );
    expect(
      () => VpnStatus.fromMap({'state': 'connected', 'devicePaused': 'yes'}),
      throwsFormatException,
    );
    expect(
      () => VpnStatus.fromMap({'state': 'connected', 'reasserting': 1}),
      throwsFormatException,
    );
    expect(
      () => VpnStatus.fromMap({'state': 'connected', 'status': 123}),
      throwsFormatException,
    );
    expect(
      () => VpnStatus.fromMap({'state': 'connected', 'defaultInterface': 42}),
      throwsFormatException,
    );
    expect(
      () => VpnStatus.fromMap({'state': 'connected', 'networkPath': 42}),
      throwsFormatException,
    );
  });

  test(
      'traffic stats decode epoch millis, preserve equality, and fail bad types',
      () {
    const zero = VpnTrafficStats.zero();
    expect(zero.uploadBytes, 0);
    expect(zero.downloadBytes, 0);
    expect(zero.connectedAt, isNull);
    expect(VpnTrafficStats.fromMap(const {}), zero);
    expect(
      VpnTrafficStats.fromMap(const {
        'uploadBytes': 0,
        'downloadBytes': 0,
        'connectedAt': 0,
      }),
      zero,
    );

    const epochMillis = 1700000000123;
    final stats = VpnTrafficStats.fromMap(const {
      'uploadBytes': 1024,
      'downloadBytes': 8192,
      'connectedAt': epochMillis,
    });
    final expected = VpnTrafficStats(
      uploadBytes: 1024,
      downloadBytes: 8192,
      connectedAt: DateTime.fromMillisecondsSinceEpoch(
        epochMillis,
        isUtc: true,
      ),
    );
    expect(stats, expected);
    expect(stats.hashCode, expected.hashCode);
    expect(stats.toString(), contains('1024'));
    expect(stats.toString(), contains('8192'));

    for (final malformed in [
      const {'uploadBytes': -1},
      const {'downloadBytes': '100'},
      const {'connectedAt': -5},
      const {'connectedAt': true},
    ]) {
      expect(() => VpnTrafficStats.fromMap(malformed), throwsFormatException);
    }
  });

  test(
      'legacy platform implementations default getTraffic to zero and resetNetwork to no-op',
      () async {
    final legacy = _LegacyPlatform();
    SingBoxFlutterPlatform.instance = legacy;
    expect(await plugin.getTraffic(), const VpnTrafficStats.zero());
    await plugin.resetNetwork();
  });
}

// Intentionally uses the original signature: adding a named parameter to the
// platform contract would make this downstream override fail to compile.
class _LegacyPlatform extends SingBoxFlutterPlatform {
  Map<String, Object?>? initialization;

  @override
  Future<void> initialize({
    String? appGroup,
    String? providerBundleIdentifier,
    required String notificationTitle,
  }) async {
    initialization = {
      'appGroup': appGroup,
      'providerBundleIdentifier': providerBundleIdentifier,
      'notificationTitle': notificationTitle,
    };
  }
}

class _ApplicationPlatform extends _LegacyPlatform
    implements SingBoxFlutterApplicationIdentity {
  Map<String, String>? applicationInitialization;

  @override
  Future<void> initializeForApplication({
    required String applicationId,
    required String notificationTitle,
  }) async {
    applicationInitialization = {
      'applicationId': applicationId,
      'notificationTitle': notificationTitle,
    };
  }
}
