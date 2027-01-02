/// The lifecycle of the native VPN service.
enum VpnConnectionState {
  /// No VPN connection is active.
  disconnected,

  /// The native service is establishing its tunnel.
  connecting,

  /// Both the native tunnel and sing-box core have started.
  connected,

  /// The service is releasing its tunnel and core.
  disconnecting,

  /// A native operation failed. Inspect [VpnStatus.message] for context.
  error,
}

/// An event from the native service. Events never contain configuration JSON.
sealed class SingBoxEvent {
  const SingBoxEvent();

  /// Decodes a platform event. Unknown or malformed events fail explicitly.
  factory SingBoxEvent.fromMap(Map<Object?, Object?> value) {
    switch (value['type']) {
      case 'status':
        return VpnStatus.fromMap(value);
      case 'log':
        final level = value['level'];
        final message = value['message'];
        if (level is! String || message is! String) {
          throw const FormatException('Malformed native log event.');
        }
        return SingBoxLog(level: level, message: message);
      default:
        throw const FormatException('Unknown native event type.');
    }
  }
}

/// A connection status reported by the native VPN service.
final class VpnStatus extends SingBoxEvent {
  /// Creates an immutable status value.
  const VpnStatus({
    required this.state,
    this.message,
    this.status,
    this.networkPaused = false,
    this.devicePaused = false,
    this.reasserting = false,
    this.defaultInterface,
    this.networkPath,
  });

  /// Decodes a native status response.
  factory VpnStatus.fromMap(Map<Object?, Object?> value) {
    final name = value['state'];
    final message = value['message'];
    final status = value['status'];
    final networkPaused = value['networkPaused'];
    final devicePaused = value['devicePaused'];
    final reasserting = value['reasserting'];
    final defaultInterface = value['defaultInterface'];
    final networkPath = value['networkPath'];
    if (name is! String ||
        (message != null && message is! String) ||
        (status != null && status is! String) ||
        (networkPaused != null && networkPaused is! bool) ||
        (devicePaused != null && devicePaused is! bool) ||
        (reasserting != null && reasserting is! bool) ||
        (defaultInterface != null && defaultInterface is! String) ||
        (networkPath != null && networkPath is! String)) {
      throw const FormatException('Malformed native VPN status.');
    }
    final states =
        VpnConnectionState.values.where((state) => state.name == name);
    if (states.isEmpty) {
      throw const FormatException('Unknown native VPN state.');
    }
    final detailedStatus = status as String?;
    final iface = defaultInterface as String?;
    final path = networkPath as String?;
    return VpnStatus(
      state: states.single,
      message: message as String?,
      status: (detailedStatus != null && detailedStatus.isNotEmpty)
          ? detailedStatus
          : null,
      networkPaused: (networkPaused as bool?) ?? false,
      devicePaused: (devicePaused as bool?) ?? false,
      reasserting: (reasserting as bool?) ?? false,
      defaultInterface: (iface != null && iface.isNotEmpty) ? iface : null,
      networkPath: (path != null && path.isNotEmpty) ? path : null,
    );
  }

  /// The current native connection state.
  final VpnConnectionState state;

  /// A diagnostic message, if provided by the native service.
  final String? message;

  /// Optional finer-grained native engine status (for example `connected`,
  /// `network_paused`, `paused`, or `reasserting`).
  final String? status;

  /// Whether the native core is paused waiting for a physical network interface.
  final bool networkPaused;

  /// Whether the native core is paused while the device is asleep/idle.
  final bool devicePaused;

  /// Whether an Apple Network Extension is temporarily reasserting tunnel
  /// settings (for example during an interface handoff or DNS cache flush)
  /// while the active VPN session stays connected.
  final bool reasserting;

  /// The active physical default interface name, when reported by the backend.
  final String? defaultInterface;

  /// Optional sanitized diagnostic summary of the OS network path (interface
  /// names/types and capability flags only; never IPs, SSIDs, or credentials).
  final String? networkPath;

  /// Whether the native core and tunnel are connected.
  bool get isConnected => state == VpnConnectionState.connected;

  @override
  String toString() => 'VpnStatus(${state.name})';
}

/// Cumulative traffic statistics for the active native VPN tunnel.
final class VpnTrafficStats {
  /// Creates an immutable traffic statistics snapshot.
  const VpnTrafficStats({
    required this.uploadBytes,
    required this.downloadBytes,
    this.connectedAt,
  });

  /// Empty traffic statistics used when disconnected or unavailable.
  const VpnTrafficStats.zero()
      : uploadBytes = 0,
        downloadBytes = 0,
        connectedAt = null;

  /// Decodes a native traffic response.
  factory VpnTrafficStats.fromMap(Map<Object?, Object?> value) {
    final upload = _readNonNegativeInt(value['uploadBytes'], 'uploadBytes');
    final download =
        _readNonNegativeInt(value['downloadBytes'], 'downloadBytes');
    final connectedAtMillis =
        _readNonNegativeInt(value['connectedAt'], 'connectedAt');
    return VpnTrafficStats(
      uploadBytes: upload,
      downloadBytes: download,
      connectedAt: connectedAtMillis > 0
          ? DateTime.fromMillisecondsSinceEpoch(connectedAtMillis, isUtc: true)
          : null,
    );
  }

  /// Total bytes uploaded through the active tunnel.
  final int uploadBytes;

  /// Total bytes downloaded through the active tunnel.
  final int downloadBytes;

  /// UTC timestamp when the active tunnel connected, or null when disconnected.
  final DateTime? connectedAt;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VpnTrafficStats &&
          uploadBytes == other.uploadBytes &&
          downloadBytes == other.downloadBytes &&
          connectedAt == other.connectedAt;

  @override
  int get hashCode => Object.hash(uploadBytes, downloadBytes, connectedAt);

  @override
  String toString() =>
      'VpnTrafficStats(uploadBytes: $uploadBytes, downloadBytes: $downloadBytes, connectedAt: $connectedAt)';

  static int _readNonNegativeInt(Object? raw, String field) {
    if (raw == null) return 0;
    if (raw is int && raw >= 0) return raw;
    throw FormatException('Malformed native VPN traffic $field.');
  }
}

/// An optional, sanitized native diagnostic log entry.
final class SingBoxLog extends SingBoxEvent {
  /// Creates a log entry.
  const SingBoxLog({required this.level, required this.message});

  /// Native severity, such as `info`, `warn`, or `error`.
  final String level;

  /// The diagnostic text. Do not treat logs as an authentication API.
  final String message;
}
