import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:senzu_term/data/models/machine_profile.dart';
import 'package:senzu_term/data/models/web_bridge.dart';
import 'package:senzu_term/data/repositories/machine_connection.dart';
import 'package:senzu_term/data/services/herdr_api.dart';
import 'package:senzu_term/data/services/thoth_dock_service.dart';
import 'package:senzu_term/ui/core/kit.dart';
import 'package:senzu_term/ui/features/dock/thoth_dock_screen.dart';
import 'package:senzu_term/ui/features/web/web_preview_screen.dart';
import 'package:provider/provider.dart';

import '../support/fake_transport.dart';
import '../support/fake_webview.dart';
import 'hold_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('ThothDockScreen renders tabs, runs container exec, and pulls image', (tester) async {
    const dockChannel = MethodChannel('test.ui/dock');
    const eventsChannel = EventChannel('test.ui/dock_events');
    final pulledRefs = <String>[];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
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
              'version': {'Version': '0.4.0', 'ApiVersion': '1.41', 'Os': 'linux', 'Arch': 'arm64'},
            };
          case 'listContainers':
            return {
              'containers': [
                {
                  'Id': 'c111111111111',
                  'Names': ['/alpine-box'],
                  'Image': 'alpine:latest',
                  'Command': 'sleep 300',
                  'State': 'running',
                  'Status': 'Up 1 minute',
                  'Created': 1700000000,
                },
              ],
            };
          case 'inspectContainer':
            return {
              'Id': 'c111111111111',
              'Name': '/alpine-box',
              'State': {'Status': 'running', 'Running': true, 'Pid': 42, 'ExitCode': 0},
              'Config': {'Image': 'alpine:latest', 'Cmd': ['sleep', '300'], 'Tty': false},
              'HostConfig': {'NetworkMode': 'bridge', 'AutoRemove': false},
            };
          case 'execContainer':
            return {'exitCode': 0, 'stdout': 'thothdock-exec-ok\n', 'stderr': '', 'truncated': false};
          case 'listImages':
            return {
              'images': [
                {
                  'Id': 'sha256:1234567890abcdef',
                  'RepoTags': ['alpine:latest'],
                  'Size': 4194304,
                  'Created': 1700000000,
                },
              ],
            };
          case 'pullImage':
            final args = call.arguments as Map;
            pulledRefs.add(args['reference'] as String);
            return {'reference': args['reference'], 'status': 'pulled'};
          case 'listVolumes':
            return {
              'Volumes': [
                {
                  'Name': 'vol-data',
                  'Driver': 'local',
                  'Mountpoint': '/var/lib/thothdock/volumes/vol-data/_data',
                },
              ],
            };
          case 'listNetworks':
            return {
              'networks': [
                {
                  'Id': 'net-bridge',
                  'Name': 'bridge',
                  'Driver': 'bridge',
                  'Scope': 'local',
                  'ThothDock': {'Builtin': true, 'Summary': 'Rootless bridge'},
                },
              ],
            };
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

    await tester.pumpWidget(
      ChangeNotifierProvider<ThothDockService?>.value(
        value: dock,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const ThothDockScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Containers'), findsAtLeastNWidgets(2));
    expect(find.text('alpine-box'), findsOneWidget);

    // Open container detail sheet and execute a command.
    await tester.tap(find.text('alpine-box'));
    await tester.pumpAndSettle();
    expect(find.text('Run command (exec)'), findsOneWidget);

    await tester.tap(find.byTooltip('Execute'));
    await tester.pumpAndSettle();
    expect(find.text('Exit 0'), findsOneWidget);
    expect(find.text('thothdock-exec-ok\n'), findsOneWidget);

    // Dismiss container detail sheet.
    Navigator.of(tester.element(find.text('Run command (exec)'))).pop();
    await tester.pumpAndSettle();

    // Switch to Images tab and verify image list + Pull flow.
    await tester.tap(find.text('Images'));
    await tester.pumpAndSettle();
    expect(find.text('alpine:latest'), findsOneWidget);

    await tester.tap(find.byTooltip('Pull image'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(AppButton, 'Pull image'));
    await tester.pumpAndSettle();
    expect(pulledRefs, ['busybox:latest']);

    // Switch to Volumes & Networks tabs.
    await tester.tap(find.text('Volumes'));
    await tester.pumpAndSettle();
    expect(find.text('vol-data'), findsOneWidget);

    await tester.tap(find.text('Networks'));
    await tester.pumpAndSettle();
    expect(find.text('bridge'), findsOneWidget);
  });

  testWidgets('Image deletion tries normal first, handles 409 flows, shows loading, and updates list', (tester) async {
    const dockChannel = MethodChannel('test.ui/dock_images');
    const eventsChannel = EventChannel('test.ui/dock_images_events');
    final removeCalls = <(String, bool)>[];
    final slowDelete = Completer<void>();

    var images = <Map<String, Object?>>[
      {'Id': 'sha256:img_free', 'RepoTags': ['free:latest'], 'Size': 1024, 'Created': 1700000004},
      {'Id': 'sha256:img_stopped', 'RepoTags': ['stopped:latest'], 'Size': 2048, 'Created': 1700000003},
      {'Id': 'sha256:img_running', 'RepoTags': ['running:latest'], 'Size': 4096, 'Created': 1700000002},
      {'Id': 'sha256:img_weird409', 'RepoTags': ['weird:latest'], 'Size': 512, 'Created': 1700000001},
    ];
    final containers = <Map<String, Object?>>[
      {
        'Id': 'c-stopped',
        'Names': ['/stopped-ctr'],
        'Image': 'stopped:latest',
        'ImageID': 'sha256:img_stopped',
        'Command': 'sh',
        'State': 'exited',
        'Status': 'Exited (0)',
        'Created': 1700000000,
      },
      {
        'Id': 'c-running',
        'Names': ['/running-ctr'],
        'Image': 'running:latest',
        'ImageID': 'sha256:img_running',
        'Command': 'sleep 99',
        'State': 'running',
        'Status': 'Up 1m',
        'Created': 1700000000,
      },
    ];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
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
            return {'Volumes': const <Object?>[]};
          case 'listNetworks':
            return {'networks': const <Object?>[]};
          case 'removeImage':
            final args = call.arguments as Map;
            final name = args['name'] as String;
            final force = args['force'] == true;
            removeCalls.add((name, force));
            if (name == 'free:latest') {
              await slowDelete.future;
              images = images.where((i) => i['Id'] != 'sha256:img_free').toList();
              return {'untagged': ['free:latest'], 'deleted': ['sha256:img_free']};
            }
            if (name == 'stopped:latest') {
              if (!force) {
                throw PlatformException(
                  code: 'conflict',
                  message:
                      'conflict: unable to delete img_stopped (must be forced) - image is being used by stopped container c-stopped',
                );
              }
              images = images.where((i) => i['Id'] != 'sha256:img_stopped').toList();
              return {'untagged': ['stopped:latest'], 'deleted': ['sha256:img_stopped']};
            }
            if (name == 'running:latest') {
              throw PlatformException(
                code: 'conflict',
                message:
                    'conflict: unable to delete img_running (cannot be forced) - image is being used by running container c-running',
              );
            }
            if (name == 'weird:latest') {
              throw PlatformException(code: 'conflict', message: 'conflict: arbitrary backend lock');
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

    final dock = ThothDockService(methodChannel: dockChannel, eventChannel: eventsChannel);
    addTearDown(dock.dispose);
    await dock.attach();

    await tester.pumpWidget(
      ChangeNotifierProvider<ThothDockService?>.value(
        value: dock,
        child: MaterialApp(theme: AppTheme.light(), home: const ThothDockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Images'));
    await tester.pumpAndSettle();

    // 1) Normal image deletion with loading spinner and list update.
    await tester.tap(find.text('free:latest'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(find.text('Mantenha pressionado para confirmar'), findsOneWidget);

    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pump();
    expect(removeCalls, [('free:latest', false)]);
    // Loading state is visible and HoldToConfirm is replaced during operation.
    expect(find.byType(BusySpinner), findsWidgets);
    expect(find.byType(HoldToConfirm), findsNothing);

    slowDelete.complete();
    await tester.pumpAndSettle();
    expect(find.text('free:latest'), findsNothing);

    // 2) Image referenced by stopped container -> 409 inline error -> explicit force=true confirmation.
    await tester.tap(find.text('stopped:latest'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();

    // Never auto-forces; stays inside Image Detail Sheet showing inline error & explicit force confirm.
    expect(removeCalls.last, ('stopped:latest', false));
    expect(find.text('Não foi possível excluir a imagem'), findsOneWidget);
    expect(find.text('Confirmar exclusão forçada (force=true)?'), findsOneWidget);
    expect(find.text('Mantenha pressionado para confirmar'), findsOneWidget);

    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(removeCalls.last, ('stopped:latest', true));
    expect(find.text('stopped:latest'), findsNothing);

    // 3) Image used by running container -> informs running container, never offers force=true.
    await tester.tap(find.text('running:latest'));
    await tester.pumpAndSettle();
    expect(find.text('Containers em execução utilizam esta imagem'), findsOneWidget);
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível excluir a imagem'), findsOneWidget);
    expect(find.textContaining('running-ctr'), findsWidgets);
    expect(find.text('Confirmar exclusão forçada (force=true)?'), findsNothing);
    Navigator.of(tester.element(find.text('Não foi possível excluir a imagem'))).pop();
    await tester.pumpAndSettle();

    // 4) Arbitrary 409 -> never offers force=true.
    await tester.tap(find.text('weird:latest'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível excluir a imagem'), findsOneWidget);
    expect(find.text('Confirmar exclusão forçada (force=true)?'), findsNothing);
  });

  testWidgets('Volume deletion identifies stopped and running containers, blocks without force=true, and deletes unreferenced volume', (tester) async {
    const dockChannel = MethodChannel('test.ui/dock_volumes');
    const eventsChannel = EventChannel('test.ui/dock_volumes_events');
    final removeCalls = <(String, bool)>[];

    var volumes = <Map<String, Object?>>[
      {'Name': 'vol-stopped', 'Driver': 'local', 'Mountpoint': '/v/vol-stopped'},
      {'Name': 'vol-running', 'Driver': 'local', 'Mountpoint': '/v/vol-running'},
      {'Name': 'vol-free', 'Driver': 'local', 'Mountpoint': '/v/vol-free'},
    ];
    final containers = <Map<String, Object?>>[
      {
        'Id': 'c-s',
        'Names': ['/pg-stopped'],
        'Image': 'postgres:17-alpine',
        'Command': 'postgres',
        'State': 'exited',
        'Status': 'Exited (0)',
        'Created': 1700000001,
        'Mounts': [
          {'Type': 'volume', 'Name': 'vol-stopped', 'Source': '/v/vol-stopped/_data', 'Destination': '/data', 'RW': true},
        ],
      },
      {
        'Id': 'c-r',
        'Names': ['/pg-running'],
        'Image': 'postgres:17-alpine',
        'Command': 'postgres',
        'State': 'running',
        'Status': 'Up 10s',
        'Created': 1700000002,
        'Mounts': [
          {'Type': 'volume', 'Name': 'vol-running', 'Source': '/v/vol-running/_data', 'Destination': '/data', 'RW': true},
        ],
      },
    ];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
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
            return {'images': const <Object?>[]};
          case 'listVolumes':
            return {'Volumes': volumes};
          case 'listNetworks':
            return {'networks': const <Object?>[]};
          case 'removeVolume':
            final args = call.arguments as Map;
            final name = args['name'] as String;
            final force = args['force'] == true;
            removeCalls.add((name, force));
            volumes = volumes.where((v) => v['Name'] != name).toList();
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

    final dock = ThothDockService(methodChannel: dockChannel, eventChannel: eventsChannel);
    addTearDown(dock.dispose);
    await dock.attach();

    await tester.pumpWidget(
      ChangeNotifierProvider<ThothDockService?>.value(
        value: dock,
        child: MaterialApp(theme: AppTheme.light(), home: const ThothDockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Volumes'));
    await tester.pumpAndSettle();

    // Stopped container referencing volume -> shows name + exited state, explains removal prerequisite, no force=true.
    await tester.tap(find.text('vol-stopped'));
    await tester.pumpAndSettle();
    expect(find.text('Volume referenciado por containers'), findsOneWidget);
    expect(find.textContaining('pg-stopped (exited)'), findsWidgets);
    expect(find.textContaining('Remova esses containers antes de excluir o volume'), findsWidgets);
    expect(find.textContaining('force=true'), findsNothing);
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(removeCalls, isEmpty);
    Navigator.of(tester.element(find.text('Volume referenciado por containers'))).pop();
    await tester.pumpAndSettle();

    // Running container referencing volume -> shows name + running state, blocks without force=true.
    await tester.tap(find.text('vol-running'));
    await tester.pumpAndSettle();
    expect(find.textContaining('pg-running (running)'), findsWidgets);
    expect(find.textContaining('force=true'), findsNothing);
    Navigator.of(tester.element(find.text('Volume referenciado por containers'))).pop();
    await tester.pumpAndSettle();

    // Unreferenced volume -> hold confirmation deletes and updates list.
    await tester.tap(find.text('vol-free'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(find.text('Mantenha pressionado para confirmar'), findsOneWidget);
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(removeCalls, [('vol-free', false)]);
    expect(find.text('vol-free'), findsNothing);
  });

  testWidgets('Container deletion handles running, restarting, exited, created, paused states and timeout reconciliation', (tester) async {
    const dockChannel = MethodChannel('test.ui/dock_containers');
    const eventsChannel = EventChannel('test.ui/dock_containers_events');
    final ops = <(String, String, bool?)>[];

    var containers = <Map<String, Object?>>[
      {'Id': 'c-run', 'Names': ['/c-run'], 'Image': 'alpine:latest', 'Command': 'sh', 'State': 'running', 'Status': 'Up 1m', 'Created': 1700000005},
      {'Id': 'c-rst', 'Names': ['/c-rst'], 'Image': 'alpine:latest', 'Command': 'sh', 'State': 'restarting', 'Status': 'Restarting (1) 2s ago', 'Created': 1700000004},
      {'Id': 'c-exit', 'Names': ['/c-exit'], 'Image': 'alpine:latest', 'Command': 'sh', 'State': 'exited', 'Status': 'Exited (0)', 'Created': 1700000003},
      {'Id': 'c-new', 'Names': ['/c-new'], 'Image': 'alpine:latest', 'Command': 'sh', 'State': 'created', 'Status': 'Created', 'Created': 1700000002},
      {'Id': 'c-pause', 'Names': ['/c-pause'], 'Image': 'alpine:latest', 'Command': 'sh', 'State': 'paused', 'Status': 'Paused', 'Created': 1700000001},
    ];
    final stateById = {
      'c-run': 'running',
      'c-rst': 'restarting',
      'c-exit': 'exited',
      'c-new': 'created',
      'c-pause': 'paused',
    };
    var timeoutInspectAttempt = 0;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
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
            return {'images': const <Object?>[]};
          case 'listVolumes':
            return {'Volumes': const <Object?>[]};
          case 'listNetworks':
            return {'networks': const <Object?>[]};
          case 'inspectContainer':
            final id = (call.arguments as Map)['id'] as String;
            if (id == 'c-exit' && timeoutInspectAttempt > 0) {
              timeoutInspectAttempt++;
              if (timeoutInspectAttempt == 2) {
                return {
                  'Id': id,
                  'Name': '/$id',
                  'State': {'Status': 'removing', 'Running': false, 'Restarting': false, 'ExitCode': 0},
                  'Config': {'Image': 'alpine:latest'},
                };
              }
              containers = containers.where((c) => c['Id'] != id).toList();
              throw PlatformException(code: 'not_found', message: 'no such container');
            }
            final st = stateById[id] ?? 'exited';
            return {
              'Id': id,
              'Name': '/$id',
              'State': {
                'Status': st,
                'Running': st == 'running' || st == 'restarting',
                'Restarting': st == 'restarting',
                'ExitCode': 0,
              },
              'Config': {'Image': 'alpine:latest'},
            };
          case 'stopContainer':
            final id = (call.arguments as Map)['id'] as String;
            ops.add(('stop', id, null));
            stateById[id] = 'exited';
            return const <String, Object?>{};
          case 'removeContainer':
            final args = call.arguments as Map;
            final id = args['id'] as String;
            final force = args['force'] == true;
            ops.add(('remove', id, force));
            if (id == 'c-exit') {
              timeoutInspectAttempt = 1;
              throw PlatformException(code: 'timeout', message: 'read timed out');
            }
            containers = containers.where((c) => c['Id'] != id).toList();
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
      reconcileMaxAttempts: 4,
    );
    addTearDown(dock.dispose);
    await dock.attach();

    await tester.pumpWidget(
      ChangeNotifierProvider<ThothDockService?>.value(
        value: dock,
        child: MaterialApp(theme: AppTheme.light(), home: const ThothDockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // Restarting container has Stop button (not Start).
    expect(find.byTooltip('Stop c-rst'), findsOneWidget);
    expect(find.byTooltip('Start c-rst'), findsNothing);

    // 1) Restarting container -> warns restarting, stops first, then removes (force=false).
    await tester.tap(find.text('c-rst'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(find.textContaining('estado restarting'), findsOneWidget);
    expect(find.text('Mantenha pressionado para confirmar'), findsOneWidget);
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(ops, [('stop', 'c-rst', null), ('remove', 'c-rst', false)]);
    expect(find.text('c-rst'), findsNothing);

    // 2) Running container -> stops first, then removes (force=false).
    ops.clear();
    await tester.tap(find.text('c-run'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(ops, [('stop', 'c-run', null), ('remove', 'c-run', false)]);
    expect(find.text('c-run'), findsNothing);

    // 3) Created container -> removes directly (no stopContainer).
    ops.clear();
    await tester.tap(find.text('c-new'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(ops, [('remove', 'c-new', false)]);
    expect(find.text('c-new'), findsNothing);

    // 4) Paused container -> uses explicit force=true without incompatible stop/start.
    ops.clear();
    await tester.tap(find.text('c-pause'));
    await tester.pumpAndSettle();
    expect(find.text('Start container'), findsNothing);
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(find.textContaining('estado paused'), findsOneWidget);
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(ops, [('remove', 'c-pause', true)]);
    expect(find.text('c-pause'), findsNothing);

    // 5) Exited container hitting timeout -> reconciles StatusRemoving -> removed from list.
    ops.clear();
    await tester.tap(find.text('c-exit'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await holdFor(tester, find.byType(HoldToConfirm));
    await tester.pumpAndSettle();
    expect(ops, [('remove', 'c-exit', false)]);
    expect(find.text('c-exit'), findsNothing);
  });

  testWidgets('Container detail shows Open :<port> chip for running container and opens WebPreview', (tester) async {
    const dockChannel = MethodChannel('test.ui/dock_web');
    const eventsChannel = EventChannel('test.ui/dock_web_events');
    FakeWebView.install();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventsChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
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
            return {
              'containers': [
                {
                  'Id': 'web-1',
                  'Names': ['/nginx-demo'],
                  'Image': 'nginx:alpine',
                  'State': 'running',
                  'Status': 'Up 1 minute',
                  'Created': 1700000000,
                  'Ports': [
                    {'IP': '127.0.0.1', 'PrivatePort': 80, 'PublicPort': 8080, 'Type': 'tcp'},
                  ],
                  'Mounts': <Object?>[],
                },
              ],
            };
          case 'inspectContainer':
            return {
              'Id': 'web-1',
              'Name': '/nginx-demo',
              'State': {'Status': 'running', 'Running': true, 'Pid': 123, 'ExitCode': 0},
              'Config': {'Image': 'nginx:alpine', 'Cmd': ['nginx']},
              'HostConfig': {'NetworkMode': 'host'},
              'NetworkSettings': {
                'Ports': {
                  '80/tcp': [
                    {'HostIp': '127.0.0.1', 'HostPort': '8080'},
                  ],
                },
              },
            };
          case 'listImages':
            return {'images': <Object?>[]};
          case 'listVolumes':
            return {'Volumes': <Object?>[]};
          case 'listNetworks':
            return {'networks': <Object?>[]};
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

    final fleet = emptyFleet();
    addTearDown(fleet.dispose);
    final transport = FakeTransport();
    final machine = MachineConnection(
      profile: MachineProfile.localDebian(),
      api: HerdrApi(transport),
      backoff: (_) => const Duration(hours: 1),
      pollInterval: const Duration(hours: 1),
    );
    addTearDown(machine.dispose);

    await tester.pumpWidget(
      withFleet(
        fleet,
        ChangeNotifierProvider<ThothDockService?>.value(
          value: dock,
          child: MaterialApp(
            theme: AppTheme.light(),
            home: ThothDockScreen(machine: machine),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('nginx-demo'));
    await tester.pumpAndSettle();

    expect(find.text('Open :8080'), findsOneWidget);
    await tester.tap(find.text('Open :8080'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.byType(WebPreviewScreen), findsOneWidget);
    expect(transport.webBridges.single, isA<PortForward>().having((p) => p.port, 'port', 8080));
  });
}
