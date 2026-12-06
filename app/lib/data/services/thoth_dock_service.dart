import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum DockEngineStatus {
  absent,
  stopped,
  starting,
  running,
  unavailable;

  static DockEngineStatus fromWire(String? raw) => switch ((raw ?? '').toUpperCase()) {
    'STOPPED' => DockEngineStatus.stopped,
    'STARTING' => DockEngineStatus.starting,
    'RUNNING' => DockEngineStatus.running,
    'UNAVAILABLE' => DockEngineStatus.unavailable,
    _ => DockEngineStatus.absent,
  };

  String get label => switch (this) {
    DockEngineStatus.absent => 'Not bundled',
    DockEngineStatus.stopped => 'Stopped',
    DockEngineStatus.starting => 'Starting…',
    DockEngineStatus.running => 'Running',
    DockEngineStatus.unavailable => 'Unavailable',
  };
}

class DockException implements Exception {
  const DockException(this.code, this.message, {this.details});

  final String code;
  final String message;
  final Object? details;

  bool get isConflict => code == 'conflict';
  bool get isNotFound => code == 'not_found';
  bool get isTimeout => code == 'timeout';
  bool get isAlreadyInProgress => code == 'already_in_progress';
  bool get isUnsupported => code == 'unsupported';

  @override
  String toString() => message;
}

enum DockResourceKind { container, image, volume, network }

enum DockDeletionPhase { deleting, reconciling, unknown }

@immutable
class DockDeletionState {
  const DockDeletionState({
    required this.kind,
    required this.target,
    required this.phase,
    required this.message,
  });

  final DockResourceKind kind;
  final String target;
  final DockDeletionPhase phase;
  final String message;

  bool get isInFlight =>
      phase == DockDeletionPhase.deleting ||
      phase == DockDeletionPhase.reconciling;
}

enum DockDeleteOutcome { deleted, untagged, unknown }

@immutable
class DockDeleteResult {
  const DockDeleteResult({
    required this.outcome,
    required this.message,
    this.untagged = const [],
    this.deleted = const [],
  });

  final DockDeleteOutcome outcome;
  final String message;
  final List<String> untagged;
  final List<String> deleted;

  bool get isConfirmedDeleted => outcome == DockDeleteOutcome.deleted;
  bool get isUntaggedOnly => outcome == DockDeleteOutcome.untagged;
  bool get isUnknown => outcome == DockDeleteOutcome.unknown;
}

@immutable
class DockImageConflictAnalysis {
  const DockImageConflictAnalysis({
    required this.canOfferForce,
    required this.blockedByRunning,
    required this.runningContainers,
    required this.stoppedContainers,
    required this.reason,
  });

  final bool canOfferForce;
  final bool blockedByRunning;
  final List<DockContainer> runningContainers;
  final List<DockContainer> stoppedContainers;
  final String reason;
}

@immutable
class DockProcessGuard {
  const DockProcessGuard({
    required this.level,
    this.count,
    this.cap,
    this.pendingContainers = 0,
    this.message = '',
    this.unknownReason = '',
  });

  factory DockProcessGuard.fromMap(Map<Object?, Object?> raw) {
    final guard = raw['guard'] is Map ? raw['guard'] as Map<Object?, Object?> : raw;
    return DockProcessGuard(
      level: (guard['level'] as String?) ?? 'unknown',
      count: (guard['count'] as num?)?.toInt(),
      cap: (guard['cap'] as num?)?.toInt(),
      pendingContainers: (guard['pendingContainers'] as num?)?.toInt() ?? 0,
      message: (guard['message'] as String?) ?? '',
      unknownReason: (guard['unknownReason'] as String?) ?? '',
    );
  }

  final String level;
  final int? count;
  final int? cap;
  final int pendingContainers;
  final String message;
  final String unknownReason;

  bool get isWarning =>
      level != 'ok' && level != 'unknown' && level != 'normal' && message.isNotEmpty;
}

@immutable
class DockStatusSnapshot {
  const DockStatusSnapshot({
    required this.bundled,
    required this.status,
    required this.socketPath,
    required this.rootfsReady,
    this.version = '',
    this.apiVersion = '',
    this.os = '',
    this.arch = '',
    this.guard,
  });

  static const initial = DockStatusSnapshot(
    bundled: false,
    status: DockEngineStatus.absent,
    socketPath: '',
    rootfsReady: false,
  );

  factory DockStatusSnapshot.fromMap(Map<Object?, Object?> raw) {
    final ver = raw['version'] is Map ? raw['version'] as Map<Object?, Object?> : const <Object?, Object?>{};
    final guardRaw = raw['processGuard'] is Map ? raw['processGuard'] as Map<Object?, Object?> : null;
    return DockStatusSnapshot(
      bundled: raw['bundled'] == true,
      status: DockEngineStatus.fromWire(raw['status'] as String?),
      socketPath: (raw['socketPath'] as String?) ?? '',
      rootfsReady: raw['rootfsReady'] == true,
      version: (ver['Version'] as String?) ?? '',
      apiVersion: (ver['ApiVersion'] as String?) ?? '',
      os: (ver['Os'] as String?) ?? '',
      arch: (ver['Arch'] as String?) ?? '',
      guard: guardRaw == null ? null : DockProcessGuard.fromMap(guardRaw),
    );
  }

  final bool bundled;
  final DockEngineStatus status;
  final String socketPath;
  final bool rootfsReady;
  final String version;
  final String apiVersion;
  final String os;
  final String arch;
  final DockProcessGuard? guard;

  bool get isRunning => status == DockEngineStatus.running;
  bool get isStarting => status == DockEngineStatus.starting;

  DockStatusSnapshot copyWith({
    bool? bundled,
    DockEngineStatus? status,
    String? socketPath,
    bool? rootfsReady,
    String? version,
    String? apiVersion,
    String? os,
    String? arch,
    DockProcessGuard? guard,
  }) => DockStatusSnapshot(
    bundled: bundled ?? this.bundled,
    status: status ?? this.status,
    socketPath: socketPath ?? this.socketPath,
    rootfsReady: rootfsReady ?? this.rootfsReady,
    version: version ?? this.version,
    apiVersion: apiVersion ?? this.apiVersion,
    os: os ?? this.os,
    arch: arch ?? this.arch,
    guard: guard ?? this.guard,
  );
}

@immutable
class DockImage {
  const DockImage({
    required this.id,
    required this.repoTags,
    required this.sizeBytes,
    required this.created,
  });

