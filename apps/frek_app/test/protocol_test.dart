import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/protocol.dart';

void main() {
  group('UiEvent.parse', () {
    test('ready', () {
      final event = UiEvent.parse({'type': 'ready', 'version': '0.1.0', 'platform': 'macos'});
      expect(event, isA<ReadyEvent>());
      expect((event! as ReadyEvent).version, '0.1.0');
    });

    test('signaling connected and disconnected', () {
      final up = UiEvent.parse({'type': 'signaling', 'connected': true, 'deviceId': '123456789'});
      expect((up! as SignalingEvent).deviceId, '123456789');
      final down = UiEvent.parse({'type': 'signaling', 'connected': false, 'reason': 'closed'});
      expect((down! as SignalingEvent).connected, isFalse);
      expect((down as SignalingEvent).reason, 'closed');
    });

    test('host ready carries the identity and the one-time password', () {
      final event = UiEvent.parse({
        'type': 'host.ready',
        'deviceId': '987654321',
        'password': 'ABCD2345',
      });
      final ready = event! as HostReadyEvent;
      expect(ready.deviceId, '987654321');
      expect(ready.password, 'ABCD2345');
    });

    test('session variants', () {
      final connecting = UiEvent.parse({
        'type': 'session',
        'role': 'viewer',
        'state': 'connecting',
        'peer': '123456789',
      })!;
      final event = connecting as SessionEvent;
      expect(event.role, SessionRole.viewer);
      expect(event.state, SessionState.connecting);
      expect(event.transport, isNull);

      final connected = UiEvent.parse({
        'type': 'session',
        'role': 'host',
        'state': 'connected',
        'peer': '123456789',
        'transport': 'relay',
      })!;
      expect((connected as SessionEvent).transport, LinkKind.relay);
    });

    test('stats, permissions, video config, control and error', () {
      expect(
        (UiEvent.parse({
              'type': 'stats',
              'role': 'host',
              'bitrateBps': 1200000,
              'fps': 31,
              'rttMs': 4,
              'loss': 0.01,
              'transport': 'quic',
            })!
            as StatsEvent)
            .bitrateBps,
        1200000,
      );
      final permissions = UiEvent.parse({'type': 'permissions', 'screen': false, 'input': true})!;
      expect((permissions as PermissionsEvent).screen, isFalse);
      expect(permissions.input, isTrue);
      final config = UiEvent.parse({
        'type': 'video.config',
        'codec': 'hev1.1.6.L153.B0',
        'width': 2560,
        'height': 1440,
        'fps': 30,
      })!;
      expect((config as VideoConfigEvent).width, 2560);
      final error = UiEvent.parse({'type': 'error', 'code': 'rng', 'message': 'boom'})!;
      expect((error as ErrorEvent).code, 'rng');
    });

    test('unknown events are ignored rather than fatal', () {
      expect(UiEvent.parse({'type': 'peer.list', 'peers': []}), isNull);
      expect(UiEvent.parse({'type': 'session', 'role': 'narrator', 'state': 'connected'}), isNull);
      expect(UiEvent.parse({'nothing': true}), isNull);
    });
  });

  group('UiCommand', () {
    test('uses the wire type strings the agent parses', () {
      expect(UiCommand.hostStart(), {'type': 'host.start', 'allowControl': true});
      expect(UiCommand.hostStart(allowControl: false), {
        'type': 'host.start',
        'allowControl': false,
      });
      expect(UiCommand.hostStop(), {'type': 'host.stop'});
      expect(UiCommand.hostRotatePassword(), {'type': 'host.rotatePassword'});
      expect(UiCommand.hostSetControl(allowed: false), {
        'type': 'host.setControl',
        'allowed': false,
      });
      expect(UiCommand.viewerDisconnect(), {'type': 'viewer.disconnect'});
      expect(UiCommand.viewerRequestKeyframe(), {'type': 'viewer.requestKeyframe'});
      expect(UiCommand.viewerReport(framesDropped: 3, decodeQueue: 0), {
        'type': 'viewer.report',
        'framesDropped': 3,
        'decodeQueue': 0,
      });
      expect(UiCommand.permissionsCheck(), {'type': 'permissions.check'});
      expect(UiCommand.permissionsRequest(), {'type': 'permissions.request'});
      expect(UiCommand.shutdown(), {'type': 'shutdown'});
    });

    test('viewer.connect lowercases codec names', () {
      final command = UiCommand.viewerConnect(
        deviceId: '123456789',
        password: 'ABCD2345',
        codecs: const ['h265', 'h264'],
      );
      expect(command['codecs'], ['h265', 'h264']);
      expect(command['deviceId'], '123456789');
    });
  });

  test('linkKindLabel names the transports the core has', () {
    expect(linkKindLabel(LinkKind.quic), contains('QUIC'));
    expect(linkKindLabel(LinkKind.relay), contains('Relay'));
    expect(linkKindLabel(null), contains('Unknown'));
  });
}
