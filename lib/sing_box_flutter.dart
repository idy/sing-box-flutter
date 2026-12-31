/// Native sing-box VPN control for Android, iOS, macOS, Windows and Linux.
///
/// Install the native libbox artifacts and, for Network Extension mode, a Packet Tunnel extension
/// before using this library. See the package README for host setup.
library;

import 'dart:convert';

import 'sing_box_flutter_platform_interface.dart';
import 'src/events.dart';

export 'sing_box_flutter_linux.dart' show LinuxSingBoxFlutter;
export 'src/events.dart';

/// Controls the native VPN service independently of Flutter's UI lifecycle.
///
/// All instances refer to the same native VPN service. Cancelling an event
/// subscription does not stop the VPN; call [stop] explicitly. On Linux, exiting
/// the Flutter engine also stops its child core; mobile services are independent.
class SingBoxFlutter {
  /// Initializes platform integration without starting a VPN connection.
  ///
  /// In iOS and macOS NE mode, [appGroup] must match the shared App Group
  /// entitlement and [providerBundleIdentifier] identifies the Packet Tunnel
  /// extension. macOS user_tun mode requires neither identifier. Select the
  /// macOS backend at build time in the host pubspec.yaml.
  /// Android uses [notificationTitle] for its foreground-service notification.
  /// Windows requires a unique, stable [applicationId] shared by all versions of
  /// this application. Its case-sensitive value identifies persistent storage.
  /// Windows storage initialization requires an elevated application.
  Future<void> initialize({
    String? applicationId,
    String? appGroup,
    String? providerBundleIdentifier,
    String notificationTitle = 'sing-box',
  }) {
    if (applicationId != null &&
        !RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$')
            .hasMatch(applicationId)) {
      throw ArgumentError(
          'Application IDs must contain 1 to 128 ASCII identifier characters.');
    }
    for (final value in [appGroup, providerBundleIdentifier]) {
      if (value != null && value.trim().isEmpty) {
        throw ArgumentError('Apple identifiers must not be empty.');
      }
    }
    if (notificationTitle.trim().isEmpty) {
      throw ArgumentError('The notification title must not be empty.');
    }
    final platform = SingBoxFlutterPlatform.instance;
    if (platform is SingBoxFlutterApplicationIdentity) {
      if (applicationId == null) {
        throw ArgumentError(
            'This platform requires a stable applicationId when initializing the VPN.');
      }
      return (platform as SingBoxFlutterApplicationIdentity)
          .initializeForApplication(
        applicationId: applicationId,
        notificationTitle: notificationTitle,
      );
    }
    return platform.initialize(
      appGroup: appGroup,
      providerBundleIdentifier: providerBundleIdentifier,
      notificationTitle: notificationTitle,
    );
  }

  /// The version of the libbox core actually linked into this application.
  Future<String> getVersion() => SingBoxFlutterPlatform.instance.getVersion();

  /// Checks sing-box JSON without connecting.
  ///
  /// Android, Windows and Linux use native engine validation. iOS performs structural and
  /// compiled-capability preflight in the app; the extension performs full engine
  /// validation during startup, so a successful preflight cannot guarantee start.
  /// macOS user_tun requires an idle runtime and returns `busy` while a check,
  /// connection startup, active tunnel, or teardown owns the native resources.
  /// Invalid JSON is rejected locally without including its contents in errors.
  Future<void> checkConfig(String config) {
    _validateConfig(config);
    return SingBoxFlutterPlatform.instance.checkConfig(config);
  }

  /// Requests the operating system's VPN permission.
  ///
  /// Returns false when consent is denied or cancelled. Android requires an
  /// attached Activity; iOS and macOS NE install the configured VPN profile.
  /// macOS user_tun checks administrator privileges and returns false when absent;
  /// it does not display an elevation dialog or install a privileged helper.
  /// Windows checks whether the application is elevated without launching UAC.
  /// Linux probes TUN access and requires capabilities on its bundled helper;
  /// no dialog opens.
  Future<bool> requestPermission() =>
      SingBoxFlutterPlatform.instance.requestPermission();

  /// Starts the native service with a complete sing-box JSON configuration.
  ///
  /// Completion means the request was accepted. Observe [status] for the actual
  /// connection outcome. Permission must be granted before starting.
  Future<void> start({required String config, String name = 'sing-box'}) {
    _validateConfig(config);
    if (name.trim().isEmpty || name.length > 128) {
      throw ArgumentError('The profile name must contain 1 to 128 characters.');
    }
    return SingBoxFlutterPlatform.instance.start(config: config, name: name);
  }

  /// Stops the native VPN service and releases its tunnel and core.
  Future<void> stop() => SingBoxFlutterPlatform.instance.stop();

  /// Queries native state, including after the Flutter UI has restarted.
  Future<VpnStatus> getStatus() => SingBoxFlutterPlatform.instance.getStatus();

  /// Queries cumulative traffic statistics for the active native tunnel.
  ///
  /// Returns [VpnTrafficStats.zero] when disconnected or on backends that do
  /// not report tunnel traffic counters.
  Future<VpnTrafficStats> getTraffic() =>
      SingBoxFlutterPlatform.instance.getTraffic();

  /// Resets active network sockets, endpoints, and DNS caches for the active
  /// native tunnel.
  ///
  /// Completes as a no-op when disconnected or on backends that manage
  /// network recovery automatically.
  Future<void> resetNetwork() => SingBoxFlutterPlatform.instance.resetNetwork();

  /// Broadcast native events. Each new native subscription receives its status.
  Stream<SingBoxEvent> get events => SingBoxFlutterPlatform.instance.events;

  /// Native connection-state changes. A UI subscription does not own the VPN.
  Stream<VpnStatus> get status =>
      events.where((event) => event is VpnStatus).cast<VpnStatus>();

  /// Optional sanitized diagnostics; availability depends on the native backend.
  Stream<SingBoxLog> get logs =>
      events.where((event) => event is SingBoxLog).cast<SingBoxLog>();

  static void _validateConfig(String config) {
    Object? decoded;
    try {
      decoded = jsonDecode(config);
    } on FormatException {
      throw const FormatException('Configuration must be valid sing-box JSON.');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Configuration must be a JSON object.');
    }
  }
}
