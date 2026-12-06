import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, FileSystemEntityType, SocketException, zlib;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart' show SSHSocket;

import '../host/host_link.dart' show HostException, HostLinkLost;
import '../models/remote_file.dart';
import '../models/remote_search.dart';
import '../models/web_bridge.dart';
import 'herdr_transport.dart';
import 'local_keeper_script.dart';
import 'local_runtime_service.dart';
import 'local_worktrees.dart';
import 'web_bridge.dart';

/// In-process [HerdrTransport] backed by Android's local Debian 13 PRoot
/// runtime (`TermService` + `GardenTermSession`) via [LocalRuntimeService].
class LocalHerdrTransport implements HerdrTransport {
  LocalHerdrTransport(this._service, {Map<int, String> Function()? dockPorts}) : _dockPorts = dockPorts;

  final LocalRuntimeService _service;
  final Map<int, String> Function()? _dockPorts;
  bool _closed = false;
  bool _backgrounded = false;
  bool _installed = false;
  Future<void>? _installing;
  int _inboxSeq = 0;

  final Set<ExecChannel> _activeExecs = <ExecChannel>{};
  final Set<void Function(bool background)> _backgroundWatchers = <void Function(bool)>{};

  List<String>? _cachedManifests;
  DateTime? _manifestsCachedAt;

  late final WebBridgeHost _web = WebBridgeHost(
    stat: statFile,
    read: (path, offset, length) => readFile(path, offset: offset, length: length),
    dial: _dialLocal,
  );

  late final LocalWorktrees _worktrees = LocalWorktrees(
    runExec: _runExecCommand,
    getSnapshot: () => _service.invoke('getSnapshot'),
    createSession: (params) => _service.invoke('createSession', params),
    setWorkspaceWorktree: (wsId, wt) => _service.setWorkspaceWorktree(wsId, wt),
    closeWorkspace: (wsId) => _service.invoke('closeWorkspace', {'workspace_id': wsId}),
  );

  @override
  Future<Map<String, dynamic>> request(String method, [Map<String, dynamic> params = const {}]) async {
    if (_closed) {
      throw const HerdrTransportException('Local transport is closed');
    }
    switch (method) {
      case 'ping':
        return {'version': _service.state.isArch ? 'local-arch-aarch64' : 'local-debian-13'};
      case 'session.snapshot':
        final snap = await _service.invoke('getSnapshot');
        return {'snapshot': snap};
      case 'pane.read':
        return _service.invoke('readPane', params);
      case 'pane.send_text':
        return _service.invoke('sendText', params);
      case 'pane.send_keys':
        return _service.invoke('sendKeys', params);
      case 'pane.send_input':
        return _service.invoke('sendInput', params);
      case 'pane.send_mouse_wheel':
        return _service.invoke('sendMouseWheel', params);
      case 'workspace.create':
        final created = await _service.invoke('createSession', params);
        final rawCwd = params['cwd'];
        final wsId = (created['workspace'] as Map?)?['workspace_id'] as String?;
        if (rawCwd is String && rawCwd.startsWith('/') && wsId != null && wsId.isNotEmpty) {
          final wt = await _worktrees.provenanceForFolder(rawCwd);
          if (wt != null) {
            try {
              await _service.setWorkspaceWorktree(wsId, wt);
              final ws = created['workspace'];
              if (ws is Map) ws['worktree'] = wt;
            } on Object {
              // Best-effort git provenance enrichment.
            }
          }
        }
        return created;
      case 'tab.create':
        return _service.invoke('createSession', params);
      case 'pane.split':
        final targetId = params['target_pane_id'];
        if (targetId is! String || targetId.isEmpty) {
          throw const HerdrApiException('invalid_request', 'target_pane_id is required');
        }
        return _service.splitPane(
          targetPaneId: targetId,
          workspaceId: params['workspace_id'] as String?,
          cwd: params['cwd'] as String?,
        );
      case 'pane.process_info':
        final paneId = params['pane_id'];
        if (paneId is! String || paneId.isEmpty) {
          throw const HerdrApiException('invalid_request', 'pane_id is required');
        }
        return _service.getPaneProcessInfo(paneId);
      case 'agent.prompt':
        return _handleAgentPrompt(params);
      case 'server.agent_manifests':
        return _handleAgentManifests();
      case 'integration.install':
        return _handleIntegrationInstall(params);
      case 'worktree.list':
        return _worktrees.list(cwd: params['cwd'] as String?, workspaceId: params['workspace_id'] as String?);
      case 'worktree.create':
        final cwd = params['cwd'];
        if (cwd is! String || cwd.isEmpty) {
          throw const HerdrApiException('invalid_request', 'cwd is required');
        }
        return _worktrees.create(cwd: cwd, branch: params['branch'] as String?);
      case 'worktree.open':
        final repoCwd = params['cwd'];
        final wtPath = params['path'];
        if (repoCwd is! String || wtPath is! String) {
          throw const HerdrApiException('invalid_request', 'cwd and path are required');
        }
        return _worktrees.open(repoPath: repoCwd, path: wtPath);
      case 'worktree.remove':
        final wsId = params['workspace_id'];
        if (wsId is! String || wsId.isEmpty) {
          throw const HerdrApiException('invalid_request', 'workspace_id is required');
        }
        return _worktrees.remove(wsId);
      case 'pane.close':
        return _service.invoke('closePane', params);
      case 'tab.close':
        return _service.invoke('closeTab', params);
      case 'workspace.close':
        return _service.invoke('closeWorkspace', params);
      case 'workspace.rename':
        return _service.invoke('renameWorkspace', params);
      case 'tab.rename':
        return _service.invoke('renameTab', params);
      case 'pane.rename':
        return _service.invoke('renamePane', params);
      default:
        throw HerdrApiException('invalid_request', 'unknown variant `$method`');
    }
  }

