import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpServer, InternetAddress, ZLibEncoder;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:senzu_term/data/models/machine_profile.dart';
import 'package:senzu_term/data/models/remote_file.dart';
import 'package:senzu_term/data/models/remote_search.dart';
import 'package:senzu_term/data/models/web_bridge.dart';
import 'package:senzu_term/data/observed/claude_kind.dart';
import 'package:senzu_term/data/observed/codex_kind.dart';
import 'package:senzu_term/data/observed/omp_kind.dart';
import 'package:senzu_term/data/repositories/agent_session_repository.dart';
import 'package:senzu_term/data/repositories/fleet_repository.dart';
import 'package:senzu_term/data/repositories/machine_connection.dart';
import 'package:senzu_term/data/repositories/machine_repository.dart';
import 'package:senzu_term/data/repositories/observed_sessions.dart';
import 'package:senzu_term/data/repositories/pane_previews.dart';
import 'package:senzu_term/data/services/herdr_api.dart';
import 'package:senzu_term/data/services/herdr_transport.dart';
import 'package:senzu_term/data/services/local_herdr_transport.dart';
import 'package:senzu_term/data/services/local_runtime_service.dart';
import 'package:senzu_term/data/services/local_runtime_tools.dart';
import 'package:senzu_term/data/services/local_worktrees.dart';
import 'package:senzu_term/data/services/network_monitor.dart' show NetworkState;
import 'package:senzu_term/data/services/ssh_agent_host.dart';
import 'package:senzu_term/data/services/ssh_log_source.dart';
import 'package:senzu_term/ui/core/kit.dart';
import 'package:senzu_term/ui/features/machines/local_tools_sheet.dart';

