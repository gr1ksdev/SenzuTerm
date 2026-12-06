import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../acp/json_rpc.dart' show splitLines;
import '../models/machine_profile.dart' show localArchMachineId, localMachineId;
import '../models/remote_file.dart';
import 'herdr_transport.dart';

/// Snapshot of an on-device ARM64 PRoot Linux runtime state on Android.
@immutable
class LocalRuntimeState {
  const LocalRuntimeState({
    this.machineId = localMachineId,
    this.distroName = 'Debian',
    this.editionName = 'SenzuTerm Trixie',
    this.packageManager = 'dpkg',
    this.imageSourceUrl = '',
    required this.supported,
    required this.embedded,
    required this.ready,
    required this.running,
    required this.failed,
    required this.condition,
    required this.setupState,
    required this.terminalUsable,
    required this.needsDownload,
    required this.downloadSizeMb,
    required this.imageVersion,
    required this.message,
    required this.percent,
    required this.downloadPercent,
    required this.entries,
    required this.error,
    required this.attentionCondition,
    required this.optionalStatus,
    required this.optionalError,
    required this.activeSessionCount,
    this.savedSessionCount = 0,
    this.freeStorageMb = 0,
    required this.serviceBound,
    required this.rootfsPath,
    required this.homePath,
  });

  static const initial = LocalRuntimeState(
    machineId: localMachineId,
    distroName: 'Debian',
    editionName: 'SenzuTerm Trixie',
    packageManager: 'dpkg',
    imageSourceUrl: '',
    supported: true,
    embedded: true,
    ready: false,
    running: false,
    failed: false,
    condition: 'NOT_INSTALLED',
    setupState: 'NOT_INSTALLED',
    terminalUsable: false,
    needsDownload: false,
    downloadSizeMb: 0,
    imageVersion: '',
    message: '',
    percent: 0,
    downloadPercent: -1,
    entries: 0,
    error: null,
    attentionCondition: null,
    optionalStatus: 'NOT_STARTED',
    optionalError: null,
    activeSessionCount: 0,
    savedSessionCount: 0,
    freeStorageMb: 0,
    serviceBound: false,
    rootfsPath: '',
    homePath: '/home/senzu',
  );

  factory LocalRuntimeState.fromMap(Map<Object?, Object?> m) {
    final machineId = (m['machineId'] as String?) ?? localMachineId;
    final isArch = machineId == localArchMachineId;
    return LocalRuntimeState(
      machineId: machineId,
      distroName: (m['distroName'] as String?) ?? (isArch ? 'Arch Linux ARM' : 'Debian'),
      editionName: (m['editionName'] as String?) ?? (isArch ? 'SenzuTerm Rolling' : 'SenzuTerm Trixie'),
      packageManager: (m['packageManager'] as String?) ?? (isArch ? 'pacman' : 'dpkg'),
      imageSourceUrl: (m['imageSourceUrl'] as String?) ?? '',
      supported: m['supported'] != false,
      embedded: m['embedded'] != false,
      ready: m['ready'] == true,
      running: m['running'] == true,
      failed: m['failed'] == true,
      condition: (m['condition'] as String?) ?? 'NOT_INSTALLED',
      setupState: (m['setupState'] as String?) ?? 'NOT_INSTALLED',
      terminalUsable: m['terminalUsable'] == true,
      needsDownload: m['needsDownload'] == true,
      downloadSizeMb: (m['downloadSizeMb'] as num?)?.toInt() ?? 0,
      imageVersion: (m['imageVersion'] as String?) ?? '',
      message: (m['message'] as String?) ?? '',
      percent: (m['percent'] as num?)?.toInt() ?? 0,
      downloadPercent: (m['downloadPercent'] as num?)?.toInt() ?? -1,
      entries: (m['entries'] as num?)?.toInt() ?? 0,
      error: m['error'] as String?,
      attentionCondition: m['attentionCondition'] as String?,
      optionalStatus: (m['optionalStatus'] as String?) ?? 'NOT_STARTED',
      optionalError: m['optionalError'] as String?,
      activeSessionCount: (m['activeSessionCount'] as num?)?.toInt() ?? 0,
      savedSessionCount: (m['savedSessionCount'] as num?)?.toInt() ?? 0,
      freeStorageMb: (m['freeStorageMb'] as num?)?.toInt() ?? 0,
      serviceBound: m['serviceBound'] == true,
      rootfsPath: (m['rootfsPath'] as String?) ?? '',
      homePath: (m['homePath'] as String?) ?? '/home/senzu',
    );
  }