  @override
  Stream<Map<String, dynamic>> events(List<Map<String, dynamic>> subscriptions) {
    final wanted = <String>{};
    final wantedStatusPanes = <String>{};
    for (final sub in subscriptions) {
      final type = sub['type'];
      if (type is! String) continue;
      wanted.add(type);
      if (type == 'pane.agent_status_changed') {
        final paneId = sub['pane_id'];
        if (paneId is String && paneId.isNotEmpty) {
          wantedStatusPanes.add(paneId);
        }
      }
    }
    late final StreamController<Map<String, dynamic>> controller;
    StreamSubscription<Map<String, dynamic>>? sub;

    controller = StreamController<Map<String, dynamic>>(
      onListen: () {
        if (_closed) {
          controller.addError(const HerdrTransportException('Local transport is closed'));
          unawaited(controller.close());
          return;
        }
        controller.add({'event': subscriptionStartedEvent});
        sub = _service.events.listen(
          (event) {
            final type = event['event'] as String?;
            if (type == null) return;
            if (type == 'pane.updated' || type == 'pane.title_changed') {
              if (!wanted.contains('pane.updated')) return;
              final paneMap = event['pane'];
              final paneId = event['pane_id'] as String?;
              if (paneMap is Map) {
                controller.add({
                  'event': 'pane_updated',
                  'data': {'pane': paneMap},
                });
              } else if (paneId != null) {
                controller.add({
                  'event': 'pane_updated',
                  'data': {
                    'pane': {'pane_id': paneId},
                  },
                });
              }
              return;
            }
            if (type == 'pane.agent_status_changed') {
              if (!wanted.contains('pane.agent_status_changed')) return;
              final paneId = event['pane_id'] as String?;
              if (wantedStatusPanes.isNotEmpty && (paneId == null || !wantedStatusPanes.contains(paneId))) {
                return;
              }
              controller.add({'event': 'pane_agent_status_changed', 'data': event});
              return;
            }
            if (wanted.contains(type) || type == 'runtime.state') {
              controller.add({'event': type.replaceAll('.', '_'), 'data': event});
            }
          },
          onError: controller.addError,
          onDone: controller.close,
        );
      },
      onCancel: () => sub?.cancel(),
    );
    return controller.stream;
  }

  @override
  void setBackground(bool background) {
    if (_backgrounded == background) return;
    _backgrounded = background;
    unawaited(_service.setBackground(background));
    for (final listener in _backgroundWatchers.toList()) {
      listener(background);
    }
  }

  @override
  void reset() {
    // Do NOT kill local PTY sessions on transient lifecycle/network transitions.
  }

  Future<ExecChannel> _openTrackedExec(String command) async {
    final channel = await _service.openExec(command);
    _activeExecs.add(channel);
    unawaited(
      channel.exitCode.whenComplete(() {
        _activeExecs.remove(channel);
      }),
    );
    return channel;
  }

  /// Opens a direct PRoot exec channel (retained for low-level tests).
  Future<ExecChannel> openExec(String command, {bool zipped = false}) async {
    if (_closed) {
      throw const HerdrTransportException('Local transport is closed');
    }
    try {
      final channel = await _openTrackedExec(command);
      return zipped ? _ZippedExecChannel(channel) : channel;
    } on HerdrApiException catch (e) {
      throw HerdrTransportException(e.message, fatal: false);
    }
  }

  /// Runs a short shell command inside the local Debian 13 runtime and returns
  /// its exit code, stdout, and stderr tail.
  Future<({int? exitCode, String stdout, String stderr})> runCommand(
    String command, {
    Duration timeout = const Duration(seconds: 15),
  }) {
    if (_closed) {
      return Future.error(const HerdrTransportException('Local transport is closed'));
    }
    return _runExecCommand(command, timeout: timeout);
  }