import 'support/fake_network.dart';
import 'support/fake_transport.dart' show eventually;
import 'support/memory_stores.dart';
import 'support/raw_http.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MachineProfile.localDebian round-trips JSON and identifies as local', () {
    final profile = MachineProfile.localDebian();
    expect(profile.isLocal, isTrue);
    expect(profile.id, localMachineId);

    final parsed = MachineProfile.tryParse(profile.toJson());
    expect(parsed, isNotNull);
    expect(parsed!.isLocal, isTrue);
    expect(parsed.auth, SshAuth.none);
  });

  test('LocalRuntimeService bridges channels and maps runtime & fs errors', () async {
    const runtimeChannel = MethodChannel('test.herdr.term/runtime');
    const eventChannel = EventChannel('test.herdr.term/events');
    final recorded = <(String, dynamic)>[];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
      call,
    ) async {
      recorded.add((call.method, call.arguments));
      switch (call.method) {
        case 'getRuntimeState':
          return {
            'supported': true,
            'embedded': true,
            'ready': true,
            'running': false,
            'failed': false,
            'condition': 'INSTALLED_HEALTHY',
            'setupState': 'READY',
            'terminalUsable': true,
            'needsDownload': false,
            'downloadSizeMb': 0,
            'imageVersion': 'debian-13',
            'message': 'Ready',
            'percent': 100,
            'downloadPercent': 0,
            'entries': 100,
            'optionalStatus': 'COMPLETE',
            'activeSessionCount': 1,
            'serviceBound': true,
            'rootfsPath': '/data/local/rootfs',
            'homePath': '/home/senzu',
          };
        case 'createSession':
          return {
            'workspace': {'workspace_id': 'ws-local-1', 'number': 1, 'label': 'Debian 13', 'focused': true},
            'tab': {'tab_id': 'tab-local-1', 'workspace_id': 'ws-local-1', 'number': 1, 'label': 'Shell 1'},
            'root_pane': {
              'pane_id': 'pane-local-1',
              'workspace_id': 'ws-local-1',
              'tab_id': 'tab-local-1',
              'cwd': '/home/senzu',
            },
          };
        case 'readPane':
          throw PlatformException(code: 'pane_not_found', message: 'gone');
        case 'fsStat':
          throw PlatformException(code: 'not_found', message: 'missing');
        default:
          return const <String, dynamic>{};
      }
    });

    MockStreamHandlerEventSink? eventSink;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(
        onListen: (_, events) {
          eventSink = events;
        },
        onCancel: (_) {
          eventSink = null;
        },
      ),
    );

    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
    });

    final service = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
    addTearDown(service.dispose);

    await service.start();
    expect(service.state.ready, isTrue);
    expect(service.state.homePath, '/home/senzu');

    final transport = LocalHerdrTransport(service);
    final created = await transport.request('workspace.create');
    expect((created['root_pane'] as Map)['pane_id'], 'pane-local-1');

    final events = <Map<String, dynamic>>[];
    final sub = transport
        .events([
          {'type': 'pane.updated'},
        ])
        .listen(events.add);
    eventSink?.success({'event': 'pane.updated', 'pane_id': 'pane-local-1'});
    await Future<void>.delayed(Duration.zero);
    expect(events.first['event'], subscriptionStartedEvent);
    expect(
      events.any(
        (e) => e['event'] == 'pane_updated' && ((e['data'] as Map)['pane'] as Map)['pane_id'] == 'pane-local-1',
      ),
      isTrue,
    );
    await sub.cancel();

    await expectLater(
      transport.request('pane.read', {'pane_id': 'missing'}),
      throwsA(isA<HerdrApiException>().having((e) => e.code, 'code', 'pane_not_found')),
    );
    await expectLater(
      transport.statFile('/home/senzu/missing'),
      throwsA(isA<RemoteFileException>().having((e) => e.kind, 'kind', RemoteFileErrorKind.notFound)),
    );
  });

  test('FleetRepository keeps local Debian machine online even when device network is offline', () async {
    const runtimeChannel = MethodChannel('test.herdr.fleet/runtime');
    const eventChannel = EventChannel('test.herdr.fleet/events');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
      call,
    ) async {
      if (call.method == 'getSnapshot') {
        return {
          'version': 'local-debian-13',
          'workspaces': <Object>[],
          'tabs': <Object>[],
          'panes': <Object>[],
          'agents': <Object>[],
        };
      }
      return const <String, dynamic>{};
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
    });

    final network = FakeNetwork(const NetworkState(online: false, signature: 'none'));
    final machines = MachineRepository(profiles: MemoryProfileStore(), secrets: MemorySecretStore());
    await machines.ensureLocalMachine();
    final local = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
    addTearDown(local.dispose);

    final fleet = FleetRepository(
      machines: machines,
      network: network,
      connect: (profile, secrets) => MachineConnection(
        profile: profile,
        api: HerdrApi(LocalHerdrTransport(local), machineId: profile.id),
      ),
    );
    addTearDown(fleet.dispose);

    await fleet.settled();
    final conn = fleet.connection(localMachineId);
    expect(conn, isNotNull);
    await eventually(() => conn!.state == LinkState.online, reason: 'local machine must stay online offline');
    expect(fleet.keeps(localMachineId), isTrue);
  });

  test(
    'LocalHerdrTransport.openExec streams UTF-8 chunks, FIFO stdin, 2KB stderr tail, zipped lines, and exit codes',
    () async {
      const runtimeChannel = MethodChannel('test.herdr.exec/runtime');
      const eventChannel = EventChannel('test.herdr.exec/events');
      final recorded = <(String, Map<Object?, Object?>)>[];
      MockStreamHandlerEventSink? eventSink;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
        call,
      ) async {
        recorded.add((call.method, (call.arguments as Map<Object?, Object?>?) ?? const {}));
        return const <String, dynamic>{};
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
        eventChannel,
        MockStreamHandler.inline(onListen: (_, events) => eventSink = events, onCancel: (_) => eventSink = null),
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          runtimeChannel,
          null,
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
      });

      final service = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
      addTearDown(service.dispose);
      final transport = LocalHerdrTransport(service);

      // 1. Plain exec with split multi-byte UTF-8, stdin FIFO, and capped stderrTail.
      final ch = await transport.openExec('probe');
      final execId = recorded.last.$2['exec_id'] as String;
      expect(recorded.last.$1, 'execOpen');
      expect(recorded.last.$2['command'], 'probe');

      final lines = <String>[];
      final sub = ch.lines.listen(lines.add);

      ch.send('first');
      ch.send('second');
      await ch.closeInput();
      expect(() => ch.send('after-eof'), throwsStateError);

      final writeMethods = recorded.where((e) => e.$1 == 'execWrite' || e.$1 == 'execCloseInput').toList();
      expect(writeMethods.map((e) => e.$1), ['execWrite', 'execWrite', 'execCloseInput']);
      expect(utf8.decode(writeMethods[0].$2['bytes'] as Uint8List), 'first\n');
      expect(utf8.decode(writeMethods[1].$2['bytes'] as Uint8List), 'second\n');

      // Split a 3-byte UTF-8 character ('€' = 0xE2 0x82 0xAC) across two chunks.
      final lineBytes = utf8.encode('price: €10\n');
      final splitAt = lineBytes.indexOf(0x82);
      eventSink!.success({
        'event': 'exec.stdout',
        'exec_id': execId,
        'bytes': Uint8List.fromList(lineBytes.sublist(0, splitAt)),
      });
      eventSink!.success({
        'event': 'exec.stdout',
        'exec_id': execId,
        'bytes': Uint8List.fromList(lineBytes.sublist(splitAt)),
      });
      // Oversized stderr should keep only last 2048 bytes.
      eventSink!.success({
        'event': 'exec.stderr',
        'exec_id': execId,
        'bytes': Uint8List.fromList(utf8.encode('${'a' * 3000}tail-err')),
      });
      eventSink!.success({'event': 'exec.exit', 'exec_id': execId, 'exit_code': 65});

      expect(await ch.exitCode, 65);
      await eventually(() => lines.length == 1);
      expect(lines.single, 'price: €10');
      expect(ch.stderrTail, endsWith('tail-err'));
      expect(utf8.encode(ch.stderrTail).length, lessThanOrEqualTo(LocalExecChannel.tailBytes));
      await sub.cancel();
      await ch.close();

      // 2. Zipped exec inflates Z<base64> lines cleanly.
      final zipped = await transport.openExec('attach --z', zipped: true);
      final zipExecId = recorded.last.$2['exec_id'] as String;
      final zipLines = <String>[];
      final zipSub = zipped.lines.listen(zipLines.add);
      final codec = ZLibEncoder();
      final compressed = codec.convert(utf8.encode('{"id":1}\n{"id":2}\n'));
      final zLine = 'Z${base64.encode(compressed)}\n';
      eventSink!.success({
        'event': 'exec.stdout',
        'exec_id': zipExecId,
        'bytes': Uint8List.fromList(utf8.encode(zLine)),
      });
      eventSink!.success({'event': 'exec.exit', 'exec_id': zipExecId, 'exit_code': 0});

      expect(await zipped.exitCode, 0);
      await eventually(() => zipLines.length == 2);
      expect(zipLines, ['{"id":1}', '{"id":2}']);
      await zipSub.cancel();
      await zipped.close();
    },
  );

  test('AgentSessionRepository lists keepers on isLocal Debian machine via LocalHerdrTransport', () async {
    const runtimeChannel = MethodChannel('test.herdr.repo/runtime');
    const eventChannel = EventChannel('test.herdr.repo/events');
    MockStreamHandlerEventSink? eventSink;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
      call,
    ) async {
      if (call.method == 'getSnapshot') {
        return {
          'version': 'local-debian-13',
          'workspaces': <Object>[],
          'tabs': <Object>[],
          'panes': <Object>[],
          'agents': <Object>[],
        };
      }
      if (call.method == 'execOpen') {
        final args = call.arguments as Map<Object?, Object?>;
        final execId = args['exec_id'] as String;
        Future<void>.microtask(() {
          eventSink?.success({
            'event': 'exec.stdout',
            'exec_id': execId,
            'bytes': Uint8List.fromList(
              utf8.encode(
                '[{"id":"k1abc2","agent":"opencode","cwd":"/home/senzu","state":"running","started_at":1700000000000,"title":"Local test"}]\n',
              ),
            ),
          });
          eventSink?.success({'event': 'exec.exit', 'exec_id': execId, 'exit_code': 0});
        });
      }
      return const <String, dynamic>{};
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(onListen: (_, events) => eventSink = events, onCancel: (_) => eventSink = null),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
    });

    final machines = MachineRepository(profiles: MemoryProfileStore(), secrets: MemorySecretStore());
    await machines.ensureLocalMachine();
    final local = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
    addTearDown(local.dispose);

    final fleet = FleetRepository(
      machines: machines,
      network: FakeNetwork(),
      connect: (profile, _) => MachineConnection(
        profile: profile,
        api: HerdrApi(LocalHerdrTransport(local), machineId: profile.id),
      ),
    );
    addTearDown(fleet.dispose);

    final repo = AgentSessionRepository(fleet: fleet, hostFor: (machine) => SshAgentHost(machine.api.transport));
    addTearDown(repo.dispose);

    await eventually(() => repo.sessions.length == 1, reason: 'local keepers should appear in AgentSessionRepository');
    expect(repo.sessions.single.machine.profile.isLocal, isTrue);
    expect(repo.sessions.single.agent, 'opencode');
    expect(repo.sessions.single.title, 'Local test');
  });

  test('Phase 1: LocalHerdrTransport openWebBridge serves static files and forwards loopback TCP, plus ports & made.verify', () async {
    const runtimeChannel = MethodChannel('test.herdr.phase1/runtime');
    const eventChannel = EventChannel('test.herdr.phase1/events');

    var portScanStep = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
      call,
    ) async {
      final args = (call.arguments as Map<Object?, Object?>?) ?? const {};
      switch (call.method) {
        case 'fsStat':
          if (args['path'] == '/home/senzu/site/index.html') {
            return {
              'path': '/home/senzu/site/index.html',
              'kind': 'file',
              'size': utf8.encode('<h1>ok!</h1>\n').length,
              'modified': 1000,
            };
          }
          if (args['path'] == '/home/senzu/site') {
            return {'path': '/home/senzu/site', 'kind': 'dir', 'size': 0, 'modified': 1000};
          }
          throw PlatformException(code: 'not_found', message: 'missing');
        case 'fsRead':
          return Uint8List.fromList(utf8.encode('<h1>ok!</h1>\n'));
        case 'portsList':
          portScanStep++;
          if (portScanStep <= 2) {
            return {
              'source': 'proc',
              'listeners': [
                {'family': 4, 'addr': '127.0.0.1', 'port': 8080, 'pid': 11, 'process': 'node'},
              ],
            };
          }
          return {
            'source': 'proc',
            'listeners': [
              {'family': 4, 'addr': '127.0.0.1', 'port': 8080, 'pid': 11, 'process': 'node'},
              {'family': 6, 'addr': '::1', 'port': 3000, 'pid': 12, 'process': 'vite'},
            ],
          };
        case 'portsProbe':
          return {'open': args['port'] == 8080};
        case 'madeVerify':
          return {
            'results': [
              {'id': 'a', 'exists': true, 'kind': 'file', 'size': 12, 'mtime_ms': 1000},
              {'id': 'b', 'listening': true, 'pid': 11, 'process': 'node'},
            ],
          };
        default:
          return const <String, dynamic>{};
      }
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
    });

    final service = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
    addTearDown(service.dispose);
    final transport = LocalHerdrTransport(service);
    addTearDown(transport.close);

    // 1. StaticSite via WebBridgeHost
    final staticBridge = await transport.openWebBridge(
      const StaticSite('/home/senzu/site', machineName: 'Debian 13 (Local)'),
    );
    final entry = await rawRequest(
      staticBridge.entryPort,
      target: '/__herdr/open?t=${staticBridge.token}&to=/index.html',
    );
    expect(entry.status, 200);
    final staticCookie = cookieFrom(entry);
    final staticResp = await rawRequest(staticBridge.port, target: '/index.html', headers: {'Cookie': staticCookie});
    expect(staticResp.status, 200);
    expect(staticResp.text, contains('<h1>ok!</h1>'));

    // 2. PortForward via WebBridgeHost + _dialLocal to a real loopback HttpServer
    final backend = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => backend.close(force: true));
    backend.listen((req) {
      req.response
        ..statusCode = 200
        ..write('forwarded:${req.uri.path}')
        ..close();
    });
    final fwdBridge = await transport.openWebBridge(
      PortForward('localhost', backend.port, machineName: 'Debian 13 (Local)'),
    );
    final fwdEntry = await rawRequest(fwdBridge.entryPort, target: '/__herdr/open?t=${fwdBridge.token}&to=/hello');
    expect(fwdEntry.status, 200);
    final fwdCookie = cookieFrom(fwdEntry);
    final fwdResp = await rawRequest(fwdBridge.port, target: '/hello', headers: {'Cookie': fwdCookie});
    expect(fwdResp.status, 200);
    expect(fwdResp.text, contains('forwarded:/hello'));

    // 3. ports.list, ports.probe, made.verify
    final ports = await transport.hostCall('ports', 'list') as Map<String, dynamic>;
    expect((ports['listeners'] as List).single['port'], 8080);
    final probed =
        await transport.hostCall('ports', 'probe', {'host': '127.0.0.1', 'port': 8080}) as Map<String, dynamic>;
    expect(probed['open'], isTrue);
    final verified = await transport.hostCall('made', 'verify', {
      'items': [
        {'id': 'a', 'path': '/home/senzu/site/index.html'},
        {'id': 'b', 'port': 8080},
      ],
    }) as Map<String, dynamic>;
    expect((verified['results'] as List).length, 2);

    // 4. ports.watch initial + delta emission
    final watchEvents = <Object?>[];
    final watchSub = transport.openHostMessages('ports', 'watch', {'interval_ms': 1000}).listen(watchEvents.add);
    await eventually(() => watchEvents.length >= 2, timeout: const Duration(seconds: 5), reason: 'ports.watch delta');
    await watchSub.cancel();
    expect((watchEvents.first as Map)['listeners'], hasLength(1));
    expect(((watchEvents[1] as Map)['opened'] as List).single['port'], 3000);
    expect((watchEvents[1] as Map)['closed'], isEmpty);
  });

  test(
    'Phase 2 & 3: LocalHerdrTransport fsThumb, fsSearch, pane.process_info, events, and ObservedSessions on isLocal',
    () async {
      const runtimeChannel = MethodChannel('test.herdr.phase23/runtime');
      const eventChannel = EventChannel('test.herdr.phase23/events');
      MockStreamHandlerEventSink? eventSink;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
        call,
      ) async {
        final args = (call.arguments as Map<Object?, Object?>?) ?? const {};
        switch (call.method) {
          case 'getSnapshot':
            return {
              'version': 'local-debian-13',
              'workspaces': [
                {
                  'workspace_id': 'ws-1',
                  'number': 1,
                  'label': 'Debian 13',
                  'focused': true,
                  'pane_count': 1,
                  'tab_count': 1,
                  'agent_status': 'working',
                },
              ],
              'tabs': [
                {
                  'tab_id': 'tab-1',
                  'workspace_id': 'ws-1',
                  'number': 1,
                  'label': '1',
                  'focused': true,
                  'pane_count': 1,
                  'agent_status': 'working',
                },
              ],
              'panes': [
                {
                  'pane_id': 'pane-1',
                  'workspace_id': 'ws-1',
                  'tab_id': 'tab-1',
                  'focused': true,
                  'cwd': '/home/senzu',
                  'foreground_cwd': '/home/senzu/repo',
                  'terminal_title_stripped': 'π',
                  'agent': 'omp',
                  'agent_status': 'working',
                  'agent_session': {
                    'agent': 'omp',
                    'kind': 'path',
                    'value': '/home/senzu/.omp/agent/sessions/s1.jsonl',
                    'source': 'fs',
                  },
                  'completion_seq': 0,
                  'revision': 1,
                },
              ],
              'agents': <Object>[],
            };
          case 'fsThumb':
            return {
              'bytes': Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]),
            };
          case 'fsSearch':
            return {
              'entries': [
                for (var i = 0; i < 120; i++)
                  {
                    'name': 'f$i.dart',
                    'path': '/home/senzu/f$i.dart',
                    'kind': 'file',
                    'resolved': 'file',
                    'size': 10,
                    'modified': 1700000000000,
                  },
              ],
              'scanned': 125,
              'truncated': false,
              'skipped_dirs': 1,
            };
          case 'getPaneProcessInfo':
            expect(args['pane_id'], 'pane-1');
            return {
              'pane_id': 'pane-1',
              'foreground_processes': [
                {'pid': 444, 'name': 'omp', 'argv0': 'omp', 'cmdline': 'omp', 'cwd': '/home/senzu/repo'},
              ],
            };
          default:
            return const <String, dynamic>{};
        }
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
        eventChannel,
        MockStreamHandler.inline(onListen: (_, events) => eventSink = events, onCancel: (_) => eventSink = null),
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          runtimeChannel,
          null,
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
      });

      final service = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
      addTearDown(service.dispose);
      await service.start(autoInitialize: false);
      final transport = LocalHerdrTransport(service);
      addTearDown(transport.close);

      // 1. thumbnailFile + searchFiles batching
      final thumb = await transport.thumbnailFile('/home/senzu/pic.jpg', maxPx: 128);
      expect(thumb, equals(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9])));

      final searchEvents = await transport.searchFiles(const FileSearchSpec(root: '/home/senzu', query: 'f')).toList();
      expect(searchEvents.whereType<FileSearchBatch>().length, 2); // 100 + 20
      final done = searchEvents.last as FileSearchDone;
      expect(done.scanned, 125);
      expect(done.skippedDirs, 1);

      // 2. pane.process_info & rich pane.agent_status_changed filtering
      final procInfo = await transport.request('pane.process_info', {'pane_id': 'pane-1'});
      expect((procInfo['foreground_processes'] as List).single['name'], 'omp');

      final receivedEvents = <Map<String, dynamic>>[];
      final evSub = transport
          .events([
            {'type': 'pane.updated'},
            {'type': 'pane.agent_status_changed', 'pane_id': 'pane-1'},
          ])
          .listen(receivedEvents.add);
      eventSink?.success({'event': 'pane.agent_status_changed', 'pane_id': 'pane-other', 'status': 'idle'});
      eventSink?.success({'event': 'pane.agent_status_changed', 'pane_id': 'pane-1', 'status': 'idle'});
      await Future<void>.delayed(Duration.zero);
      await evSub.cancel();
      expect(
        receivedEvents
            .where((e) => e['event'] == 'pane_agent_status_changed')
            .map((e) => (e['data'] as Map)['pane_id']),
        ['pane-1'],
      );

      // 3. ObservedSessions now supports local Debian machine
      final machines = MachineRepository(profiles: MemoryProfileStore(), secrets: MemorySecretStore());
      await machines.ensureLocalMachine();
      final fleet = FleetRepository(
        machines: machines,
        network: FakeNetwork(),
        connect: (profile, _) => MachineConnection(
          profile: profile,
          api: HerdrApi(transport, machineId: profile.id),
        ),
      );
      addTearDown(fleet.dispose);
      await fleet.settled();
      final localConn = fleet.connection(localMachineId)!;
      await eventually(() => localConn.state == LinkState.online);

      final previews = PanePreviews(changes: fleet, connection: fleet.connection);
      addTearDown(previews.dispose);
      final observed = ObservedSessions(
        fleet: fleet,
        previews: previews,
        sourceFor: (machine) => SshLogSource(SshAgentHost(machine.api.transport)),
        kinds: {'omp': ompKind, 'claude': claudeKind, 'codex': codexKind},
      );
      addTearDown(observed.dispose);
      expect(observed.supports(localConn, 'pane-1'), isTrue);
    },
  );

  test(
    'Phase 4: LocalWorktrees porcelain parser + pane.split, agent.prompt, manifests, integration.install, worktree.*',
    () async {
      const porcelain = '''
worktree /home/senzu/myrepo
HEAD 1111111111111111111111111111111111111111
branch refs/heads/main

worktree /home/senzu/.worktrees/myrepo/feat-auth
HEAD 2222222222222222222222222222222222222222
branch refs/heads/feat-auth

worktree /home/senzu/.worktrees/myrepo/detached
HEAD 3333333333333333333333333333333333333333
detached
''';
      final parsed = LocalWorktrees.parsePorcelain(porcelain);
      expect(parsed.length, 3);
      expect(parsed[0].isLinked, isFalse);
      expect(parsed[0].branch, 'main');
      expect(parsed[1].isLinked, isTrue);
      expect(parsed[1].label, 'feat-auth');
      expect(parsed[2].isDetached, isTrue);
      expect(parsed[2].label, 'detached');

      const runtimeChannel = MethodChannel('test.herdr.phase4/runtime');
      const eventChannel = EventChannel('test.herdr.phase4/events');
      MockStreamHandlerEventSink? eventSink;
      final calls = <(String, Map<Object?, Object?>)>[];
      var snapshotStatus = 'idle';

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
        call,
      ) async {
        final args = (call.arguments as Map<Object?, Object?>?) ?? const {};
        calls.add((call.method, args));
        switch (call.method) {
          case 'getSnapshot':
            return {
              'version': 'local-debian-13',
              'workspaces': [
                {
                  'workspace_id': 'ws-1',
                  'number': 1,
                  'label': 'myrepo',
                  'worktree': {
                    'repo_key': '/home/senzu/myrepo',
                    'repo_name': 'myrepo',
                    'repo_root': '/home/senzu/myrepo',
                    'checkout_path': '/home/senzu/myrepo',
                    'is_linked_worktree': false,
                  },
                },
                {
                  'workspace_id': 'ws-2',
                  'number': 2,
                  'label': 'feat-auth',
                  'worktree': {
                    'repo_key': '/home/senzu/myrepo',
                    'repo_name': 'myrepo',
                    'repo_root': '/home/senzu/myrepo',
                    'checkout_path': '/home/senzu/.worktrees/myrepo/feat-auth',
                    'is_linked_worktree': true,
                  },
                },
              ],
              'tabs': <Object>[],
              'panes': [
                {
                  'pane_id': 'pane-1',
                  'workspace_id': 'ws-1',
                  'tab_id': 'tab-1',
                  'cwd': '/home/senzu/myrepo',
                  'agent_status': snapshotStatus,
                },
              ],
              'agents': <Object>[],
            };
          case 'splitPane':
            return {
              'pane': {'pane_id': 'pane-2', 'workspace_id': 'ws-1', 'tab_id': 'tab-1', 'cwd': '/home/senzu/myrepo'},
            };
          case 'createSession':
            return {
              'workspace': {'workspace_id': 'ws-new', 'number': 3, 'label': args['label'] ?? 'wt'},
              'tab': {'tab_id': 'tab-new', 'workspace_id': 'ws-new', 'number': 1, 'label': '1'},
              'root_pane': {
                'pane_id': 'pane-new',
                'workspace_id': 'ws-new',
                'tab_id': 'tab-new',
                'cwd': args['cwd'] ?? '/home/senzu',
              },
            };
          case 'execOpen':
            final execId = args['exec_id'] as String;
            final cmd = args['command'] as String;
            Future<void>.microtask(() {
              if (cmd.contains('command -v')) {
                eventSink?.success({
                  'event': 'exec.stdout',
                  'exec_id': execId,
                  'bytes': Uint8List.fromList(utf8.encode('opencode\nomp\n')),
                });
                eventSink?.success({'event': 'exec.exit', 'exec_id': execId, 'exit_code': 0});
              } else if (cmd.contains('worktree list --porcelain')) {
                eventSink?.success({
                  'event': 'exec.stdout',
                  'exec_id': execId,
                  'bytes': Uint8List.fromList(utf8.encode(porcelain)),
                });
                eventSink?.success({'event': 'exec.exit', 'exec_id': execId, 'exit_code': 0});
              } else if (cmd.contains('status --porcelain')) {
                eventSink?.success({
                  'event': 'exec.stdout',
                  'exec_id': execId,
                  'bytes': Uint8List.fromList(utf8.encode(' M dirty.dart\n')),
                });
                eventSink?.success({'event': 'exec.exit', 'exec_id': execId, 'exit_code': 0});
              } else {
                eventSink?.success({'event': 'exec.exit', 'exec_id': execId, 'exit_code': 0});
              }
            });
            return const <String, dynamic>{};
          default:
            return const <String, dynamic>{};
        }
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
        eventChannel,
        MockStreamHandler.inline(onListen: (_, events) => eventSink = events, onCancel: (_) => eventSink = null),
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          runtimeChannel,
          null,
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
      });

      final service = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
      addTearDown(service.dispose);
      final transport = LocalHerdrTransport(service);
      addTearDown(transport.close);

      // pane.split
      final split = await transport.request('pane.split', {'target_pane_id': 'pane-1'});
      expect((split['pane'] as Map)['pane_id'], 'pane-2');

      // agent.prompt (sends text + enter, rejects when blocked)
      await transport.request('agent.prompt', {'target': 'pane-1', 'text': 'hello agent'});
      expect(calls.any((c) => c.$1 == 'sendText' && c.$2['text'] == 'hello agent'), isTrue);
      expect(calls.any((c) => c.$1 == 'sendKeys'), isTrue);

      snapshotStatus = 'blocked';
      await expectLater(
        transport.request('agent.prompt', {'target': 'pane-1', 'text': 'hi'}),
        throwsA(isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_blocked')),
      );

      // server.agent_manifests & integration.install
      final manifests = await transport.request('server.agent_manifests');
      expect((manifests['manifests'] as List).map((m) => (m as Map)['agent']), ['opencode', 'omp']);
      final install = await transport.request('integration.install', {'target': 'claude'});
      expect((install['details'] as Map)['messages'], isNotEmpty);

      // worktree.list & worktree.remove (dirty refusal)
      final wtList = await transport.request('worktree.list', {'cwd': '/home/senzu/myrepo'});
      expect((wtList['worktrees'] as List).length, 3);
      expect((wtList['worktrees'] as List)[1]['open_workspace_id'], 'ws-2');

      await expectLater(
        transport.request('worktree.remove', {'workspace_id': 'ws-2'}),
        throwsA(isA<HerdrApiException>().having((e) => e.code, 'code', 'dirty_worktree_requires_force')),
      );
    },
  );

  test('Recommendations: LocalRuntimeTools, dockPorts, setBackground, exec cancellation on close, and restoreSavedSessions', () async {
    const runtimeChannel = MethodChannel('test.herdr.recs/runtime');
    const eventChannel = EventChannel('test.herdr.recs/events');
    final recorded = <(String, Map<Object?, Object?>)>[];
    var execClosed = false;
    var portsListCount = 0;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
      call,
    ) async {
      final args = (call.arguments as Map<Object?, Object?>?) ?? const {};
      recorded.add((call.method, args));
      switch (call.method) {
        case 'getRuntimeState':
          return {
            'supported': true,
            'embedded': true,
            'ready': true,
            'running': false,
            'failed': false,
            'condition': 'INSTALLED_HEALTHY',
            'setupState': 'READY',
            'terminalUsable': true,
            'needsDownload': false,
            'downloadSizeMb': 0,
            'imageVersion': 'debian-13',
            'message': 'Ready',
            'percent': 100,
            'downloadPercent': 0,
            'entries': 100,
            'optionalStatus': 'COMPLETE',
            'activeSessionCount': 0,
            'savedSessionCount': 2,
            'freeStorageMb': 4096,
            'serviceBound': true,
            'rootfsPath': '/data/local/rootfs',
            'homePath': '/home/senzu',
          };
        case 'restoreSavedSessions':
          return {'restored': 2};
        case 'execClose':
          execClosed = true;
          return const <String, dynamic>{};
        case 'portsList':
          portsListCount++;
          return {
            'source': 'probe',
            'listeners': [
              {'family': 4, 'addr': '127.0.0.1', 'port': 8080, 'process': 'docker:web'},
            ],
          };
        default:
          return const <String, dynamic>{};
      }
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
    });

    final service = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
    addTearDown(service.dispose);
    await service.start(autoInitialize: false);
    expect(service.state.savedSessionCount, 2);
    expect(service.state.freeStorageMb, 4096);
    expect((await service.restoreSavedSessions())['restored'], 2);

    final transport = LocalHerdrTransport(service, dockPorts: () => const {8080: 'docker:web'});

    // 1. dockPorts forwarded to portsList
    final portsRes = await transport.hostCall('ports', 'list') as Map<String, dynamic>;
    expect((portsRes['listeners'] as List).single['process'], 'docker:web');
    final listCall = recorded.lastWhere((e) => e.$1 == 'portsList');
    expect(listCall.$2['extra_ports'], [8080]);

    // 2. setBackground forwards to MethodChannel and pauses ports.watch polling
    final watchEvents = <Object?>[];
    final watchSub = transport.openHostMessages('ports', 'watch', {'interval_ms': 1000}).listen(watchEvents.add);
    await eventually(() => watchEvents.length == 1);
    final beforeBg = portsListCount;
    transport.setBackground(true);
    await eventually(() => recorded.any((e) => e.$1 == 'setAppBackground' && e.$2['background'] == true));
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(portsListCount, beforeBg, reason: 'ports.watch must not poll while backgrounded');
    transport.setBackground(false);
    await eventually(() => portsListCount > beforeBg, timeout: const Duration(seconds: 3));
    await watchSub.cancel();

    // 3. Active exec channels are closed when transport.close() runs
    await transport.openExec('sleep 30');
    await transport.close();
    expect(execClosed, isTrue);

    // 4. LocalRuntimeTools parser & apt command builder
    const sample = '''
OK|python3|Python 3.13.5
MISSING|git|
OK|curl|curl 8.14.1
MISSING|node|
MISSING|opencode|
OK|claude|2.0.1 (Claude Code)
MISSING|codex|
MISSING|omp|
''';
    final report = LocalRuntimeTools.parseProbeOutput(sample);
    expect(report.tools.length, 8);
    expect(report.missingBaseTools.map((t) => t.name), ['git']);
    expect(report.availableAgents.map((t) => t.name), ['claude']);
    expect(LocalRuntimeTools.aptInstallCommand(['git', 'node']), contains('apt-get install -y git nodejs'));
    expect(LocalRuntimeTools.aptInstallCommand(['claude']), isNull);
  });

  testWidgets('LocalToolsSheet scrolls cleanly without overflow on compact screens and shows action chips', (
    tester,
  ) async {
    const runtimeChannel = MethodChannel('test.herdr.tools_sheet/runtime');
    const eventChannel = EventChannel('test.herdr.tools_sheet/events');
    MockStreamHandlerEventSink? eventSink;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
      call,
    ) async {
      final args = (call.arguments as Map<Object?, Object?>?) ?? const {};
      switch (call.method) {
        case 'getRuntimeState':
          return {
            'supported': true,
            'embedded': true,
            'ready': true,
            'running': false,
            'failed': false,
            'condition': 'INSTALLED_HEALTHY',
            'setupState': 'READY',
            'terminalUsable': true,
            'needsDownload': false,
            'downloadSizeMb': 0,
            'imageVersion': '13 (trixie)',
            'message': 'Ready',
            'percent': 100,
            'downloadPercent': 0,
            'entries': 100,
            'optionalStatus': 'COMPLETE',
            'activeSessionCount': 1,
            'savedSessionCount': 0,
            'freeStorageMb': 34472,
            'serviceBound': true,
            'rootfsPath': '/data/local/rootfs',
            'homePath': '/home/senzu',
          };
        case 'execOpen':
          return const <String, dynamic>{};
        case 'execCloseInput':
          final execId = args['exec_id'] as String;
          scheduleMicrotask(() {
            const out =
                'OK|python3|Python 3.13.5\n'
                'OK|git|git version 2.47.3\n'
                'OK|curl|curl 8.14.1\n'
                'OK|node|v26.13.1\n'
                'OK|opencode|opencode v2.4.1\n'
                'MISSING|claude|\n'
                'MISSING|codex|\n'
                'MISSING|omp|\n';
            eventSink?.success({
              'event': 'exec.stdout',
              'exec_id': execId,
              'bytes': Uint8List.fromList(utf8.encode(out)),
            });
            eventSink?.success({'event': 'exec.exit', 'exec_id': execId, 'exit_code': 0});
          });
          return const <String, dynamic>{};
        default:
          return const <String, dynamic>{};
      }
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(
        onListen: (_, events) {
          eventSink = events;
        },
        onCancel: (_) {
          eventSink = null;
        },
      ),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
    });

    final service = LocalRuntimeService(methodChannel: runtimeChannel, eventChannel: eventChannel);
    addTearDown(service.dispose);
    await service.start(autoInitialize: false);
    final keepEvents = service.events.listen((_) {});
    addTearDown(keepEvents.cancel);
    final transport = LocalHerdrTransport(service);
    addTearDown(transport.close);
    final machine = MachineConnection(
      profile: MachineProfile.localDebian(),
      api: HerdrApi(transport),
      backoff: (_) => const Duration(hours: 1),
      pollInterval: const Duration(hours: 1),
    );
    addTearDown(machine.dispose);

    tester.view.physicalSize = const Size(360, 640) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(showLocalToolsSheet(context, machine: machine, runtime: service)),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('open'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(tester.takeException(), isNull);
    expect(find.text('Runtime & tools'), findsOneWidget);
    expect(find.text('python3'), findsOneWidget);
    await tester.drag(find.byType(SingleChildScrollView), const Offset(0, -300));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    expect(find.text('Stop background runtime'), findsOneWidget);
    expect(find.text('Reinstall Debian 13 (keep /home)'), findsOneWidget);
  });

  test(
    'Arch Linux ARM64 profile, ensureLocalMachines, LocalRuntimes event isolation, and pacman tool install',
    () async {
      final archProfile = MachineProfile.localArch();
      expect(archProfile.isLocal, isTrue);
      expect(archProfile.isLocalArch, isTrue);
      expect(archProfile.isLocalDebian, isFalse);
      expect(archProfile.id, localArchMachineId);

      final parsed = MachineProfile.tryParse(archProfile.toJson());
      expect(parsed, isNotNull);
      expect(parsed!.isLocalArch, isTrue);
      expect(parsed.label, 'Arch Linux (Local)');

      final repo = MachineRepository(profiles: MemoryProfileStore(), secrets: MemorySecretStore());
      final both = await repo.ensureLocalMachines();
      expect(both.debian.id, localMachineId);
      expect(both.arch.id, localArchMachineId);
      expect(repo.machines.map((m) => m.id), [localMachineId, localArchMachineId]);

      // Idempotent second call must not duplicate entries.
      await repo.ensureLocalMachines();
      expect(repo.machines.length, 2);

      const runtimeChannel = MethodChannel('test.herdr.dual/runtime');
      const eventChannel = EventChannel('test.herdr.dual/events');
      final recorded = <(String, Map<Object?, Object?>)>[];
      MockStreamHandlerEventSink? eventSink;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runtimeChannel, (
        call,
      ) async {
        final args = (call.arguments as Map<Object?, Object?>?) ?? const {};
        recorded.add((call.method, args));
        final id = args['machineId'] as String?;
        if (call.method == 'getRuntimeState') {
          if (id == localArchMachineId) {
            return {
              'machineId': localArchMachineId,
              'distroName': 'Arch Linux ARM',
              'editionName': 'SenzuTerm Rolling',
              'packageManager': 'pacman',
              'imageSourceUrl': 'https://github.com/gr1ksdev/SenzuTerm/releases/download/v1/arch.tar.gz',
              'supported': true,
              'embedded': false,
              'ready': false,
              'running': false,
              'failed': false,
              'condition': 'NOT_INSTALLED',
              'setupState': 'NOT_INSTALLED',
              'terminalUsable': false,
              'needsDownload': true,
              'downloadSizeMb': 140,
              'imageVersion': 'rolling',
              'message': 'Tap Download to install Arch Linux ARM.',
              'percent': 0,
              'downloadPercent': -1,
              'entries': 0,
              'optionalStatus': 'NOT_STARTED',
              'activeSessionCount': 0,
              'savedSessionCount': 0,
              'freeStorageMb': 4096,
              'serviceBound': false,
              'rootfsPath': '/data/local/arch',
              'homePath': '/home/senzu',
            };
          }
          return {
            'machineId': localMachineId,
            'distroName': 'Debian',
            'editionName': 'SenzuTerm Trixie',
            'packageManager': 'dpkg',
            'supported': true,
            'embedded': true,
            'ready': true,
            'running': false,
            'failed': false,
            'condition': 'INSTALLED_HEALTHY',
            'setupState': 'READY',
            'terminalUsable': true,
            'needsDownload': false,
            'downloadSizeMb': 0,
            'imageVersion': '13 (trixie)',
            'message': 'Ready',
            'percent': 100,
            'downloadPercent': -1,
            'entries': 100,
            'optionalStatus': 'COMPLETE',
            'activeSessionCount': 0,
            'savedSessionCount': 0,
            'freeStorageMb': 4096,
            'serviceBound': false,
            'rootfsPath': '/data/local/debian',
            'homePath': '/home/senzu',
          };
        }
        return const <String, dynamic>{};
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
        eventChannel,
        MockStreamHandler.inline(onListen: (_, events) => eventSink = events, onCancel: (_) => eventSink = null),
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          runtimeChannel,
          null,
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(eventChannel, null);
      });

      final debian = LocalRuntimeService(
        machineId: localMachineId,
        methodChannel: runtimeChannel,
        eventChannel: eventChannel,
      );
      final arch = LocalRuntimeService(
        machineId: localArchMachineId,
        methodChannel: runtimeChannel,
        eventChannel: eventChannel,
      );
      final runtimes = LocalRuntimes(debian: debian, arch: arch);
      addTearDown(runtimes.dispose);

      await debian.start(autoInitialize: false);
      await arch.start(autoInitialize: false);

      // Debian omits machineId; Arch injects machineId: 'local-arch'.
      final debianCall = recorded.firstWhere((c) => c.$1 == 'getRuntimeState' && !c.$2.containsKey('machineId'));
      final archCall = recorded.firstWhere((c) => c.$1 == 'getRuntimeState' && c.$2['machineId'] == localArchMachineId);
      expect(debianCall.$2.isEmpty, isTrue);
      expect(archCall.$2['machineId'], localArchMachineId);

      expect(debian.state.ready, isTrue);
      expect(arch.state.ready, isFalse);
      expect(arch.state.needsDownload, isTrue);
      expect(arch.state.packageManager, 'pacman');

      // Event isolation: Arch download event updates Arch only, not Debian.
      eventSink?.success({
        'event': 'runtime.state',
        'machineId': localArchMachineId,
        'runtime': {
          'machineId': localArchMachineId,
          'distroName': 'Arch Linux ARM',
          'editionName': 'SenzuTerm Rolling',
          'packageManager': 'pacman',
          'supported': true,
          'embedded': false,
          'ready': false,
          'running': true,
          'failed': false,
          'condition': 'NOT_INSTALLED',
          'setupState': 'DOWNLOADING',
          'terminalUsable': false,
          'needsDownload': true,
          'downloadSizeMb': 140,
          'imageVersion': 'rolling',
          'message': 'Downloading Arch Linux ARM…',
          'percent': 0,
          'downloadPercent': 42,
          'entries': 0,
          'optionalStatus': 'NOT_STARTED',
          'activeSessionCount': 0,
          'serviceBound': false,
          'rootfsPath': '/data/local/arch',
          'homePath': '/home/senzu',
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(arch.state.isDownloading, isTrue);
      expect(arch.state.downloadPercent, 42);
      expect(debian.state.running, isFalse);
      expect(debian.state.ready, isTrue);

      expect(
        LocalRuntimeTools.installCommand(['python3', 'git', 'node'], packageManager: 'pacman'),
        contains('pacman -Syu --noconfirm python git nodejs'),
      );
    },
  );
}
