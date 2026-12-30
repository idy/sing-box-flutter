## 0.3.2

- Add `getTraffic()` returning `VpnTrafficStats` (`uploadBytes`, `downloadBytes`,
  and `connectedAt`) backed by a lock-free router `ConnectionTracker` in
  `native/mobile` across Android, iOS, and macOS (both Network Extension and
  `user_tun` modes).

## 0.3.1

- Support Swift Package Manager on iOS and macOS alongside CocoaPods.
- Generate host-local packages for selected native cores, preserving the Go-free
  Network Extension app and separate PacketTunnel target, plus macOS user TUN.
- Validate the installed core selection before every Swift package compilation.

## 0.3.0

- Add Windows x64/ARM64 support with an app-owned native sing-box process and
  official Wintun adapter, retaining the public Dart VPN API.
- Verify selected Windows dependency graphs and sing-tun's embedded Wintun driver
  before execution; bundle the helper and official license through Flutter CMake
  with architecture and integrity guards.
- Add a Windows example runner, elevation setup guide, and Windows packaging CI.
- Add Linux x86_64/arm64 support with a bundled, source-built Go helper, native
  TUN/routing, configuration validation and connection events.
- Add Linux capabilities checks, automatic cleanup on application exit, source
  receipt validation in CMake, a GTK example and Linux CI/runtime smoke checks.
- Select compiled protocols, endpoints, DNS transports, TLS features, APIs and
  services through the host application's `sing_box_flutter.core` pubspec block.
- Build a thin mobile binding with only selected constructors using the pinned
  Tailscale Go toolchain; retain the existing Flutter VPN control API.
- Keep selected AAR/XCFramework outputs in the host project with source fingerprints,
  capability manifests and integrity checks in Gradle and CocoaPods.
- Link the Go engine only into the iOS Packet Tunnel extension. The main app uses
  structural/capability preflight; full native validation occurs before connecting.
- Add WGC minimal, WGC + WireGuard + Tailscale, and full mobile example profiles.
- Publish source and build tooling without universal precompiled libbox release
  assets. Build the native core from the host app before compiling Flutter.
- Preserve explicit legacy standard-core builds and historical artifact installs.

## 0.2.0

- Register a WGC endpoint in the existing libbox runtime, directly using
  `github.com/idy/wgc` and the sing-box userspace stack.
- Add native transport factory hooks and pin their adapter/build inputs.
- Preserve scoped private Go module access settings during native builds.
- Keep the existing Flutter API and Android/iOS platform implementation.

## 0.1.0

- Add Android and iOS native VPN control through typed Dart APIs.
- Add connection-state events, native configuration validation, explicit VPN
  consent, and service lifecycle management independent of the Flutter UI.
- Add Android foreground VpnService and an iOS Packet Tunnel provider for host
  extension targets.
- Pin sing-box 1.14.4 and the Tailscale Go toolchain for native core builds,
  including Tailscale endpoint support.
- Add a direct-routing example and host integration documentation.

Native core artifacts must be installed separately. iOS hosts must configure and
sign their own Packet Tunnel extension and matching App Group entitlements.