  factory DockImage.fromMap(Map<Object?, Object?> raw) {
    final tagsRaw = raw['RepoTags'] as List<Object?>? ?? const [];
    final tags = [
      for (final t in tagsRaw)
        if (t is String && t.isNotEmpty && t != '<none>:<none>') t,
    ];
    return DockImage(
      id: (raw['Id'] as String?) ?? '',
      repoTags: tags,
      sizeBytes: (raw['Size'] as num?)?.toInt() ?? 0,
      created: (raw['Created'] as num?)?.toInt() ?? 0,
    );
  }

  final String id;
  final List<String> repoTags;
  final int sizeBytes;
  final int created;

  String get shortId {
    final raw = id.startsWith('sha256:') ? id.substring(7) : id;
    return raw.length > 12 ? raw.substring(0, 12) : raw;
  }

  String get primaryTag => repoTags.isNotEmpty ? repoTags.first : shortId;
}

@immutable
class DockPullProgress {
  const DockPullProgress({
    required this.reference,
    required this.status,
    this.layerId,
    this.current = 0,
    this.total = 0,
    this.done = false,
    this.error,
  });

  factory DockPullProgress.fromMap(Map<Object?, Object?> raw) => DockPullProgress(
    reference: (raw['reference'] as String?) ?? '',
    status: (raw['status'] as String?) ?? '',
    layerId: raw['layerId'] as String?,
    current: (raw['current'] as num?)?.toInt() ?? 0,
    total: (raw['total'] as num?)?.toInt() ?? 0,
    done: raw['done'] == true,
  );

  final String reference;
  final String status;
  final String? layerId;
  final int current;
  final int total;
  final bool done;
  final String? error;

  double? get fraction {
    if (done) return 1.0;
    if (total <= 0) return null;
    return (current / total).clamp(0.0, 1.0);
  }
}

@immutable
class DockPort {
  const DockPort({
    required this.ip,
    required this.privatePort,
    required this.publicPort,
    required this.type,
  });

  factory DockPort.fromMap(Map<Object?, Object?> raw) => DockPort(
    ip: (raw['IP'] as String?) ?? '',
    privatePort: (raw['PrivatePort'] as num?)?.toInt() ?? 0,
    publicPort: (raw['PublicPort'] as num?)?.toInt() ?? 0,
    type: (raw['Type'] as String?) ?? 'tcp',
  );

  final String ip;
  final int privatePort;
  final int publicPort;
  final String type;

  String get label {
    if (publicPort > 0) {
      final host = ip.isEmpty ? '' : '$ip:';
      return '$host$publicPort→$privatePort/$type';
    }
    return '$privatePort/$type';
  }
}

@immutable
class DockMount {
  const DockMount({
    required this.type,
    required this.name,
    required this.source,
    required this.destination,
    required this.rw,
  });

  factory DockMount.fromMap(Map<Object?, Object?> raw) => DockMount(
    type: (raw['Type'] as String?) ?? '',
    name: (raw['Name'] as String?) ?? '',
    source: (raw['Source'] as String?) ?? '',
    destination: (raw['Destination'] as String?) ?? '',
    rw: raw['RW'] != false,
  );

  final String type;
  final String name;
  final String source;
  final String destination;
  final bool rw;

  String get displaySource => name.isNotEmpty ? name : source;
}

@immutable
class DockContainer {
  const DockContainer({
    required this.id,
    required this.name,
    required this.image,
    this.imageId = '',
    required this.command,
    required this.state,
    required this.statusText,
    required this.created,
    required this.networkMode,
    required this.ports,
    required this.mounts,
  });

  factory DockContainer.fromMap(Map<Object?, Object?> raw) {
    final names = raw['Names'] as List<Object?>? ?? const [];
    final firstName = names.isNotEmpty && names.first is String ? (names.first as String) : '';
    final cleanName = firstName.startsWith('/') ? firstName.substring(1) : firstName;
    final id = (raw['Id'] as String?) ?? '';
    final hostConfig = raw['HostConfig'] is Map ? raw['HostConfig'] as Map<Object?, Object?> : const {};
    final portsRaw = raw['Ports'] as List<Object?>? ?? const [];
    final mountsRaw = raw['Mounts'] as List<Object?>? ?? const [];
    return DockContainer(
      id: id,
      name: cleanName.isNotEmpty ? cleanName : (id.length > 12 ? id.substring(0, 12) : id),
      image: (raw['Image'] as String?) ?? '',
      imageId: (raw['ImageID'] as String?) ?? '',
      command: (raw['Command'] as String?) ?? '',
      state: ((raw['State'] as String?) ?? 'created').toLowerCase(),
      statusText: (raw['Status'] as String?) ?? '',
      created: (raw['Created'] as num?)?.toInt() ?? 0,
      networkMode: (hostConfig['NetworkMode'] as String?) ?? '',
      ports: [
        for (final p in portsRaw)
          if (p is Map) DockPort.fromMap(p),
      ],
      mounts: [
        for (final m in mountsRaw)
          if (m is Map) DockMount.fromMap(m),
      ],
    );
  }

  final String id;
  final String name;
  final String image;
  final String imageId;
  final String command;
  final String state;
  final String statusText;
  final int created;
  final String networkMode;
  final List<DockPort> ports;
  final List<DockMount> mounts;

  String get shortId => id.length > 12 ? id.substring(0, 12) : id;
  bool get isRunning => state == 'running';
  bool get isStarting => state == 'starting';
  bool get isRestarting => state == 'restarting';
  bool get isPaused => state == 'paused';
  bool get isRemoving => state == 'removing';
  bool get isStopped =>
      state == 'exited' || state == 'created' || state == 'dead' || state == 'failed';
  bool get isActive => isRunning || isStarting || isRestarting;
}

@immutable
class DockContainerDetail {
  const DockContainerDetail({
    required this.id,
    required this.name,
    required this.image,
    required this.stateStatus,
    required this.running,
    required this.restarting,
    required this.pid,
    required this.exitCode,
    required this.error,
    required this.startedAt,
    required this.finishedAt,
    required this.tty,
    required this.openStdin,
    required this.workingDir,
    required this.user,
    required this.hostname,
    required this.cmd,
    required this.entrypoint,
    required this.env,
    required this.networkMode,
    required this.restartPolicy,
    required this.autoRemove,
    required this.binds,
    required this.mounts,
    required this.portBindings,
  });