  final String machineId;
  final String distroName;
  final String editionName;
  final String packageManager;
  final String imageSourceUrl;
  final bool supported;
  final bool embedded;
  final bool ready;
  final bool running;
  final bool failed;
  final String condition;
  final String setupState;
  final bool terminalUsable;
  final bool needsDownload;
  final int downloadSizeMb;
  final String imageVersion;
  final String message;
  final int percent;
  final int downloadPercent;
  final int entries;
  final String? error;
  final String? attentionCondition;
  final String optionalStatus;
  final String? optionalError;
  final int activeSessionCount;
  final int savedSessionCount;
  final int freeStorageMb;
  final bool serviceBound;
  final String rootfsPath;
  final String homePath;

  bool get isArch => machineId == localArchMachineId;
  String get title => isArch ? 'Arch Linux (Local)' : 'Debian 13 (Local)';
  String get shortName => isArch ? 'Arch Linux' : 'Debian 13';
  String get archLabel => isArch ? 'Arch Linux ARM64' : 'Debian 13 ARM64';
  bool get isDownloading => running && downloadPercent >= 0;
  bool get needsAttention => attentionCondition != null || condition == 'INSTALLED_DAMAGED';
}

/// Bridges Flutter to Android's `LocalRuntimeController` over
/// `dev.senzu.term/runtime` ([MethodChannel]) and `dev.senzu.term/events`
/// ([EventChannel]).
class LocalRuntimeService extends ChangeNotifier {
  LocalRuntimeService({this.machineId = localMachineId, MethodChannel? methodChannel, EventChannel? eventChannel})
    : _methods = methodChannel ?? const MethodChannel(runtimeChannelName),
      _eventsChannel = eventChannel ?? const EventChannel(eventsChannelName),
      _state = LocalRuntimeState(
        machineId: machineId,
        distroName: machineId == localArchMachineId ? 'Arch Linux ARM' : 'Debian',
        editionName: machineId == localArchMachineId ? 'SenzuTerm Rolling' : 'SenzuTerm Trixie',
        packageManager: machineId == localArchMachineId ? 'pacman' : 'dpkg',
        imageSourceUrl: '',
        supported: true,
        embedded: machineId != localArchMachineId,
        ready: false,
        running: false,
        failed: false,
        condition: 'NOT_INSTALLED',
        setupState: 'NOT_INSTALLED',
        terminalUsable: false,
        needsDownload: machineId == localArchMachineId,
        downloadSizeMb: 0,
        imageVersion: '',
        message: '',
        percent: 0,
        downloadPercent: -1,
        entries: 0,
        error: null,
        attentionCondition: null,
        optionalStatus: 'NOT_STARTED',
        optionalError: null,
        activeSessionCount: 0,
        savedSessionCount: 0,
        freeStorageMb: 0,
        serviceBound: false,
        rootfsPath: '',
        homePath: '/home/senzu',
      );

  static const runtimeChannelName = 'dev.senzu.term/runtime';
  static const eventsChannelName = 'dev.senzu.term/events';

  final String machineId;
  final MethodChannel _methods;
  final EventChannel _eventsChannel;

  final _eventsController = StreamController<Map<String, dynamic>>.broadcast();
  StreamSubscription<Object?>? _eventSub;
  LocalRuntimeState _state;
  bool _started = false;
  bool _disposed = false;
  int _nextExecId = 1;

  LocalRuntimeState get state => _state;
  Stream<Map<String, dynamic>> get events => _eventsController.stream;

  void _ensureEventStream() {
    if (_disposed || _started) return;
    _started = true;
    _eventSub = _eventsChannel.receiveBroadcastStream().listen(
      _onRawEvent,
      onError: (Object err) {
        debugPrint('senzu-local: event channel error: $err');
      },
    );
  }