  @override
  Future<Object?> hostCall(
    String service,
    String method, [
    Map<String, Object?> args = const {},
    Duration? timeout,
  ]) async {
    if (_closed) {
      throw const HostLinkLost('Local transport is closed');
    }
    if (service == 'ports') {
      return _portsCall(method, args);
    }
    if (service == 'made') {
      return _madeCall(method, args);
    }
    if (service != 'keeper') {
      throw HostException('unavailable', '$service is not available on the local runtime');
    }
    final command = _keeperCallCommand(method, args);
    final effectiveTimeout = timeout ?? const Duration(seconds: 30);
    var result = await _runKeeperCall(command, effectiveTimeout);
    if (result.exitCode == 65) {
      await _ensureKeeperInstalled();
      result = await _runKeeperCall(command, effectiveTimeout);
    }
    _installed = true;
    final code = result.exitCode;
    if (code != 0) {
      throw _exitToHostException(code, result.stderrTail);
    }
    if (result.lines.isEmpty) return null;
    final line = result.lines.last.trim();
    if (line.isEmpty) return null;
    try {
      return jsonDecode(line);
    } on FormatException catch (e) {
      throw HostException('bad_response', 'The keeper answered something unreadable: $e');
    }
  }

  Future<Object?> _portsCall(String method, Map<String, Object?> args) async {
    try {
      switch (method) {
        case 'list':
          final dockMap = _dockPorts?.call() ?? const <int, String>{};
          return await _service.portsList(extraPorts: dockMap.keys.toList(growable: false), portLabels: dockMap);
        case 'probe':
          final host = args['host'] is String ? args['host']! as String : '127.0.0.1';
          final port = args['port'] is num ? (args['port']! as num).toInt() : 0;
          return await _service.portsProbe(host, port);
        default:
          throw HostException('bad_request', 'Unknown ports method: $method');
      }
    } on HerdrApiException catch (e) {
      throw HostException(e.code, e.message);
    }
  }

  Future<Object?> _madeCall(String method, Map<String, Object?> args) async {
    if (method != 'verify') {
      throw HostException('bad_request', 'Unknown made method: $method');
    }
    final rawItems = args['items'];
    if (rawItems is! List) {
      throw const HostException('bad_request', 'made.verify requires items');
    }
    final items = <Map<String, Object?>>[
      for (final item in rawItems)
        if (item is Map)
          {
            for (final e in item.entries)
              if (e.key is String) e.key as String: e.value,
          }
        else
          throw const HostException('bad_request', 'made.verify item must be an object'),
    ];
    try {
      return await _service.madeVerify(items);
    } on HerdrApiException catch (e) {
      throw HostException(e.code, e.message);
    }
  }

  @override
  Future<ExecChannel> openHostStream(String service, String method, [Map<String, Object?> args = const {}]) async {
    if (_closed) {
      throw const HostLinkLost('Local transport is closed');
    }
    if (service != 'keeper') {
      throw HostException('unavailable', '$service is not available on the local runtime');
    }
    final command = _keeperStreamCommand(method, args);
    if (!_installed) {
      await _ensureKeeperInstalled();
    }
    try {
      return await _openTrackedExec(command);
    } on HerdrApiException catch (e) {
      throw HerdrTransportException(e.message, fatal: false);
    }
  }

  @override
  Stream<Object?> openHostMessages(String service, String method, [Map<String, Object?> args = const {}]) {
    if (_closed) {
      return Stream<Object?>.error(const HostLinkLost('Local transport is closed'));
    }
    if (service != 'ports' || method != 'watch') {
      return Stream<Object?>.error(
        HostException('unavailable', '$service.$method is not available on the local runtime'),
      );
    }
    final rawMs = args['interval_ms'] is num ? (args['interval_ms']! as num).toInt() : 2000;
    final interval = Duration(milliseconds: rawMs < 1000 ? 1000 : rawMs);
    var cancelled = false;
    var inFlight = false;
    var sentInitial = false;
    Timer? timer;
    late final StreamController<Object?> controller;
    final current = <String, Map<String, Object?>>{};

    String listenerKey(Map<String, Object?> l) => '${l['family']}|${l['addr']}|${l['port']}';

    Future<void> poll(bool initial) async {
      if (cancelled || _closed || _backgrounded || controller.isClosed || inFlight) return;
      inFlight = true;
      try {
        final dockMap = _dockPorts?.call() ?? const <int, String>{};
        final raw = await _service.portsList(extraPorts: dockMap.keys.toList(growable: false), portLabels: dockMap);
        if (cancelled || _closed || controller.isClosed) return;
        final list = [
          for (final item in (raw['listeners'] as List?) ?? const [])
            if (item is Map)
              <String, Object?>{
                for (final e in item.entries)
                  if (e.key is String) e.key as String: e.value,
              },
        ];
        if (initial || !sentInitial) {
          sentInitial = true;
          current
            ..clear()
            ..addEntries([for (final l in list) MapEntry(listenerKey(l), l)]);
          controller.add({'source': raw['source'] ?? 'proc', 'listeners': list});
        } else {
          final next = {for (final l in list) listenerKey(l): l};
          final opened = <Map<String, Object?>>[];
          final closed = <Map<String, Object?>>[];
          for (final entry in current.entries) {
            if (!next.containsKey(entry.key)) {
              closed.add(entry.value);
            }
          }
          for (final entry in next.entries) {
            final prev = current[entry.key];
            if (prev == null || prev['pid'] != entry.value['pid'] || prev['process'] != entry.value['process']) {
              opened.add(entry.value);
            }
          }
          current
            ..clear()
            ..addAll(next);
          if (opened.isNotEmpty || closed.isNotEmpty) {
            controller.add({'opened': opened, 'closed': closed});
          }
        }
      } on HerdrApiException catch (e, s) {
        if (!cancelled && !controller.isClosed) {
          controller.addError(HostException(e.code, e.message), s);
          timer?.cancel();
          await controller.close();
        }
      } on Object catch (e, s) {
        if (!cancelled && !controller.isClosed) {
          controller.addError(e, s);
          timer?.cancel();
          await controller.close();
        }
      } finally {
        inFlight = false;
      }
    }

    void onBgChange(bool bg) {
      if (cancelled || _closed || controller.isClosed) return;
      if (bg) {
        timer?.cancel();
        timer = null;
      } else {
        unawaited(poll(!sentInitial));
        timer ??= Timer.periodic(interval, (_) => unawaited(poll(false)));
      }
    }

    controller = StreamController<Object?>(
      onListen: () {
        _backgroundWatchers.add(onBgChange);
        if (!_backgrounded) {
          unawaited(poll(true));
          timer = Timer.periodic(interval, (_) => unawaited(poll(false)));
        }
      },
      onCancel: () {
        cancelled = true;
        _backgroundWatchers.remove(onBgChange);
        timer?.cancel();
      },
    );
    return controller.stream;
  }