  factory DockContainerDetail.fromMap(Map<Object?, Object?> raw) {
    final rawName = (raw['Name'] as String?) ?? '';
    final name = rawName.startsWith('/') ? rawName.substring(1) : rawName;
    final state = raw['State'] is Map ? raw['State'] as Map<Object?, Object?> : const <Object?, Object?>{};
    final config = raw['Config'] is Map ? raw['Config'] as Map<Object?, Object?> : const <Object?, Object?>{};
    final hostConfig =
        raw['HostConfig'] is Map ? raw['HostConfig'] as Map<Object?, Object?> : const <Object?, Object?>{};
    final restart = hostConfig['RestartPolicy'] is Map
        ? hostConfig['RestartPolicy'] as Map<Object?, Object?>
        : const <Object?, Object?>{};
    final netSettings = raw['NetworkSettings'] is Map
        ? raw['NetworkSettings'] as Map<Object?, Object?>
        : const <Object?, Object?>{};
    final rawPorts = netSettings['Ports'] is Map
        ? netSettings['Ports'] as Map<Object?, Object?>
        : const <Object?, Object?>{};
    final portLabels = <String>[];
    for (final entry in rawPorts.entries) {
      final cPort = entry.key as String?;
      if (cPort == null) continue;
      final bindings = entry.value as List<Object?>?;
      if (bindings == null || bindings.isEmpty) {
        portLabels.add(cPort);
      } else {
        for (final b in bindings) {
          if (b is Map) {
            final ip = (b['HostIp'] as String?) ?? '';
            final hp = (b['HostPort'] as String?) ?? '';
            final prefix = ip.isEmpty ? '' : '$ip:';
            portLabels.add(hp.isNotEmpty ? '$prefix$hp→$cPort' : cPort);
          }
        }
      }
    }
    return DockContainerDetail(
      id: (raw['Id'] as String?) ?? '',
      name: name,
      image: (config['Image'] as String?) ?? '',
      stateStatus: ((state['Status'] as String?) ?? 'created').toLowerCase(),
      running: state['Running'] == true,
      restarting: state['Restarting'] == true,
      pid: (state['Pid'] as num?)?.toInt() ?? 0,
      exitCode: (state['ExitCode'] as num?)?.toInt() ?? 0,
      error: (state['Error'] as String?) ?? '',
      startedAt: (state['StartedAt'] as String?) ?? '',
      finishedAt: (state['FinishedAt'] as String?) ?? '',
      tty: config['Tty'] == true,
      openStdin: config['OpenStdin'] == true,
      workingDir: (config['WorkingDir'] as String?) ?? '',
      user: (config['User'] as String?) ?? '',
      hostname: (config['Hostname'] as String?) ?? '',
      cmd: _stringList(config['Cmd']),
      entrypoint: _stringList(config['Entrypoint']),
      env: _stringList(config['Env']),
      networkMode: (hostConfig['NetworkMode'] as String?) ?? '',
      restartPolicy: (restart['Name'] as String?) ?? '',
      autoRemove: hostConfig['AutoRemove'] == true,
      binds: _stringList(hostConfig['Binds']),
      mounts: [
        for (final m in (raw['Mounts'] as List<Object?>? ?? const []))
          if (m is Map) DockMount.fromMap(m),
      ],
      portBindings: portLabels,
    );
  }

  final String id;
  final String name;
  final String image;
  final String stateStatus;
  final bool running;
  final bool restarting;
  final int pid;
  final int exitCode;
  final String error;
  final String startedAt;
  final String finishedAt;
  final bool tty;
  final bool openStdin;
  final String workingDir;
  final String user;
  final String hostname;
  final List<String> cmd;
  final List<String> entrypoint;
  final List<String> env;
  final String networkMode;
  final String restartPolicy;
  final bool autoRemove;
  final List<String> binds;
  final List<DockMount> mounts;
  final List<String> portBindings;

  String get shortId => id.length > 12 ? id.substring(0, 12) : id;
  bool get isRestarting => restarting || stateStatus == 'restarting';
  bool get isPaused => stateStatus == 'paused';
  bool get isRemoving => stateStatus == 'removing';
  bool get isStarting => stateStatus == 'starting';
  bool get isStopped =>
      !isRestarting &&
      !isPaused &&
      !isRemoving &&
      (stateStatus == 'exited' || stateStatus == 'created' || stateStatus == 'dead' || stateStatus == 'failed');
  bool get isActive => running || isRestarting || isStarting;

  static List<String> _stringList(Object? raw) {
    if (raw is! List) return const [];
    return [for (final v in raw) if (v is String) v];
  }
}

@immutable
class DockExecResult {
  const DockExecResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.truncated,
  });

  factory DockExecResult.fromMap(Map<Object?, Object?> raw) => DockExecResult(
    exitCode: (raw['exitCode'] as num?)?.toInt(),
    stdout: (raw['stdout'] as String?) ?? '',
    stderr: (raw['stderr'] as String?) ?? '',
    truncated: raw['truncated'] == true,
  );

  final int? exitCode;
  final String stdout;
  final String stderr;
  final bool truncated;
}

@immutable
class DockVolume {
  const DockVolume({
    required this.name,
    required this.driver,
    required this.mountpoint,
    required this.createdAt,
    required this.scope,
  });

  factory DockVolume.fromMap(Map<Object?, Object?> raw) => DockVolume(
    name: (raw['Name'] as String?) ?? '',
    driver: (raw['Driver'] as String?) ?? 'local',
    mountpoint: (raw['Mountpoint'] as String?) ?? '',
    createdAt: (raw['CreatedAt'] as String?) ?? '',
    scope: (raw['Scope'] as String?) ?? 'local',
  );

  final String name;
  final String driver;
  final String mountpoint;
  final String createdAt;
  final String scope;
}

@immutable
class DockNetwork {
  const DockNetwork({
    required this.id,
    required this.name,
    required this.driver,
    required this.scope,
    required this.kind,
    required this.builtin,
    required this.summary,
    required this.subnet,
    required this.attached,
  });

  factory DockNetwork.fromMap(Map<Object?, Object?> raw) {
    final td = raw['ThothDock'] is Map ? raw['ThothDock'] as Map<Object?, Object?> : const <Object?, Object?>{};
    return DockNetwork(
      id: (raw['Id'] as String?) ?? '',
      name: (raw['Name'] as String?) ?? '',
      driver: (raw['Driver'] as String?) ?? '',
      scope: (raw['Scope'] as String?) ?? '',
      kind: (td['Kind'] as String?) ?? '',
      builtin: td['Builtin'] == true ||
          const {'bridge', 'host', 'none'}.contains((raw['Name'] as String?) ?? ''),
      summary: (td['Summary'] as String?) ?? '',
      subnet: (td['Subnet'] as String?) ?? '',
      attached: (td['Attached'] as num?)?.toInt() ?? 0,
    );
  }