  /// Attaches the EventChannel listener, reads initial runtime status, and
  /// optionally starts first-run extraction when needed.
  Future<void> start({bool autoInitialize = true}) async {
    if (_disposed) return;
    _ensureEventStream();
    try {
      final current = await refreshState();
      if (autoInitialize &&
          current.supported &&
          !current.ready &&
          !current.running &&
          !current.needsDownload &&
          !current.needsAttention) {
        await initializeRuntime();
      }
    } on PlatformException catch (e) {
      debugPrint('senzu-local: runtime start error: ${e.message}');
    } on MissingPluginException {
      // Non-Android / unit tests without platform channel registration.
    }
  }

  void _onRawEvent(Object? raw) {
    if (_disposed || raw is! Map) return;
    final event = _deepStringMap(raw);
    final eventMachineId = event['machineId'] as String?;
    if (eventMachineId != null && eventMachineId != machineId) return;
    if (eventMachineId == null && machineId != localMachineId) return;
    final type = event['event'] as String?;
    if (type == 'runtime.state') {
      final runtime = event['runtime'];
      if (runtime is Map) {
        _setState(LocalRuntimeState.fromMap(runtime));
      }
    }
    if (!_eventsController.isClosed) {
      _eventsController.add(event);
    }
  }

  void _setState(LocalRuntimeState next) {
    _state = next;
    if (!_disposed) notifyListeners();
  }

  Future<LocalRuntimeState> refreshState() async {
    final map = await invoke('getRuntimeState');
    final next = LocalRuntimeState.fromMap(map);
    _setState(next);
    return next;
  }

  Future<LocalRuntimeState> initializeRuntime() async {
    final map = await invoke('initializeRuntime');
    final next = LocalRuntimeState.fromMap(map);
    _setState(next);
    return next;
  }

  Future<LocalRuntimeState> ensureRuntimeReady() async {
    final map = await invoke('ensureRuntimeReady');
    final next = LocalRuntimeState.fromMap(map);
    _setState(next);
    return next;
  }

  Future<LocalRuntimeState> retryOptionalSetup() async {
    final map = await invoke('retryOptionalSetup');
    final next = LocalRuntimeState.fromMap(map);
    _setState(next);
    return next;
  }

  Future<LocalRuntimeState> requestReset() async {
    final map = await invoke('requestReset');
    final next = LocalRuntimeState.fromMap(map);
    _setState(next);
    return next;
  }

  Future<LocalRuntimeState> cancelReset() async {
    final map = await invoke('cancelReset');
    final next = LocalRuntimeState.fromMap(map);
    _setState(next);
    return next;
  }

  Future<LocalRuntimeState> shutdownRuntime() async {
    final map = await invoke('shutdownRuntime');
    final next = LocalRuntimeState.fromMap(map);
    _setState(next);
    return next;
  }

  Future<void> setBackground(bool background) async {
    if (_disposed) return;
    try {
      await _methods.invokeMethod<void>('setAppBackground', {
        'background': background,
        if (machineId != localMachineId) 'machineId': machineId,
      });
    } on MissingPluginException {
      // Non-Android / unit tests without platform channel registration.
    } on PlatformException {
      // Ignore transient lifecycle failures.
    }
  }

  Future<Map<String, dynamic>> restoreSavedSessions() async {
    final res = await invoke('restoreSavedSessions');
    try {
      await refreshState();
    } on Object {
      // State refresh is best-effort after restore.
    }
    return res;
  }