  String _keeperCallCommand(String method, Map<String, Object?> args) {
    try {
      switch (method) {
        case 'probe':
          return localKeeperProbeCommand();
        case 'list':
          return localKeeperListCommand();
        case 'start':
          final agent = args['agent'] is String ? args['agent']! as String : '';
          final cwd = args['cwd'] is String ? args['cwd']! as String : '';
          return localKeeperStartCommand(agent: agent, cwd: cwd);
        case 'history':
          final agent = args['agent'] is String ? args['agent']! as String : '';
          final rawCwd = args['cwd'];
          if (rawCwd != null && rawCwd is! String) {
            throw ArgumentError.value(rawCwd, 'cwd', 'invalid folder');
          }
          return localKeeperHistoryCommand(agent: agent, cwd: rawCwd as String?);
        case 'kill':
          final id = args['id'] is String ? args['id']! as String : '';
          return localKeeperKillCommand(id);
        case 'delete':
          final agent = args['agent'] is String ? args['agent']! as String : '';
          final sessionId = args['session_id'] is String ? args['session_id']! as String : '';
          return localKeeperDeleteCommand(agent: agent, sessionId: sessionId);
        default:
          throw HostException('bad_request', 'Unknown keeper method: $method');
      }
    } on ArgumentError catch (e) {
      throw HostException('bad_request', '${e.message ?? e}');
    }
  }

  String _keeperStreamCommand(String method, Map<String, Object?> args) {
    try {
      switch (method) {
        case 'attach':
          final id = args['id'] is String ? args['id']! as String : '';
          return localKeeperAttachCommand(id, zipped: false);
        case 'follow':
          final path = args['path'] is String ? args['path']! as String : '';
          final from = args['from'] is num ? (args['from']! as num).toInt() : null;
          final until = args['to'] is num ? (args['to']! as num).toInt() : null;
          final digest = args['digest'] == true;
          final tailBytes = args['tail_bytes'] is num ? (args['tail_bytes']! as num).toInt() : null;
          return localKeeperFollowCommand(
            path,
            from: from,
            until: until,
            digest: digest,
            tailBytes: tailBytes,
            zipped: false,
          );
        case 'blob':
          final path = args['path'] is String ? args['path']! as String : '';
          final start = args['start'] is num ? (args['start']! as num).toInt() : -1;
          final hash = args['hash'] is String ? args['hash']! as String : '';
          return localKeeperBlobCommand(path, start: start, hash: hash);
        default:
          throw HostException('bad_request', 'Unknown keeper stream: $method');
      }
    } on ArgumentError catch (e) {
      throw HostException('bad_request', '${e.message ?? e}');
    }
  }

  Future<({int? exitCode, List<String> lines, String stderrTail})> _runKeeperCall(
    String command,
    Duration timeout,
  ) async {
    final ExecChannel channel;
    try {
      channel = await _service.openExec(command);
    } on HerdrApiException catch (e) {
      throw HerdrTransportException(e.message, fatal: false);
    }
    final lines = <String>[];
    final done = Completer<void>();
    var linesEnded = false;
    final sub = channel.lines.listen(
      lines.add,
      onError: (Object e, StackTrace s) {
        if (!done.isCompleted) done.completeError(e, s);
      },
      onDone: () {
        linesEnded = true;
        if (!done.isCompleted) done.complete();
      },
    );
    try {
      await channel.closeInput();
      final int? code;
      try {
        final results = await Future.wait<Object?>([done.future, channel.exitCode]).timeout(timeout);
        code = results[1] as int?;
      } on TimeoutException {
        throw const HostException('timeout', 'The local command did not answer in time.', retryable: true);
      }
      return (exitCode: code, lines: lines, stderrTail: channel.stderrTail);
    } finally {
      if (!linesEnded) {
        try {
          await sub.cancel().timeout(const Duration(seconds: 1));
        } on Object {
          // Ignore stream cancel errors/timeouts on cleanup.
        }
      }
      try {
        await channel.close().timeout(const Duration(seconds: 2));
      } on Object {
        // Channel already closed.
      }
    }
  }