  final String id;
  final String name;
  final String driver;
  final String scope;
  final String kind;
  final bool builtin;
  final String summary;
  final String subnet;
  final int attached;
}

@immutable
class DockCreateContainerRequest {
  const DockCreateContainerRequest({
    required this.image,
    this.name,
    this.cmd = const [],
    this.entrypoint = const [],
    this.env = const [],
    this.workingDir,
    this.user,
    this.hostname,
    this.tty = false,
    this.openStdin = false,
    this.binds = const [],
    this.ports = const [],
    this.networkMode,
    this.restartPolicy,
    this.autoRemove = false,
  });

  final String image;
  final String? name;
  final List<String> cmd;
  final List<String> entrypoint;
  final List<String> env;
  final String? workingDir;
  final String? user;
  final String? hostname;
  final bool tty;
  final bool openStdin;
  final List<String> binds;
  final List<String> ports;
  final String? networkMode;
  final String? restartPolicy;
  final bool autoRemove;

  Map<String, Object?> toArgs() => {
    'image': image,
    'name': ?name,
    if (cmd.isNotEmpty) 'cmd': cmd,
    if (entrypoint.isNotEmpty) 'entrypoint': entrypoint,
    if (env.isNotEmpty) 'env': env,
    'workingDir': ?workingDir,
    'user': ?user,
    'hostname': ?hostname,
    'tty': tty,
    'openStdin': openStdin,
    if (binds.isNotEmpty) 'binds': binds,
    if (ports.isNotEmpty) 'ports': ports,
    'networkMode': ?networkMode,
    'restartPolicy': ?restartPolicy,
    'autoRemove': autoRemove,
  };
}

/// Bridges Flutter to Android's `ThothDockController` over
/// `dev.senzu.term/dock` ([MethodChannel]) and `dev.senzu.term/dock_events`
/// ([EventChannel]).
class ThothDockService extends ChangeNotifier {
  ThothDockService({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
    this.reconcilePollInterval = const Duration(milliseconds: 1200),
    this.reconcileMaxAttempts = 6,
  }) : _methods = methodChannel ?? const MethodChannel(dockChannelName),
       _eventsChannel = eventChannel ?? const EventChannel(dockEventsChannelName);

  static const dockChannelName = 'dev.senzu.term/dock';
  static const dockEventsChannelName = 'dev.senzu.term/dock_events';

  final MethodChannel _methods;
  final EventChannel _eventsChannel;
  final Duration reconcilePollInterval;
  final int reconcileMaxAttempts;

  final _logStreamController = StreamController<({String containerId, String text, String? error})>.broadcast();
  final Map<String, DockDeletionState> _deletionStates = {};
  StreamSubscription<Object?>? _eventSub;
  Timer? _refreshDebounce;

  DockStatusSnapshot _status = DockStatusSnapshot.initial;
  List<DockContainer> _containers = const [];
  List<DockImage> _images = const [];
  List<DockVolume> _volumes = const [];
  List<DockNetwork> _networks = const [];
  DockPullProgress? _pullProgress;
  String? _lastError;
  bool _loading = false;
  bool _started = false;
  bool _disposed = false;

  DockStatusSnapshot get status => _status;
  List<DockContainer> get containers => _containers;
  List<DockImage> get images => _images;
  List<DockVolume> get volumes => _volumes;
  List<DockNetwork> get networks => _networks;
  DockPullProgress? get pullProgress => _pullProgress;
  String? get lastError => _lastError;
  bool get loading => _loading;

  int get runningContainerCount => _containers.where((c) => c.isRunning).length;

  Stream<({String containerId, String text, String? error})> get logChunks => _logStreamController.stream;

  DockDeletionState? deletionStateForContainer(String idOrName) =>
      _deletionStates[_deletionKey(DockResourceKind.container, idOrName)];

  DockDeletionState? deletionStateForImage(DockImage img) =>
      _deletionStates[_deletionKey(DockResourceKind.image, img.id)] ??
      _deletionStates[_deletionKey(DockResourceKind.image, img.primaryTag)];

  DockDeletionState? deletionStateForVolume(String name) =>
      _deletionStates[_deletionKey(DockResourceKind.volume, name)];

  DockDeletionState? deletionStateForNetwork(String idOrName) =>
      _deletionStates[_deletionKey(DockResourceKind.network, idOrName)];

  bool isDeletingContainer(String idOrName) =>
      deletionStateForContainer(idOrName)?.isInFlight == true;

  bool isDeletingImage(DockImage img) =>
      deletionStateForImage(img)?.isInFlight == true;

  bool isDeletingVolume(String name) =>
      deletionStateForVolume(name)?.isInFlight == true;

  bool isDeletingNetwork(String idOrName) =>
      deletionStateForNetwork(idOrName)?.isInFlight == true;

  void clearDeletionState(DockResourceKind kind, String target) {
    final key = _deletionKey(kind, target);
    if (_deletionStates.remove(key) != null) {
      _notify();
    }
  }

  static String _deletionKey(DockResourceKind kind, String target) =>
      '${kind.name}:${target.trim()}';

  List<DockContainer> containersUsingVolume(String volumeName) {
    return [
      for (final c in _containers)
        if (containerMatchesVolume(c, volumeName)) c,
    ];
  }

  static bool containerMatchesVolume(DockContainer c, String volumeName) {
    final target = volumeName.trim();
    if (target.isEmpty) return false;
    return c.mounts.any(
      (m) =>
          (m.type == 'volume' && m.name == target) ||
          m.name == target ||
          m.source.endsWith('/$target/_data'),
    );
  }

  List<DockContainer> containersUsingImage(DockImage img) {
    return [
      for (final c in _containers)
        if (containerMatchesImage(c, img)) c,
    ];
  }

  static bool containerMatchesImage(DockContainer c, DockImage img) {
    if (img.id.isNotEmpty && c.imageId.isNotEmpty && c.imageId == img.id) {
      return true;
    }
    if (c.image == img.id || (img.shortId.isNotEmpty && c.image == img.shortId)) {
      return true;
    }
    for (final tag in img.repoTags) {
      if (c.image == tag) return true;
      if (tag.endsWith(':latest') && c.image == tag.substring(0, tag.length - 7)) {
        return true;
      }
    }
    return false;
  }