  Future<({String workspaceId, String tabId, String rootPaneId, String? cwd})> createShellSession({
    String? workspaceId,
    String? tabId,
    String? label,
    String? cwd,
    int? cols,
    int? rows,
  }) async {
    final r = await invoke('createSession', {
      'workspace_id': ?workspaceId,
      'tab_id': ?tabId,
      'label': ?label,
      'cwd': ?cwd,
      'cols': ?cols,
      'rows': ?rows,
    });
    final ws = r['workspace'] as Map<String, dynamic>?;
    final tab = r['tab'] as Map<String, dynamic>?;
    final pane = r['root_pane'] as Map<String, dynamic>?;
    final wsId = ws?['workspace_id'] as String?;
    final tId = tab?['tab_id'] as String?;
    final pId = pane?['pane_id'] as String?;
    if (wsId == null || tId == null || pId == null) {
      throw const HerdrTransportException('Unexpected response from local runtime');
    }
    return (workspaceId: wsId, tabId: tId, rootPaneId: pId, cwd: pane?['cwd'] as String?);
  }

  Future<void> resizePane(String paneId, int cols, int rows) async {
    await invoke('resizePane', {'pane_id': paneId, 'cols': cols, 'rows': rows});
  }

  Future<Map<String, dynamic>> splitPane({required String targetPaneId, String? workspaceId, String? cwd}) =>
      invoke('splitPane', {'target_pane_id': targetPaneId, 'workspace_id': ?workspaceId, 'cwd': ?cwd});

  Future<Map<String, dynamic>> getPaneProcessInfo(String paneId) => invoke('getPaneProcessInfo', {'pane_id': paneId});

  Future<Map<String, dynamic>> setWorkspaceWorktree(String workspaceId, Map<String, Object?>? worktree) =>
      invoke('setWorkspaceWorktree', {'workspace_id': workspaceId, 'worktree': worktree});

  Future<Map<String, dynamic>> portsList({List<int> extraPorts = const [], Map<int, String> portLabels = const {}}) {
    if (extraPorts.isEmpty && portLabels.isEmpty) {
      return invoke('portsList');
    }
    return invoke('portsList', {
      'extra_ports': extraPorts,
      'port_labels': {for (final entry in portLabels.entries) '${entry.key}': entry.value},
    });
  }

  Future<Map<String, dynamic>> portsProbe(String host, int port) => invoke('portsProbe', {'host': host, 'port': port});

  Future<Map<String, dynamic>> madeVerify(List<Map<String, Object?>> items) => invoke('madeVerify', {'items': items});

  Future<Map<String, dynamic>> fsThumb(
    String path, {
    int maxPx = 256,
    int quality = 70,
    int? expectedSize,
    int? expectedMtimeMs,
  }) => invokeFs<Map<Object?, Object?>>('fsThumb', {
    'path': path,
    'max_px': maxPx,
    'quality': quality,
    'expected_size': ?expectedSize,
    'expected_mtime_ms': ?expectedMtimeMs,
  }).then(_deepStringMap);

  Future<Map<String, dynamic>> fsSearch(Map<String, Object?> args) =>
      invokeFs<Map<Object?, Object?>>('fsSearch', args).then(_deepStringMap);

  Future<void> sendMouseWheel(String paneId, {required int col, required int row, required int deltaLines}) async {
    await invoke('sendMouseWheel', {'pane_id': paneId, 'col': col, 'row': row, 'delta_lines': deltaLines});
  }

  /// Starts a non-PTY [command] inside the local Debian 13 PRoot runtime and
  /// returns a streaming [ExecChannel] over the platform channels.
  Future<ExecChannel> openExec(String command) async {
    if (_disposed) {
      throw const HerdrTransportException('Local runtime service is disposed');
    }
    _ensureEventStream();
    final execId = 'exec-${_nextExecId++}';
    final channel = LocalExecChannel._(
      execId,
      events,
      (bytes) => invoke('execWrite', {'exec_id': execId, 'bytes': bytes}),
      () => invoke('execCloseInput', {'exec_id': execId}),
      () => invoke('execClose', {'exec_id': execId}),
    );
    try {
      await invoke('execOpen', {'exec_id': execId, 'command': command});
    } on Object {
      await channel._abortBeforeStart();
      rethrow;
    }
    return channel;
  }

  Map<String, Object?> _withMachineId(Map<String, Object?> args) {
    if (machineId == localMachineId || args.containsKey('machineId') || args.containsKey('machine_id')) {
      return args;
    }
    return {...args, 'machineId': machineId};
  }