  Future<void> _ensureKeeperInstalled() {
    final active = _installing;
    if (active != null) return active;
    late final Future<void> future;
    future = _installKeeper().whenComplete(() {
      if (identical(_installing, future)) _installing = null;
    });
    return _installing = future;
  }

  Future<void> _installKeeper() async {
    final ExecChannel channel;
    try {
      channel = await _service.openExec(localKeeperInstallCommand());
    } on HerdrApiException catch (e) {
      throw HostException('install_failed', e.message);
    } on HerdrTransportException catch (e) {
      throw HostException('install_failed', e.message);
    }
    final sub = channel.lines.listen((_) {}, onError: (Object _) {});
    try {
      final payload = localKeeperInstallPayload();
      for (final line in payload.split('\n')) {
        if (line.isNotEmpty) channel.send(line);
      }
      await channel.closeInput();
      final code = await channel.exitCode.timeout(const Duration(seconds: 20));
      if (code != 0) {
        final why = channel.stderrTail;
        throw HostException(
          code == 78 ? 'unavailable' : 'install_failed',
          why.isEmpty ? 'Couldn’t set up the local agent helper (exit $code).' : why,
        );
      }
      _installed = true;
    } on TimeoutException {
      throw const HostException('install_failed', 'Timed out installing the local agent helper.');
    } finally {
      await sub.cancel();
      try {
        await channel.close().timeout(const Duration(seconds: 2));
      } on Object {
        // Channel already closed.
      }
    }
  }

  static HostException _exitToHostException(int? code, String stderrTail) {
    final why = stderrTail.trim();
    return switch (code) {
      null => const HostLinkLost('The local exec channel closed unexpectedly.'),
      64 => HostException('bad_request', why.isEmpty ? 'Bad request.' : why),
      65 || 78 => HostException('unavailable', why.isEmpty ? 'Agent helper unavailable.' : why),
      66 => HostException('not_found', why.isEmpty ? 'Not found.' : why),
      67 => HostException('agent_exited', why.isEmpty ? 'The agent has exited.' : why),
      69 => HostException('agent_missing', why.isEmpty ? 'That agent is not installed.' : why),
      _ => HostException('failed', why.isEmpty ? 'Local command failed (exit $code).' : why),
    };
  }

  @override
  bool get supportsFiles => _service.state.ready;

  @override
  Future<RemoteStat> statFile(String path) async {
    final raw = await _service.invokeFs<Map<Object?, Object?>>('fsStat', {'path': path});
    return RemoteStat.fromJson(raw);
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    final list = await _service.invokeFs<List<Object?>>('fsList', {'path': path});
    return [
      for (final item in list)
        if (item is Map) RemoteEntry.fromJson(item),
    ];
  }

  @override
  Future<Uint8List> readFile(String path, {int offset = 0, int length = remoteReadCap, RemoteStat? ifMatch}) async {
    final clamped = length > remoteReadCap ? remoteReadCap : length;
    if (ifMatch != null) {
      final current = await statFile(path);
      if (current.size != ifMatch.size || current.modified != ifMatch.modified) {
        throw RemoteFileChanged('The file changed since it was last read.', path: path);
      }
    }
    return _service.invokeFs<Uint8List>('fsRead', {'path': path, 'offset': offset, 'length': clamped});
  }

  @override
  Future<String> realPath(String path) => _service.invokeFs<String>('fsRealPath', {'path': path});

  @override
  Stream<RemoteStat?> watchFile(String path) {
    var cancelled = false;
    late final StreamController<RemoteStat?> controller;
    Timer? timer;

    Future<void> poll(RemoteStat? Function() last, void Function(RemoteStat? next) setLast, bool initial) async {
      if (cancelled || controller.isClosed) return;
      try {
        final stat = await statFile(path);
        if (cancelled || controller.isClosed) return;
        if (initial || stat != last()) {
          setLast(stat);
          controller.add(stat);
        }
      } on RemoteFileException catch (e) {
        if (cancelled || controller.isClosed) return;
        if (e.kind == RemoteFileErrorKind.notFound) {
          if (initial || last() != null) {
            setLast(null);
            controller.add(null);
          }
        } else {
          controller.addError(e);
          await controller.close();
          timer?.cancel();
        }
      } on Object catch (e, s) {
        if (cancelled || controller.isClosed) return;
        controller.addError(e, s);
        await controller.close();
        timer?.cancel();
      }
    }

    RemoteStat? previous;
    controller = StreamController<RemoteStat?>(
      onListen: () {
        unawaited(poll(() => previous, (v) => previous = v, true));
        timer = Timer.periodic(const Duration(seconds: 3), (_) {
          unawaited(poll(() => previous, (v) => previous = v, false));
        });
      },
      onCancel: () {
        cancelled = true;
        timer?.cancel();
      },
    );
    return controller.stream;
  }