  List<DockContainer> resolveContainersFromConflictMessage(String message) {
    final matched = <String, DockContainer>{};
    final bracketMatch = RegExp(r'\[([^\]]+)\]').firstMatch(message);
    final tokens = <String>[];
    if (bracketMatch != null) {
      tokens.addAll(
        bracketMatch
            .group(1)!
            .split(RegExp(r'[\s,]+'))
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty),
      );
    }
    for (final m in RegExp(r'container\s+([A-Za-z0-9_.-]+)', caseSensitive: false).allMatches(message)) {
      tokens.add(m.group(1)!);
    }
    for (final token in tokens) {
      for (final c in _containers) {
        if (c.id == token || c.id.startsWith(token) || c.shortId == token || c.name == token) {
          matched[c.id] = c;
        }
      }
    }
    return matched.values.toList(growable: false);
  }

  DockImageConflictAnalysis analyzeImageConflict(DockImage img, String conflictMessage) {
    final lower = conflictMessage.toLowerCase();
    final byIdOrTag = containersUsingImage(img);
    final fromMsg = resolveContainersFromConflictMessage(conflictMessage);
    final merged = <String, DockContainer>{
      for (final c in byIdOrTag) c.id: c,
      for (final c in fromMsg) c.id: c,
    }.values.toList(growable: false);

    final running = [
      for (final c in merged)
        if (c.isActive || c.isPaused) c,
    ];
    final stopped = [
      for (final c in merged)
        if (!c.isActive && !c.isPaused) c,
    ];

    final msgSaysRunning = lower.contains('cannot be forced') || lower.contains('running container');
    final msgSaysStoppedMustForce = lower.contains('must be forced') || lower.contains('stopped container');
    final blockedByRunning = msgSaysRunning || running.isNotEmpty;
    final canOfferForce = !blockedByRunning && msgSaysStoppedMustForce;

    return DockImageConflictAnalysis(
      canOfferForce: canOfferForce,
      blockedByRunning: blockedByRunning,
      runningContainers: running,
      stoppedContainers: stopped,
      reason: conflictMessage,
    );
  }

  /// Attaches the EventChannel listener and reads the initial daemon status
  /// without blocking the first frame.
  Future<void> attach() async {
    if (_disposed) return;
    if (!_started) {
      _started = true;
      _eventSub = _eventsChannel.receiveBroadcastStream().listen(
        _onRawEvent,
        onError: (Object err) {
          debugPrint('senzu-dock: event channel error: $err');
        },
      );
    }
    try {
      final snap = await refreshStatus();
      if (snap.isRunning) {
        await refreshAll();
      }
    } on DockException catch (e) {
      debugPrint('senzu-dock: initial attach status error: ${e.message}');
    } on MissingPluginException {
      // Non-Android / unit tests without platform channel registration.
    }
  }

  void _onRawEvent(Object? raw) {
    if (_disposed || raw is! Map) return;
    final event = _deepStringMap(raw);
    final type = event['event'] as String?;
    switch (type) {
      case 'dock.status':
        final next = DockStatusSnapshot.fromMap(event);
        final becameRunning = !_status.isRunning && next.isRunning;
        _status = _status.copyWith(
          bundled: next.bundled,
          status: next.status,
          socketPath: next.socketPath,
          rootfsReady: next.rootfsReady,
        );
        if (!next.isRunning) {
          _containers = const [];
          _images = const [];
          _volumes = const [];
          _networks = const [];
        }
        _notify();
        if (becameRunning) {
          unawaited(refreshStatus().then((s) {
            if (s.isRunning) return refreshAll();
            return Future<void>.value();
          }).catchError((Object _) {}));
        }
      case 'dock.pull_progress':
        final next = DockPullProgress.fromMap(event);
        final cur = _pullProgress;
        if (cur != null && cur.done && cur.reference == next.reference && !next.done) {
          return;
        }
        _pullProgress = next;
        _notify();
      case 'dock.log_chunk':
        final cid = (event['containerId'] as String?) ?? '';
        final text = (event['text'] as String?) ?? '';
        if (!_logStreamController.isClosed) {
          _logStreamController.add((containerId: cid, text: text, error: null));
        }
      case 'dock.log_error':
        final cid = (event['containerId'] as String?) ?? '';
        final msg = (event['message'] as String?) ?? 'Log stream closed';
        if (!_logStreamController.isClosed) {
          _logStreamController.add((containerId: cid, text: '', error: msg));
        }
      case 'dock.event':
        _scheduleRefresh();
    }
  }

  void _scheduleRefresh() {
    _refreshDebounce?.cancel();
    _refreshDebounce = Timer(const Duration(milliseconds: 200), () {
      if (_disposed || !_status.isRunning) return;
      unawaited(refreshAll().catchError((Object _) {}));
    });
  }

  Future<DockStatusSnapshot> refreshStatus() async {
    final map = await _invoke('getStatus');
    final next = DockStatusSnapshot.fromMap(map);
    _status = next;
    _notify();
    return next;
  }

  Future<DockStatusSnapshot> startDaemon() async {
    _lastError = null;
    final map = await _invoke('start');
    final next = DockStatusSnapshot.fromMap(map);
    _status = next;
    _notify();
    if (next.isRunning) {
      await refreshAll();
    }
    return next;
  }

  Future<DockStatusSnapshot> stopDaemon() async {
    _lastError = null;
    final map = await _invoke('stop');
    final next = DockStatusSnapshot.fromMap(map);
    _status = next;
    _containers = const [];
    _images = const [];
    _volumes = const [];
    _networks = const [];
    _notify();
    return next;
  }

  Future<void> refreshAll() async {
    if (_disposed) return;
    _loading = true;
    _lastError = null;
    _notify();
    try {
      final snap = await refreshStatus();
      if (!snap.isRunning) {
        _loading = false;
        _notify();
        return;
      }
      final results = await Future.wait<Object?>([
        _invoke('listContainers', {'all': true}),
        _invoke('listImages'),
        _invoke('listVolumes'),
        _invoke('listNetworks'),
      ]);
      final cMap = results[0]! as Map<String, dynamic>;
      final iMap = results[1]! as Map<String, dynamic>;
      final vMap = results[2]! as Map<String, dynamic>;
      final nMap = results[3]! as Map<String, dynamic>;

      _containers = [
        for (final item in (cMap['containers'] as List<Object?>? ?? const []))
          if (item is Map) DockContainer.fromMap(item),
      ]..sort((a, b) {
          if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
          return b.created.compareTo(a.created);
        });

      _images = [
        for (final item in (iMap['images'] as List<Object?>? ?? const []))
          if (item is Map) DockImage.fromMap(item),
      ]..sort((a, b) => b.created.compareTo(a.created));

      _volumes = [
        for (final item in (vMap['Volumes'] as List<Object?>? ?? const []))
          if (item is Map) DockVolume.fromMap(item),
      ]..sort((a, b) => a.name.compareTo(b.name));

      _networks = [
        for (final item in (nMap['networks'] as List<Object?>? ?? const []))
          if (item is Map) DockNetwork.fromMap(item),
      ]..sort((a, b) {
          if (a.builtin != b.builtin) return a.builtin ? 1 : -1;
          return a.name.compareTo(b.name);
        });
      _pruneResolvedUnknownDeletions();
    } on DockException catch (e) {
      _lastError = e.message;
      rethrow;
    } finally {
      _loading = false;
      _notify();
    }
  }

  void _pruneResolvedUnknownDeletions() {
    _deletionStates.removeWhere((key, state) {
      if (state.isInFlight) return false;
      return switch (state.kind) {
        DockResourceKind.container => !_containers.any((c) => c.id == state.target || c.name == state.target),
        DockResourceKind.image => !_images.any((img) => img.id == state.target || img.repoTags.contains(state.target)),
        DockResourceKind.volume => !_volumes.any((v) => v.name == state.target),
        DockResourceKind.network => !_networks.any((n) => n.id == state.target || n.name == state.target),
      };
    });
  }

  // ---- Images --------------------------------------------------------------

  Future<void> pullImage(String reference) async {
    final trimmed = reference.trim();
    if (trimmed.isEmpty) {
      throw const DockException('invalid_request', 'Image reference is required.');
    }
    _pullProgress = DockPullProgress(reference: trimmed, status: 'Connecting to registry…');
    _notify();
    try {
      await _invoke('pullImage', {'reference': trimmed});
      _pullProgress = DockPullProgress(reference: trimmed, status: 'Completed', done: true);
      _notify();
      await refreshAll();
    } on DockException catch (e) {
      _pullProgress = DockPullProgress(reference: trimmed, status: e.message, error: e.message);
      _notify();
      rethrow;
    }
  }

  void clearPullProgress() {
    if (_pullProgress == null) return;
    _pullProgress = null;
    _notify();
  }

  Future<Map<String, dynamic>> inspectImage(String nameOrId) =>
      _invoke('inspectImage', {'name': nameOrId});

  Future<DockDeleteResult> removeImage(
    String nameOrId, {
    bool force = false,
    String? imageId,
  }) async {
    final trackTarget = (imageId != null && imageId.isNotEmpty) ? imageId : nameOrId;
    final key = _deletionKey(DockResourceKind.image, trackTarget);
    final altKey = _deletionKey(DockResourceKind.image, nameOrId);
    if (_deletionStates[key]?.isInFlight == true || _deletionStates[altKey]?.isInFlight == true) {
      throw const DockException('already_in_progress', 'Exclusão desta imagem já está em andamento.');
    }
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.image,
      target: trackTarget,
      phase: DockDeletionPhase.deleting,
      message: force ? 'Forçando remoção da imagem…' : 'Removendo imagem…',
    );
    _notify();
    try {
      final res = await _invoke('removeImage', {'name': nameOrId, 'force': force});
      final untagged = [
        for (final item in (res['untagged'] as List<Object?>? ?? const []))
          if (item is String && item.isNotEmpty) item,
      ];
      final deleted = [
        for (final item in (res['deleted'] as List<Object?>? ?? const []))
          if (item is String && item.isNotEmpty) item,
      ];
      await refreshAll();
      final stillPresent = _images.any((img) =>
          (imageId != null && imageId.isNotEmpty && img.id == imageId) ||
          img.id == nameOrId ||
          img.repoTags.contains(nameOrId));
      _deletionStates.remove(key);
      _notify();
      if (stillPresent && untagged.isNotEmpty && deleted.isEmpty) {
        return DockDeleteResult(
          outcome: DockDeleteOutcome.untagged,
          message: 'Tag ${untagged.join(', ')} removida; outras tags da imagem permanecem.',
          untagged: untagged,
          deleted: deleted,
        );
      }
      return DockDeleteResult(
        outcome: DockDeleteOutcome.deleted,
        message: 'Imagem removida.',
        untagged: untagged,
        deleted: deleted,
      );
    } on DockException catch (e) {
      if (e.isTimeout) {
        return _reconcileImageRemoval(nameOrId, key, imageId: imageId);
      }
      _deletionStates.remove(key);
      _notify();
      await refreshAll().catchError((Object _) {});
      rethrow;
    } on Object {
      _deletionStates.remove(key);
      _notify();
      rethrow;
    }
  }

  Future<DockDeleteResult> _reconcileImageRemoval(
    String nameOrId,
    String key, {
    String? imageId,
  }) async {
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.image,
      target: (imageId != null && imageId.isNotEmpty) ? imageId : nameOrId,
      phase: DockDeletionPhase.reconciling,
      message: 'Tempo limite atingido; verificando estado real da imagem no container engine…',
    );
    _notify();

    for (var attempt = 0; attempt < reconcileMaxAttempts; attempt++) {
      if (_disposed) break;
      await Future<void>.delayed(reconcilePollInterval);
      if (_disposed) break;
      try {
        await refreshAll();
        final stillHasRef = _images.any((img) =>
            (imageId != null && imageId.isNotEmpty && img.id == imageId && img.repoTags.contains(nameOrId)) ||
            (imageId == null && (img.id == nameOrId || img.repoTags.contains(nameOrId))));
        final stillHasId = imageId != null && imageId.isNotEmpty && _images.any((img) => img.id == imageId);
        if (!stillHasId && !stillHasRef) {
          _deletionStates.remove(key);
          _notify();
          return const DockDeleteResult(
            outcome: DockDeleteOutcome.deleted,
            message: 'Imagem removida após reconciliação com o daemon.',
          );
        }
        if (stillHasId && !stillHasRef) {
          _deletionStates.remove(key);
          _notify();
          return DockDeleteResult(
            outcome: DockDeleteOutcome.untagged,
            message: 'Tag $nameOrId removida; outras tags permanecem.',
            untagged: [nameOrId],
          );
        }
      } on DockException {
        // Retry until reconciliation window completes.
      }
    }

    await refreshAll().catchError((Object _) {});
    const msg =
        'Tempo limite excedido ao remover a imagem. O daemon ainda pode estar finalizando ou a operação não foi concluída.';
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.image,
      target: (imageId != null && imageId.isNotEmpty) ? imageId : nameOrId,
      phase: DockDeletionPhase.unknown,
      message: msg,
    );
    _notify();
    return const DockDeleteResult(
      outcome: DockDeleteOutcome.unknown,
      message: msg,
    );
  }

  // ---- Containers ----------------------------------------------------------

  Future<String> createContainer(
    DockCreateContainerRequest request, {
    bool startImmediately = true,
  }) async {
    final res = await _invoke('createContainer', request.toArgs());
    final id = (res['Id'] as String?) ?? '';
    if (startImmediately && id.isNotEmpty) {
      await _invoke('startContainer', {'id': id});
    }
    await refreshAll();
    return id;
  }

  Future<DockContainerDetail> inspectContainer(String idOrName) async {
    final map = await _invoke('inspectContainer', {'id': idOrName});
    return DockContainerDetail.fromMap(map);
  }

  Future<void> startContainer(String idOrName) async {
    await _invoke('startContainer', {'id': idOrName});
    await refreshAll();
  }

  Future<void> stopContainer(String idOrName, {int timeoutSeconds = 10}) async {
    await _invoke('stopContainer', {'id': idOrName, 'timeout': timeoutSeconds});
    await refreshAll();
  }

  Future<void> restartContainer(String idOrName, {int timeoutSeconds = 10}) async {
    await _invoke('restartContainer', {'id': idOrName, 'timeout': timeoutSeconds});
    await refreshAll();
  }

  Future<void> killContainer(String idOrName, {String signal = 'SIGKILL'}) async {
    await _invoke('killContainer', {'id': idOrName, 'signal': signal});
    await refreshAll();
  }

  Future<DockDeleteResult> removeContainer(String idOrName, {bool force = false}) async {
    final key = _deletionKey(DockResourceKind.container, idOrName);
    if (_deletionStates[key]?.isInFlight == true) {
      throw const DockException('already_in_progress', 'Exclusão deste container já está em andamento.');
    }
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.container,
      target: idOrName,
      phase: DockDeletionPhase.deleting,
      message: force ? 'Forçando remoção do container…' : 'Removendo container…',
    );
    _notify();
    try {
      await _invoke('removeContainer', {'id': idOrName, 'force': force});
      await refreshAll();
      _deletionStates.remove(key);
      _notify();
      return const DockDeleteResult(
        outcome: DockDeleteOutcome.deleted,
        message: 'Container removido.',
      );
    } on DockException catch (e) {
      if (e.isTimeout) {
        return _reconcileContainerRemoval(idOrName, key);
      }
      _deletionStates.remove(key);
      _notify();
      await refreshAll().catchError((Object _) {});
      rethrow;
    } on Object {
      _deletionStates.remove(key);
      _notify();
      rethrow;
    }
  }

  Future<DockDeleteResult> reconcileContainerRemoval(String idOrName) {
    final key = _deletionKey(DockResourceKind.container, idOrName);
    if (_deletionStates[key]?.isInFlight == true) {
      throw const DockException('already_in_progress', 'Reconciliação deste container já está em andamento.');
    }
    return _reconcileContainerRemoval(idOrName, key);
  }

  Future<DockDeleteResult> _reconcileContainerRemoval(String idOrName, String key) async {
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.container,
      target: idOrName,
      phase: DockDeletionPhase.reconciling,
      message: 'Tempo limite atingido; verificando estado do container no container engine…',
    );
    _notify();

    DockContainerDetail? lastDetail;
    for (var attempt = 0; attempt < reconcileMaxAttempts; attempt++) {
      if (_disposed) break;
      await Future<void>.delayed(reconcilePollInterval);
      if (_disposed) break;
      try {
        lastDetail = await inspectContainer(idOrName);
        if (lastDetail.isRemoving) {
          _deletionStates[key] = DockDeletionState(
            kind: DockResourceKind.container,
            target: idOrName,
            phase: DockDeletionPhase.reconciling,
            message: 'Remoção ainda em andamento no daemon (removing)…',
          );
          _notify();
          continue;
        }
        if (lastDetail.stateStatus == 'failed' || lastDetail.stateStatus == 'dead') {
          final errMsg = lastDetail.error.isNotEmpty
              ? lastDetail.error
              : 'Falha ao remover o container no daemon.';
          await refreshAll().catchError((Object _) {});
          _deletionStates.remove(key);
          _notify();
          throw DockException('dock_error', errMsg);
        }
        await refreshAll().catchError((Object _) {});
      } on DockException catch (e) {
        if (e.isNotFound) {
          await refreshAll().catchError((Object _) {});
          _deletionStates.remove(key);
          _notify();
          return const DockDeleteResult(
            outcome: DockDeleteOutcome.deleted,
            message: 'Container removido após reconciliação com o daemon.',
          );
        }
      }
    }

    await refreshAll().catchError((Object _) {});
    final stillInList = _containers.any((c) => c.id == idOrName || c.name == idOrName);
    if (!stillInList) {
      _deletionStates.remove(key);
      _notify();
      return const DockDeleteResult(
        outcome: DockDeleteOutcome.deleted,
        message: 'Container removido após reconciliação com o daemon.',
      );
    }

    final msg = lastDetail?.isRemoving == true
        ? 'O daemon ainda reporta remoção em andamento (removing) após o tempo limite. Atualize para reconciliar.'
        : 'Tempo limite excedido; resultado ainda desconhecido. A lista foi atualizada com o estado do daemon.';
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.container,
      target: idOrName,
      phase: DockDeletionPhase.unknown,
      message: msg,
    );
    _notify();
    return DockDeleteResult(
      outcome: DockDeleteOutcome.unknown,
      message: msg,
    );
  }

  Future<Map<String, dynamic>> pruneContainers() async {
    final res = await _invoke('pruneContainers');
    await refreshAll();
    return res;
  }

  Future<String> getContainerLogs(
    String idOrName, {
    int tail = 300,
    bool timestamps = false,
  }) async {
    final res = await _invoke('getContainerLogs', {
      'id': idOrName,
      'tail': tail,
      'timestamps': timestamps,
    });
    return (res['logs'] as String?) ?? '';
  }

  Future<void> startLogStream(
    String idOrName, {
    int tail = 200,
    bool timestamps = false,
  }) async {
    await _invoke('startLogStream', {
      'id': idOrName,
      'tail': tail,
      'timestamps': timestamps,
    });
  }

  Future<void> stopLogStream() async {
    try {
      await _invoke('stopLogStream');
    } on DockException {
      // Best-effort cleanup.
    }
  }

  Future<DockExecResult> execContainer(
    String idOrName,
    List<String> cmd, {
    String? workingDir,
    String? user,
    List<String> env = const [],
  }) async {
    final res = await _invoke('execContainer', {
      'id': idOrName,
      'cmd': cmd,
      'workingDir': ?workingDir,
      'user': ?user,
      if (env.isNotEmpty) 'env': env,
    });
    return DockExecResult.fromMap(res);
  }

  // ---- Volumes -------------------------------------------------------------

  Future<DockVolume> createVolume({String? name, Map<String, String> labels = const {}}) async {
    final res = await _invoke('createVolume', {
      'name': ?name,
      if (labels.isNotEmpty) 'labels': labels,
    });
    final vol = DockVolume.fromMap(res);
    await refreshAll();
    return vol;
  }

  Future<DockDeleteResult> removeVolume(String name, {bool force = false}) async {
    final key = _deletionKey(DockResourceKind.volume, name);
    if (_deletionStates[key]?.isInFlight == true) {
      throw const DockException('already_in_progress', 'Exclusão deste volume já está em andamento.');
    }
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.volume,
      target: name,
      phase: DockDeletionPhase.deleting,
      message: 'Removendo volume…',
    );
    _notify();
    try {
      await _invoke('removeVolume', {'name': name, 'force': force});
      await refreshAll();
      _deletionStates.remove(key);
      _notify();
      return const DockDeleteResult(
        outcome: DockDeleteOutcome.deleted,
        message: 'Volume removido.',
      );
    } on DockException catch (e) {
      if (e.isTimeout) {
        return _reconcileVolumeRemoval(name, key);
      }
      _deletionStates.remove(key);
      _notify();
      await refreshAll().catchError((Object _) {});
      rethrow;
    } on Object {
      _deletionStates.remove(key);
      _notify();
      rethrow;
    }
  }

  Future<DockDeleteResult> _reconcileVolumeRemoval(String name, String key) async {
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.volume,
      target: name,
      phase: DockDeletionPhase.reconciling,
      message: 'Tempo limite atingido; verificando estado real do volume no container engine…',
    );
    _notify();

    for (var attempt = 0; attempt < reconcileMaxAttempts; attempt++) {
      if (_disposed) break;
      await Future<void>.delayed(reconcilePollInterval);
      if (_disposed) break;
      try {
        await refreshAll();
        if (!_volumes.any((v) => v.name == name)) {
          _deletionStates.remove(key);
          _notify();
          return const DockDeleteResult(
            outcome: DockDeleteOutcome.deleted,
            message: 'Volume removido após reconciliação com o daemon.',
          );
        }
      } on DockException {
        // Retry until reconciliation window completes.
      }
    }

    await refreshAll().catchError((Object _) {});
    const msg =
        'Tempo limite excedido ao remover o volume. O daemon ainda pode estar removendo os arquivos ou a operação não foi concluída.';
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.volume,
      target: name,
      phase: DockDeletionPhase.unknown,
      message: msg,
    );
    _notify();
    return const DockDeleteResult(
      outcome: DockDeleteOutcome.unknown,
      message: msg,
    );
  }

  Future<Map<String, dynamic>> pruneVolumes() async {
    final res = await _invoke('pruneVolumes');
    await refreshAll();
    return res;
  }

  // ---- Networks ------------------------------------------------------------

  Future<void> createNetwork(String name, {bool attachable = true}) async {
    await _invoke('createNetwork', {'name': name, 'attachable': attachable});
    await refreshAll();
  }

  Future<DockDeleteResult> removeNetwork(String idOrName) async {
    final key = _deletionKey(DockResourceKind.network, idOrName);
    if (_deletionStates[key]?.isInFlight == true) {
      throw const DockException('already_in_progress', 'Exclusão desta rede já está em andamento.');
    }
    _deletionStates[key] = DockDeletionState(
      kind: DockResourceKind.network,
      target: idOrName,
      phase: DockDeletionPhase.deleting,
      message: 'Removendo rede…',
    );
    _notify();
    try {
      await _invoke('removeNetwork', {'id': idOrName});
      await refreshAll();
      _deletionStates.remove(key);
      _notify();
      return const DockDeleteResult(
        outcome: DockDeleteOutcome.deleted,
        message: 'Rede removida.',
      );
    } on DockException catch (e) {
      if (e.isTimeout) {
        await refreshAll().catchError((Object _) {});
        if (!_networks.any((n) => n.id == idOrName || n.name == idOrName)) {
          _deletionStates.remove(key);
          _notify();
          return const DockDeleteResult(
            outcome: DockDeleteOutcome.deleted,
            message: 'Rede removida após reconciliação com o daemon.',
          );
        }
        const msg = 'Tempo limite excedido ao remover a rede; estado atualizado.';
        _deletionStates[key] = DockDeletionState(
          kind: DockResourceKind.network,
          target: idOrName,
          phase: DockDeletionPhase.unknown,
          message: msg,
        );
        _notify();
        return const DockDeleteResult(outcome: DockDeleteOutcome.unknown, message: msg);
      }
      _deletionStates.remove(key);
      _notify();
      await refreshAll().catchError((Object _) {});
      rethrow;
    } on Object {
      _deletionStates.remove(key);
      _notify();
      rethrow;
    }
  }

  // ---- Internals -----------------------------------------------------------

  Future<Map<String, dynamic>> _invoke(String method, [Map<String, Object?> args = const {}]) async {
    try {
      final res = await _methods.invokeMethod<Object?>(method, args);
      if (res == null) return const {};
      if (res is Map) return _deepStringMap(res);
      return {'value': res};
    } on PlatformException catch (e) {
      throw DockException(e.code, e.message ?? 'Container engine operation $method failed.', details: e.details);
    } on MissingPluginException {
      throw const DockException('dock_absent', 'Container engine is unavailable on this platform.');
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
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
    if (v is Map) return _deepStringMap(v);
    if (v is List) return [for (final item in v) _deepConvert(item)];
    return v;
  }

  @override
  void dispose() {
    _disposed = true;
    _refreshDebounce?.cancel();
    unawaited(_eventSub?.cancel());
    unawaited(_logStreamController.close());
    super.dispose();
  }
}

/// Formats a byte count concisely for container image sizes.
String formatDockBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx++;
  }
  final formatted = value >= 10 || idx == 0 ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
  return '$formatted ${units[idx]}';
}