  Future<Map<String, dynamic>> invoke(String method, [Map<String, Object?> args = const {}]) async {
    try {
      final res = await _methods.invokeMethod<Object?>(method, _withMachineId(args));
      if (res == null) return const {};
      if (res is Map) return _deepStringMap(res);
      return {'value': res};
    } on PlatformException catch (e) {
      throw _mapPlatformError(e);
    } on MissingPluginException {
      throw const HerdrTransportException('Local Linux runtime is not available on this platform', fatal: true);
    }
  }

  Future<T> invokeFs<T>(String method, [Map<String, Object?> args = const {}]) async {
    try {
      final res = await _methods.invokeMethod<T>(method, _withMachineId(args));
      return res as T;
    } on PlatformException catch (e) {
      throw _mapFsError(method, args['path'] as String?, e);
    } on MissingPluginException {
      throw RemoteFileException(RemoteFileErrorKind.unsupported, 'Local files are unavailable.');
    }
  }

  static Exception _mapPlatformError(PlatformException e) {
    final code = e.code;
    final msg = e.message ?? 'Local runtime error';
    switch (code) {
      case 'pane_not_found':
      case 'tab_not_found':
      case 'workspace_not_found':
      case 'invalid_request':
      case 'runtime_not_ready':
      case 'create_session_failed':
      case 'write_failed':
      case 'unavailable':
      case 'bad_request':
      case 'too_large':
      case 'agent_not_found':
      case 'agent_blocked':
      case 'agent_not_ready':
        return HerdrApiException(code, msg);
      case 'unsupported_device':
        return HerdrTransportException(msg, fatal: true);
      default:
        return HerdrTransportException(msg, fatal: false);
    }
  }

  static RemoteFileException _mapFsError(String method, String? path, PlatformException e) {
    final kind = switch (e.code) {
      'not_found' => RemoteFileErrorKind.notFound,
      'permission' => RemoteFileErrorKind.permission,
      'not_a_file' => RemoteFileErrorKind.notAFile,
      'not_a_directory' => RemoteFileErrorKind.notADirectory,
      'too_large' => RemoteFileErrorKind.tooLarge,
      _ => RemoteFileErrorKind.failed,
    };
    return RemoteFileException(kind, e.message ?? 'Filesystem operation $method failed', path: path);
  }

  static Map<String, dynamic> _deepStringMap(Map<Object?, Object?> raw) {
    final out = <String, dynamic>{};
    for (final entry in raw.entries) {
      final k = entry.key;
      if (k is! String) continue;
      out[k] = _deepConvert(entry.value);
    }
    return out;
  }

  static Object? _deepConvert(Object? v) {
    if (v is Uint8List) return v;
    if (v is Map) return _deepStringMap(v);
    if (v is List) return [for (final item in v) _deepConvert(item)];
    return v;
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_eventSub?.cancel());
    unawaited(_eventsController.close());
    super.dispose();
  }
}

/// Coordinates all on-device local Linux PRoot runtimes (Debian 13 + Arch
/// Linux ARM64) as one listenable collection for the app and UI.
class LocalRuntimes extends ChangeNotifier {
  LocalRuntimes({required this.debian, this.arch}) {
    debian.addListener(notifyListeners);
    arch?.addListener(notifyListeners);
  }

  final LocalRuntimeService debian;
  final LocalRuntimeService? arch;

  List<LocalRuntimeService> get all => [debian, ?arch];

  LocalRuntimeService? forMachine(String machineId) {
    if (machineId == debian.machineId) return debian;
    if (arch case final a? when a.machineId == machineId) return a;
    return null;
  }

  Future<void> setBackground(bool background) async {
    await Future.wait([debian.setBackground(background), if (arch case final a?) a.setBackground(background)]);
  }

  @override
  void dispose() {
    debian
      ..removeListener(notifyListeners)
      ..dispose();
    arch
      ?..removeListener(notifyListeners)
      ..dispose();
    super.dispose();
  }
}

