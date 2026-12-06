import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:senzu_term/data/services/thoth_dock_service.dart';
import 'package:senzu_term/ui/features/dock/thoth_dock_sheets.dart' show splitShellArgs;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ThothDockService bridges status, resources, pull progress, exec, and log streams', () async {
    const dockChannel = MethodChannel('test.herdr.term/dock');
    const eventsChannel = EventChannel('test.herdr.term/dock_events');

    MockStreamHandlerEventSink? sink;
    final calls = <(String, Object?)>[];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(
        onListen: (_, events) => sink = events,
        onCancel: (_) => sink = null,
      ),
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      dockChannel,
      (call) async {
        calls.add((call.method, call.arguments));
        switch (call.method) {
          case 'getStatus':
            return {
              'bundled': true,
              'status': 'RUNNING',
              'socketPath': '/run/thothdock/thothdock.sock',
              'rootfsReady': true,
              'version': {'Version': '0.4.0', 'ApiVersion': '1.41', 'Os': 'linux', 'Arch': 'arm64'},
              'processGuard': {
                'guard': {
                  'level': 'warn',
                  'count': 28,
                  'cap': 32,
                  'pendingContainers': 0,
                  'message': '28/32 processes observed',
                },
              },
            };
          case 'listContainers':
            return {
              'containers': [
                {
                  'Id': 'c1234567890abcdef',
                  'Names': ['/demo'],
                  'Image': 'busybox:latest',
                  'Command': 'sh -c "sleep 60"',
                  'State': 'running',
                  'Status': 'Up 10 seconds',
                  'Created': 1700000000,
                  'HostConfig': {'NetworkMode': 'bridge'},
                  'Ports': [
                    {'IP': '127.0.0.1', 'PrivatePort': 80, 'PublicPort': 8080, 'Type': 'tcp'},
                  ],
                  'Mounts': [
                    {'Type': 'volume', 'Name': 'data', 'Source': '/v/data', 'Destination': '/data', 'RW': true},
                  ],
                },
              ],
            };
          case 'listImages':
            return {
              'images': [
                {
                  'Id': 'sha256:abcdef1234567890',
                  'RepoTags': ['busybox:latest'],
                  'Size': 2097152,
                  'Created': 1700000000,
                },
              ],
            };
          case 'listVolumes':
            return {
              'Volumes': [
                {
                  'Name': 'data',
                  'Driver': 'local',
                  'Mountpoint': '/var/lib/thothdock/volumes/data/_data',
                  'CreatedAt': '2026-10-10T00:00:00Z',
                  'Scope': 'local',
                },
              ],
            };
          case 'listNetworks':
            return {
              'networks': [
                {
                  'Id': 'net-1',
                  'Name': 'bridge',
                  'Driver': 'bridge',
                  'Scope': 'local',
                  'ThothDock': {'Builtin': true, 'Summary': 'Rootless bridge'},
                },
              ],
            };
          case 'pullImage':
            sink?.success({
              'event': 'dock.pull_progress',
              'reference': 'alpine:latest',
              'status': 'Downloading',
              'layerId': 'layer1',
              'current': 50,
              'total': 100,
            });
            return {'reference': 'alpine:latest', 'status': 'pulled'};
          case 'execContainer':
            return {'exitCode': 0, 'stdout': 'Linux aarch64\n', 'stderr': '', 'truncated': false};
          case 'removeVolume':
            throw PlatformException(code: 'conflict', message: 'volume is in use');
          default:
            return const <String, dynamic>{};
        }
      },
    );

    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(dockChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventsChannel, null);
    });

    final dock = ThothDockService(methodChannel: dockChannel, eventChannel: eventsChannel);
    addTearDown(dock.dispose);

    await dock.attach();
    expect(dock.status.isRunning, isTrue);
    expect(dock.status.version, '0.4.0');
    expect(dock.status.guard?.isWarning, isTrue);
    expect(dock.containers.length, 1);
    expect(dock.containers.first.name, 'demo');
    expect(dock.containers.first.ports.first.label, '127.0.0.1:8080→80/tcp');
    expect(dock.images.first.primaryTag, 'busybox:latest');
    expect(dock.volumes.first.name, 'data');
    expect(dock.networks.first.builtin, isTrue);

    await dock.pullImage('alpine:latest');
    expect(dock.pullProgress?.done, isTrue);

    final execRes = await dock.execContainer('demo', ['uname', '-a']);
    expect(execRes.exitCode, 0);
    expect(execRes.stdout, 'Linux aarch64\n');

    await expectLater(
      dock.removeVolume('data'),
      throwsA(isA<DockException>().having((e) => e.code, 'code', 'conflict')),
    );

    final logEvents = <({String containerId, String text, String? error})>[];
    final sub = dock.logChunks.listen(logEvents.add);
    sink?.success({'event': 'dock.log_chunk', 'containerId': 'c1', 'text': 'hello\n'});
    await Future<void>.delayed(Duration.zero);
    expect(logEvents.single.text, 'hello\n');
    await sub.cancel();

    sink?.success({'event': 'dock.status', 'bundled': true, 'status': 'STOPPED', 'rootfsReady': true});
    await Future<void>.delayed(Duration.zero);
    expect(dock.status.status, DockEngineStatus.stopped);
    expect(dock.containers, isEmpty);
  });

  test('splitShellArgs handles quotes and escapes', () {
    expect(
      splitShellArgs('sh -c "echo \'hello world\' && ls -la"'),
      ['sh', '-c', "echo 'hello world' && ls -la"],
    );
    expect(splitShellArgs('  '), isEmpty);
  });

  test('ThothDockService prevents duplicate deletions, classifies conflicts, and reconciles timeouts', () async {
    const dockChannel = MethodChannel('test.herdr.term/dock_reconcile');
    const eventsChannel = EventChannel('test.herdr.term/dock_reconcile_events');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );

    var containers = <Map<String, Object?>>[
      {
        'Id': 'c-restarting',
        'Names': ['/worker'],
        'Image': 'postgres:17-alpine',
        'ImageID': 'sha256:pg17',
        'Command': 'postgres',
        'State': 'restarting',
        'Status': 'Restarting (1) 2 seconds ago',
        'Created': 1700000010,
        'Mounts': [
          {'Type': 'volume', 'Name': 'pgdata', 'Source': '/v/pgdata', 'Destination': '/var/lib/postgresql/data', 'RW': true},
        ],
      },
      {
        'Id': 'c-slow',
        'Names': ['/slow-ctr'],
        'Image': 'busybox:latest',
        'ImageID': 'sha256:bb',
        'Command': 'sleep 10',
        'State': 'exited',
        'Status': 'Exited (0) 5 seconds ago',
        'Created': 1700000005,
        'Mounts': <Object?>[],
      },
    ];
    var volumes = <Map<String, Object?>>[
      {'Name': 'pgdata', 'Driver': 'local', 'Mountpoint': '/v/pgdata'},
      {'Name': 'slow-vol', 'Driver': 'local', 'Mountpoint': '/v/slow-vol'},
    ];
    var images = <Map<String, Object?>>[
      {'Id': 'sha256:pg17', 'RepoTags': ['postgres:17-alpine'], 'Size': 1000, 'Created': 1700000000},
      {'Id': 'sha256:bb', 'RepoTags': ['busybox:latest'], 'Size': 500, 'Created': 1700000000},
    ];

    var slowInspectCalls = 0;
    final holdDeleteCompleter = Completer<void>();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      dockChannel,
      (call) async {
        switch (call.method) {
          case 'getStatus':
            return {
              'bundled': true,
              'status': 'RUNNING',
              'socketPath': '/run/thothdock/thothdock.sock',
              'rootfsReady': true,
            };
          case 'listContainers':
            return {'containers': containers};
          case 'listImages':
            return {'images': images};
          case 'listVolumes':
            return {'Volumes': volumes};
          case 'listNetworks':
            return {'networks': const <Object?>[]};
          case 'removeVolume':
            final args = call.arguments as Map;
            final name = args['name'] as String;
            if (name == 'slow-vol') {
              await holdDeleteCompleter.future;
              return const <String, Object?>{};
            }
            throw PlatformException(code: 'timeout', message: 'read timed out');
          case 'removeContainer':
            final args = call.arguments as Map;
            final id = args['id'] as String;
            if (id == 'c-slow') {
              throw PlatformException(code: 'timeout', message: 'read timed out');
            }
            return const <String, Object?>{};
          case 'inspectContainer':
            final args = call.arguments as Map;
            final id = args['id'] as String;
            if (id == 'c-slow') {
              slowInspectCalls++;
              if (slowInspectCalls == 1) {
                return {
                  'Id': 'c-slow',
                  'Name': '/slow-ctr',
                  'State': {'Status': 'removing', 'Running': false, 'Restarting': false, 'ExitCode': 0},
                  'Config': {'Image': 'busybox:latest'},
                };
              }
              containers = containers.where((c) => c['Id'] != 'c-slow').toList();
              throw PlatformException(code: 'not_found', message: 'no such container');
            }
            return const <String, Object?>{};
          default:
            return const <String, Object?>{};
        }
      },
    );

    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(dockChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventsChannel, null);
    });

    final dock = ThothDockService(
      methodChannel: dockChannel,
      eventChannel: eventsChannel,
      reconcilePollInterval: const Duration(milliseconds: 5),
      reconcileMaxAttempts: 3,
    );
    addTearDown(dock.dispose);
    await dock.attach();

    // Restarting container is active, not stopped, and matches volume + image.
    final worker = dock.containers.firstWhere((c) => c.id == 'c-restarting');
    expect(worker.isRestarting, isTrue);
    expect(worker.isActive, isTrue);
    expect(worker.isStopped, isFalse);
    expect(dock.containersUsingVolume('pgdata').map((c) => c.name), ['worker']);

    // Image conflict analysis: restarting container blocks force; stopped allows explicit force; arbitrary 409 does not.
    final pgImg = dock.images.firstWhere((i) => i.id == 'sha256:pg17');
    final runningAnalysis = dock.analyzeImageConflict(
      pgImg,
      'conflict: unable to delete pg17 (cannot be forced) - image is being used by running container c-restarting',
    );
    expect(runningAnalysis.blockedByRunning, isTrue);
    expect(runningAnalysis.canOfferForce, isFalse);

    final bbImg = dock.images.firstWhere((i) => i.id == 'sha256:bb');
    final stoppedAnalysis = dock.analyzeImageConflict(
      bbImg,
      'conflict: unable to delete bb (must be forced) - image is being used by stopped container c-slow',
    );
    expect(stoppedAnalysis.blockedByRunning, isFalse);
    expect(stoppedAnalysis.canOfferForce, isTrue);

    final arbitrary409 = dock.analyzeImageConflict(bbImg, 'conflict: custom lock error');
    expect(arbitrary409.canOfferForce, isFalse);

    // Duplicate concurrent deletion is blocked.
    final firstDelete = dock.removeVolume('slow-vol');
    expect(dock.isDeletingVolume('slow-vol'), isTrue);
    await expectLater(
      dock.removeVolume('slow-vol'),
      throwsA(isA<DockException>().having((e) => e.code, 'code', 'already_in_progress')),
    );
    holdDeleteCompleter.complete();
    final volRes = await firstDelete;
    expect(volRes.isConfirmedDeleted, isTrue);
    expect(dock.isDeletingVolume('slow-vol'), isFalse);

    // Timeout on container deletion reconciles through StatusRemoving -> 404 -> confirmed deleted.
    final ctrRes = await dock.removeContainer('c-slow');
    expect(ctrRes.isConfirmedDeleted, isTrue);
    expect(slowInspectCalls, 2);
    expect(dock.containers.any((c) => c.id == 'c-slow'), isFalse);

    // Timeout when resource remains present yields unknown outcome (not false success or hard error).
    final unknownVolRes = await dock.removeVolume('pgdata');
    expect(unknownVolRes.isUnknown, isTrue);
    expect(dock.volumes.any((v) => v.name == 'pgdata'), isTrue);
  });
}