  @override
  Future<Uint8List?> thumbnailFile(String path, {int maxPx = 256, RemoteStat? expect, Future<void>? cancelled}) async {
    if (_closed) return null;
    var isCancelled = false;
    unawaited(cancelled?.then((_) => isCancelled = true, onError: (_) {}));
    try {
      final thumbFuture = _service.fsThumb(
        path,
        maxPx: maxPx,
        expectedSize: expect?.size,
        expectedMtimeMs: expect?.modified?.millisecondsSinceEpoch,
      );
      final Map<String, dynamic>? raw;
      if (cancelled != null) {
        raw = await Future.any<Map<String, dynamic>?>([
          thumbFuture.then<Map<String, dynamic>?>((v) => v),
          cancelled.then<Map<String, dynamic>?>((_) => null),
        ]);
        if (isCancelled || raw == null) return null;
      } else {
        raw = await thumbFuture;
      }
      final bytes = raw['bytes'];
      if (bytes is Uint8List) return bytes;
      if (bytes is List<int>) return Uint8List.fromList(bytes);
      return null;
    } on RemoteFileException {
      return null;
    } on HerdrTransportException {
      return null;
    }
  }

  @override
  Stream<FileSearchEvent> searchFiles(FileSearchSpec spec) {
    var cancelled = false;
    late final StreamController<FileSearchEvent> controller;

    Future<void> run() async {
      try {
        final raw = await _service.fsSearch(spec.toJson());
        if (cancelled || controller.isClosed) return;
        final rawEntries = (raw['entries'] as List?) ?? const [];
        final entries = <RemoteEntry>[
          for (final item in rawEntries)
            if (item is Map) RemoteEntry.fromJson(item),
        ];
        const batchSize = 100;
        for (var i = 0; i < entries.length; i += batchSize) {
          if (cancelled || controller.isClosed) return;
          final end = i + batchSize < entries.length ? i + batchSize : entries.length;
          controller.add(FileSearchBatch(entries.sublist(i, end)));
        }
        if (cancelled || controller.isClosed) return;
        controller.add(
          FileSearchDone(
            scanned: (raw['scanned'] as num?)?.toInt() ?? 0,
            truncated: raw['truncated'] == true,
            skippedDirs: (raw['skipped_dirs'] as num?)?.toInt() ?? 0,
          ),
        );
        await controller.close();
      } on Object catch (e, s) {
        if (!cancelled && !controller.isClosed) {
          controller.addError(e, s);
          await controller.close();
        }
      }
    }

    controller = StreamController<FileSearchEvent>(onListen: () => unawaited(run()), onCancel: () => cancelled = true);
    return controller.stream;
  }

  Future<void> makeDirs(String path) => _service.invokeFs<void>('fsMakeDirs', {'path': path});

  Future<void> removeFile(String path) => _service.invokeFs<void>('fsRemove', {'path': path});