/// [ExecChannel] backed by Android's persistent PRoot exec supervisor via
/// [LocalRuntimeService].
class LocalExecChannel implements ExecChannel {
  LocalExecChannel._(
    this._execId,
    Stream<Map<String, dynamic>> events,
    this._writeBytes,
    this._closeInputFn,
    this._closeExecFn,
  ) {
    _sub = events.listen(_onEvent, onError: (_) => _finish(null), onDone: () => _finish(null));
  }

  static const tailBytes = 2048;

  final String _execId;
  final Future<void> Function(Uint8List bytes) _writeBytes;
  final Future<void> Function() _closeInputFn;
  final Future<void> Function() _closeExecFn;

  final _stdout = StreamController<Uint8List>();
  final _stderr = BytesBuilder(copy: false);
  final _exitCompleter = Completer<int?>();
  late final StreamSubscription<Map<String, dynamic>> _sub;

  Future<void> _sendQueue = Future<void>.value();
  Future<void>? _inputClosing;
  Future<void>? _closing;
  bool _closed = false;
  bool _ended = false;

  @override
  late final Stream<String> lines = splitLines(_stdout.stream);

  void _onEvent(Map<String, dynamic> event) {
    if (event['exec_id'] != _execId) return;
    switch (event['event']) {
      case 'exec.stdout':
        final bytes = _asBytes(event['bytes']);
        if (bytes != null && bytes.isNotEmpty && !_stdout.isClosed) {
          _stdout.add(bytes);
        }
      case 'exec.stderr':
        final bytes = _asBytes(event['bytes']);
        if (bytes != null && bytes.isNotEmpty) {
          _appendStderr(bytes);
        }
      case 'exec.exit':
        final rawCode = event['exit_code'];
        final code = rawCode is num ? rawCode.toInt() : null;
        _finish(code);
    }
  }

  static Uint8List? _asBytes(Object? raw) => switch (raw) {
    final Uint8List b => b,
    final List<int> list => Uint8List.fromList(list),
    final List<Object?> list => Uint8List.fromList([for (final x in list) (x as num).toInt()]),
    _ => null,
  };

  void _appendStderr(Uint8List chunk) {
    _stderr.add(chunk);
    if (_stderr.length > tailBytes * 2) {
      final all = _stderr.takeBytes();
      _stderr.add(Uint8List.sublistView(all, all.length - tailBytes));
    }
  }

  void _finish(int? code) {
    if (_ended) return;
    _ended = true;
    unawaited(_sub.cancel());
    if (!_stdout.isClosed) {
      unawaited(_stdout.close());
    }
    if (!_exitCompleter.isCompleted) {
      _exitCompleter.complete(code);
    }
  }

  Future<void> _abortBeforeStart() async {
    _closed = true;
    _finish(null);
  }

  @override
  void send(String line) {
    if (_closed || _inputClosing != null) throw StateError('exec channel closed');
    if (_ended) return;
    final bytes = Uint8List.fromList(utf8.encode('$line\n'));
    _sendQueue = _sendQueue.then((_) async {
      if (_closed || _ended) return;
      try {
        await _writeBytes(bytes);
      } on Object {
        // Channel ended concurrently.
      }
    });
  }

  @override
  Future<void> closeInput() => _inputClosing ??= _endInput();

  Future<void> _endInput() async {
    if (_ended) return;
    _sendQueue = _sendQueue.then((_) async {
      if (_ended) return;
      try {
        await _closeInputFn();
      } on Object {
        // Channel already gone.
      }
    });
    await _sendQueue.timeout(const Duration(seconds: 10), onTimeout: () {});
  }

  @override
  Future<int?> get exitCode => _exitCompleter.future;

  @override
  String get stderrTail {
    final all = _stderr.toBytes();
    final tail = all.length > tailBytes ? Uint8List.sublistView(all, all.length - tailBytes) : all;
    return utf8.decode(tail, allowMalformed: true).trim();
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    try {
      await (_inputClosing ??= _endInput()).timeout(const Duration(seconds: 2));
    } on Object {
      // Ignore timeout/error during close.
    }
    try {
      await _closeExecFn().timeout(const Duration(seconds: 2));
    } on Object {
      // Channel or runtime already closed.
    }
    _finish(null);
  }
}