  @override
  Future<String> reserveInboxFile({required String key, required String name}) async {
    final home = await realPath('.');
    final keyHash = sha1.convert(utf8.encode(key)).toString().substring(0, 12);
    final dir = '$home/.herdr-mobile/inbox/$keyHash';
    await makeDirs(dir);
    final safeName = _sanitizeFileName(name);
    final now = DateTime.now().toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    String three(int v) => v.toString().padLeft(3, '0');
    final seq = _inboxSeq++;
    final stamp =
        '${now.year}${two(now.month)}${two(now.day)}T'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}${three(now.millisecond)}Z-$seq';
    return '$dir/$stamp-$safeName';
  }

  static String _sanitizeFileName(String raw) {
    final base = RemotePath.basename(raw.replaceAll('\\', '/')).trim();
    final cleaned = base.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_').replaceFirst(RegExp(r'^\.+'), '');
    if (cleaned.isEmpty) return 'file';
    return cleaned.length > 120 ? cleaned.substring(0, 120) : cleaned;
  }

  @override
  UploadJob uploadFile({
    required String localPath,
    required String inboxPath,
    void Function(int sent, int total)? onProgress,
  }) => _LocalUploadJob(_service, localPath, inboxPath, onProgress);

  @override
  Future<int> sweepInbox() async {
    final home = await realPath('.');
    final root = '$home/.herdr-mobile/inbox';
    final List<RemoteEntry> dirs;
    try {
      dirs = await listDirectory(root);
    } on RemoteFileException catch (e) {
      if (e.kind == RemoteFileErrorKind.notFound) return 0;
      rethrow;
    }
    final cutoff = DateTime.now().toUtc().subtract(const Duration(days: 14));
    var removed = 0;
    for (final dir in dirs) {
      if (!dir.isDirectory) continue;
      final List<RemoteEntry> files;
      try {
        files = await listDirectory(dir.path);
      } on RemoteFileException catch (e) {
        if (e.kind == RemoteFileErrorKind.notFound) continue;
        rethrow;
      }
      for (final file in files) {
        if (removed >= 200) return removed;
        if (!file.isFile) continue;
        final modified = file.modified;
        if (modified != null && modified.isBefore(cutoff)) {
          try {
            await removeFile(file.path);
            removed++;
          } on RemoteFileException catch (e) {
            if (e.kind != RemoteFileErrorKind.notFound) rethrow;
          }
        }
      }
    }
    return removed;
  }

  Future<SSHSocket> _dialLocal(String host, int port) async {
    if (!isPreviewHost(host)) {
      throw HerdrTransportException('Refusing non-local forward host: $host', fatal: true);
    }
    final candidates = switch (host.toLowerCase()) {
      'localhost' || '0.0.0.0' || '::' => const ['127.0.0.1', '::1'],
      final exact => [exact],
    };
    SocketException? lastError;
    for (final target in candidates) {
      try {
        return await SSHSocket.connect(target, port, timeout: const Duration(seconds: 3));
      } on SocketException catch (e) {
        lastError = e;
      }
    }
    throw HerdrTransportException(
      "Couldn’t reach localhost:$port: ${lastError?.message ?? 'connection failed'}",
      fatal: false,
    );
  }

  Future<({int? exitCode, String stdout, String stderr})> _runExecCommand(
    String command, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final ExecChannel channel;
    try {
      channel = await _openTrackedExec(command);
    } on HerdrApiException catch (e) {
      throw HerdrTransportException(e.message, fatal: false);
    }
    final lines = <String>[];
    final done = Completer<void>();
    var linesEnded = false;
    final sub = channel.lines.listen(
      lines.add,
      onError: (Object e, StackTrace s) {
        if (!done.isCompleted) done.completeError(e, s);
      },
      onDone: () {
        linesEnded = true;
        if (!done.isCompleted) done.complete();
      },
    );
    try {
      await channel.closeInput();
      final results = await Future.wait<Object?>([done.future, channel.exitCode]).timeout(timeout);
      return (exitCode: results[1] as int?, stdout: lines.join('\n'), stderr: channel.stderrTail);
    } on TimeoutException {
      throw const HerdrApiException('timeout', 'The local command did not answer in time.');
    } finally {
      if (!linesEnded) {
        try {
          await sub.cancel().timeout(const Duration(seconds: 1));
        } on Object {
          // Ignore stream cancel errors/timeouts on cleanup.
        }
      }
      _activeExecs.remove(channel);
      try {
        await channel.close().timeout(const Duration(seconds: 2));
      } on Object {
        // Channel already closed.
      }
    }
  }

  Future<Map<String, dynamic>> _handleAgentPrompt(Map<String, dynamic> params) async {
    final target = params['target'];
    final text = params['text'];
    if (target is! String || target.isEmpty || text is! String) {
      throw const HerdrApiException('invalid_request', 'target and text are required');
    }
    final snap = await _service.invoke('getSnapshot');
    Map<String, dynamic>? pane;
    for (final row in (snap['panes'] as List?) ?? const []) {
      if (row is Map && row['pane_id'] == target) {
        pane = row is Map<String, dynamic> ? row : Map<String, dynamic>.from(row);
        break;
      }
    }
    if (pane == null) {
      throw HerdrApiException('agent_not_found', 'Pane $target not found');
    }
    if (pane['agent_status'] == 'blocked') {
      throw const HerdrApiException('agent_blocked', 'Agent is waiting for an answer');
    }
    if (text.isNotEmpty) {
      await _service.invoke('sendText', {'pane_id': target, 'text': text});
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _service.invoke('sendKeys', {
      'pane_id': target,
      'keys': ['enter'],
    });
    return const {};
  }

  Future<Map<String, dynamic>> _handleAgentManifests() async {
    final now = DateTime.now();
    final cached = _cachedManifests;
    final cachedAt = _manifestsCachedAt;
    if (cached != null && cachedAt != null && now.difference(cachedAt) < const Duration(seconds: 15)) {
      return {
        'manifests': [
          for (final a in cached) {'agent': a},
        ],
      };
    }
    const probeCmd =
        'for a in opencode claude codex omp; do '
        'command -v "\$a" >/dev/null 2>&1 && printf "%s\\n" "\$a"; '
        'done';
    final res = await _runExecCommand(probeCmd, timeout: const Duration(seconds: 8));
    final found = [
      for (final line in res.stdout.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    _cachedManifests = found;
    _manifestsCachedAt = now;
    return {
      'manifests': [
        for (final a in found) {'agent': a},
      ],
    };
  }

  Future<Map<String, dynamic>> _handleIntegrationInstall(Map<String, dynamic> params) async {
    final target = params['target'];
    if (target is! String || target.isEmpty) {
      throw const HerdrApiException('invalid_request', 'target is required');
    }
    final distroLabel = _service.state.title;
    switch (target) {
      case 'omp':
        return {
          'details': {
            'messages': ['omp session tracking is active automatically on $distroLabel.'],
          },
        };
      case 'claude':
        await _runExecCommand('mkdir -p "\$HOME/.claude/sessions"', timeout: const Duration(seconds: 5));
        return const {
          'details': {
            'messages': ['Claude Code session tracking is enabled via local process inspection.'],
          },
        };
      case 'codex':
        await _runExecCommand('mkdir -p "\$HOME/.codex/sessions"', timeout: const Duration(seconds: 5));
        return {
          'details': {
            'messages': ['Codex session tracking directory verified on $distroLabel.'],
          },
        };
      default:
        throw HerdrApiException('invalid_request', 'Unknown integration target: $target');
    }
  }

  @override
  Future<WebBridgeInfo> openWebBridge(WebBridgeSpec spec) {
    if (_closed) {
      return Future<WebBridgeInfo>.error(const HerdrTransportException('Local transport is closed'));
    }
    return _web.open(spec);
  }

  @override
  Future<void> close() async {
    _closed = true;
    _backgroundWatchers.clear();
    final active = _activeExecs.toList(growable: false);
    _activeExecs.clear();
    await Future.wait([_web.close(), for (final ch in active) ch.close().catchError((Object _) {})]);
  }
}

class _LocalUploadJob implements UploadJob {
  _LocalUploadJob(
    LocalRuntimeService service,
    String localPath,
    String inboxPath,
    void Function(int sent, int total)? onProgress,
  ) : _inboxPath = inboxPath {
    _run(service, localPath, onProgress);
    // An ignored failure must never reach the zone as an unhandled error.
    unawaited(done.then<void>((_) {}, onError: (Object _) {}));
  }

  final String _inboxPath;
  final _completer = Completer<void>();
  bool _cancelled = false;

  @override
  Future<void> get done => _completer.future;

  Future<void> _run(
    LocalRuntimeService service,
    String localPath,
    void Function(int sent, int total)? onProgress,
  ) async {
    try {
      if (_cancelled) {
        _completer.completeError(UploadCancelled(path: _inboxPath));
        return;
      }
      final stat = await File(localPath).stat();
      final total = stat.type == FileSystemEntityType.file ? stat.size : 0;
      onProgress?.call(0, total);
      await service.invokeFs<void>('fsWriteFromLocal', {'localPath': localPath, 'remotePath': _inboxPath});
      if (_cancelled) {
        _completer.completeError(UploadCancelled(path: _inboxPath));
        return;
      }
      onProgress?.call(total, total);
      if (!_completer.isCompleted) _completer.complete();
    } on Object catch (e, s) {
      if (!_completer.isCompleted) {
        if (_cancelled) {
          _completer.completeError(UploadCancelled(path: _inboxPath));
        } else {
          _completer.completeError(e, s);
        }
      }
    }
  }

  @override
  void cancel() {
    _cancelled = true;
    if (!_completer.isCompleted) {
      _completer.completeError(UploadCancelled(path: _inboxPath));
    }
  }
}

class _CorruptZippedLines extends FormatException {
  const _CorruptZippedLines() : super('the keeper sent a replay that does not inflate');
}

class _ZippedExecChannel implements ExecChannel {
  _ZippedExecChannel(this._inner) {
    lines = _zippedLines(_inner.lines).transform(
      StreamTransformer<String, String>.fromHandlers(
        handleError: (error, stack, sink) {
          sink.addError(error, stack);
          if (error is _CorruptZippedLines) unawaited(_inner.close());
        },
      ),
    );
  }

  final ExecChannel _inner;

  @override
  late final Stream<String> lines;

  @override
  void send(String line) => _inner.send(line);

  @override
  Future<void> closeInput() => _inner.closeInput();

  @override
  Future<int?> get exitCode => _inner.exitCode;

  @override
  String get stderrTail => _inner.stderrTail;

  @override
  Future<void> close() => _inner.close();
}

Stream<String> _zippedLines(Stream<String> lines) {
  ByteConversionSink? inflater;
  ByteConversionSink? decoder;
  EventSink<String>? current;
  var partial = '';
  var broken = false;

  void onText(String chunk) {
    final text = partial + chunk;
    var from = 0;
    while (true) {
      final nl = text.indexOf('\n', from);
      if (nl < 0) break;
      if (nl > from) current!.add(text.substring(from, nl));
      from = nl + 1;
    }
    partial = text.substring(from);
  }

  void onInflated(List<int> data) => decoder!.add(data);

  return lines.transform(
    StreamTransformer<String, String>.fromHandlers(
      handleData: (line, sink) {
        if (broken) return;
        if (!line.startsWith('Z')) {
          sink.add(line);
          return;
        }
        current = sink;
        try {
          if (inflater == null) {
            decoder = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_CollectText(onText));
            inflater = zlib.decoder.startChunkedConversion(_CollectBytes(onInflated));
          }
          inflater!.add(base64.decode(line.substring(1)));
        } on Object {
          broken = true;
          sink.addError(const _CorruptZippedLines());
          sink.close();
        }
      },
      handleDone: (sink) {
        if (!broken) {
          current = sink;
          decoder?.close();
          if (partial.isNotEmpty) sink.add(partial);
        }
        inflater = null;
        decoder = null;
        sink.close();
      },
    ),
  );
}

class _CollectBytes implements Sink<List<int>> {
  const _CollectBytes(this._onData);
  final void Function(List<int>) _onData;
  @override
  void add(List<int> data) => _onData(data);
  @override
  void close() {}
}

class _CollectText implements Sink<String> {
  const _CollectText(this._onData);
  final void Function(String) _onData;
  @override
  void add(String data) => _onData(data);
  @override
  void close() {}
}
