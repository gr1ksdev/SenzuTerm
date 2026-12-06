import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import 'package:senzu_term/ui/core/kit.dart';

import '../../../data/repositories/agent_screens.dart' show AgentView, PaneAgent;
import '../../../data/repositories/fleet_repository.dart';
import '../../../data/repositories/machine_connection.dart';
import '../../../data/services/thoth_dock_service.dart';
import '../agents/agent_navigation.dart' show openAgent;
import '../create/machine_actions.dart';
import '../web/web_preview_screen.dart' show ServerPage, openWebPreview;

/// Opens the Pull Image sheet and streams pull progress live.
Future<void> showPullImageSheet(BuildContext context, ThothDockService dock, {String? initialReference}) {
  return showAppSheet<void>(
    context,
    builder: (ctx) => _PullImageSheet(dock: dock, initialReference: initialReference),
  );
}

class _PullImageSheet extends StatefulWidget {
  const _PullImageSheet({required this.dock, this.initialReference});

  final ThothDockService dock;
  final String? initialReference;

  @override
  State<_PullImageSheet> createState() => _PullImageSheetState();
}

class _PullImageSheetState extends State<_PullImageSheet> {
  late final _refCtrl = TextEditingController(text: widget.initialReference ?? 'busybox:latest');
  bool _pulling = false;
  String? _error;

  static const _presets = ['busybox:latest', 'alpine:latest', 'debian:trixie-slim', 'nginx:alpine'];

  @override
  void dispose() {
    _refCtrl.dispose();
    super.dispose();
  }

  Future<void> _pull() async {
    final ref = _refCtrl.text.trim();
    if (ref.isEmpty) {
      setState(() => _error = 'Enter an image reference like busybox:latest.');
      return;
    }
    setState(() {
      _pulling = true;
      _error = null;
    });
    try {
      await widget.dock.pullImage(ref);
      if (mounted) {
        showToast(context, 'Pulled $ref', kind: ToastKind.success);
        Navigator.of(context).pop();
      }
    } on DockException catch (e) {
      if (mounted) {
        setState(() {
          _pulling = false;
          _error = e.message;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _pulling = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    return ListenableBuilder(
      listenable: widget.dock,
      builder: (context, _) {
        final progress = widget.dock.pullProgress;
        final fraction = progress?.fraction;
        return SheetScaffold(
          title: 'Pull image',
          kind: SheetKind.form,
          actions: [
            AppButton(
              label: _pulling ? 'Pulling…' : 'Pull image',
              icon: LucideIcons.download,
              loading: _pulling,
              expand: true,
              onPressed: _pulling ? null : _pull,
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LabeledField(
                label: 'Image reference',
                controller: _refCtrl,
                hint: 'alpine:latest or ghcr.io/org/image:tag',
                mono: true,
                enabled: !_pulling,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => unawaited(_pull()),
              ),
              const SizedBox(height: Gap.xs),
              Wrap(
                spacing: Gap.sm,
                runSpacing: Gap.xs,
                children: [
                  for (final preset in _presets)
                    AppChip(
                      label: preset,
                      selected: _refCtrl.text.trim() == preset,
                      enabled: !_pulling,
                      onTap: () => setState(() => _refCtrl.text = preset),
                    ),
                ],
              ),
              if (_pulling && progress != null) ...[
                const SizedBox(height: Gap.md),
                StatusPanel(
                  color: ds.accent,
                  icon: LucideIcons.download,
                  title: progress.status.isNotEmpty ? progress.status : 'Pulling ${progress.reference}…',
                  message: progress.layerId != null && progress.total > 0
                      ? '${progress.layerId}: ${formatDockBytes(progress.current)} / ${formatDockBytes(progress.total)}'
                      : (progress.layerId ?? progress.reference),
                  footer: fraction != null ? ProgressLine(fraction: fraction) : null,
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: Gap.md),
                StatusPanel(
                  color: ds.danger,
                  icon: LucideIcons.circleAlert,
                  title: 'Pull failed',
                  message: _error,
                  messageMaxLines: 4,
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Opens the Create Container sheet.
Future<void> showCreateContainerSheet(BuildContext context, ThothDockService dock, {String? initialImage}) {
  return showAppSheet<void>(
    context,
    builder: (ctx) => _CreateContainerSheet(dock: dock, initialImage: initialImage),
  );
}

class _CreateContainerSheet extends StatefulWidget {
  const _CreateContainerSheet({required this.dock, this.initialImage});

  final ThothDockService dock;
  final String? initialImage;

  @override
  State<_CreateContainerSheet> createState() => _CreateContainerSheetState();
}

class _CreateContainerSheetState extends State<_CreateContainerSheet> {
  late final _imageCtrl = TextEditingController(
    text: widget.initialImage ?? widget.dock.images.firstOrNull?.primaryTag ?? 'busybox:latest',
  );
  final _nameCtrl = TextEditingController();
  final _cmdCtrl = TextEditingController(text: 'sh -c "sleep 300"');
  final _portsCtrl = TextEditingController();
  final _bindsCtrl = TextEditingController();
  final _envCtrl = TextEditingController();
  final _workDirCtrl = TextEditingController();
  String _restartPolicy = 'no';
  bool _tty = false;
  bool _autoRemove = false;
  bool _startImmediately = true;
  bool _submitting = false;
  String? _error;

  static const _restartOptions = ['no', 'unless-stopped', 'always', 'on-failure'];

  @override
  void dispose() {
    _imageCtrl.dispose();
    _nameCtrl.dispose();
    _cmdCtrl.dispose();
    _portsCtrl.dispose();
    _bindsCtrl.dispose();
    _envCtrl.dispose();
    _workDirCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final image = _imageCtrl.text.trim();
    if (image.isEmpty) {
      setState(() => _error = 'Specify an image name or tag.');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final cmd = splitShellArgs(_cmdCtrl.text.trim());
      final ports = _splitList(_portsCtrl.text);
      final binds = _splitList(_bindsCtrl.text);
      final env = _splitLinesOrCommas(_envCtrl.text);
      final req = DockCreateContainerRequest(
        image: image,
        name: _nameCtrl.text.trim().isEmpty ? null : _nameCtrl.text.trim(),
        cmd: cmd,
        ports: ports,
        binds: binds,
        env: env,
        workingDir: _workDirCtrl.text.trim().isEmpty ? null : _workDirCtrl.text.trim(),
        tty: _tty,
        openStdin: _tty,
        restartPolicy: _restartPolicy == 'no' ? null : _restartPolicy,
        autoRemove: _autoRemove,
      );
      await widget.dock.createContainer(req, startImmediately: _startImmediately);
      if (mounted) {
        showToast(context, _startImmediately ? 'Container started' : 'Container created', kind: ToastKind.success);
        Navigator.of(context).pop();
      }
    } on DockException catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = e.message;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = '$e';
        });
      }
    }
  }

  static List<String> _splitList(String raw) => [
    for (final part in raw.split(RegExp(r'[\n,]')))
      if (part.trim().isNotEmpty) part.trim(),
  ];

  static List<String> _splitLinesOrCommas(String raw) => [
    for (final part in raw.split('\n'))
      if (part.trim().isNotEmpty) part.trim(),
  ];

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    final availableImages = widget.dock.images;
    return SheetScaffold(
      title: 'Create container',
      kind: SheetKind.form,
      actions: [
        AppButton(
          label: _startImmediately ? 'Create & start' : 'Create',
          icon: _startImmediately ? LucideIcons.play : LucideIcons.plus,
          loading: _submitting,
          expand: true,
          onPressed: _submitting ? null : _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LabeledField(
            label: 'Image',
            controller: _imageCtrl,
            hint: 'busybox:latest',
            mono: true,
            enabled: !_submitting,
          ),
          if (availableImages.isNotEmpty) ...[
            const SizedBox(height: Gap.xs),
            Wrap(
              spacing: Gap.sm,
              runSpacing: Gap.xs,
              children: [
                for (final img in availableImages.take(6))
                  AppChip(
                    label: img.primaryTag,
                    selected: _imageCtrl.text.trim() == img.primaryTag,
                    enabled: !_submitting,
                    onTap: () => setState(() => _imageCtrl.text = img.primaryTag),
                  ),
              ],
            ),
            const SizedBox(height: Gap.md),
          ],
          LabeledField(
            label: 'Container name (optional)',
            controller: _nameCtrl,
            hint: 'e.g. demo-box',
            mono: true,
            enabled: !_submitting,
          ),
          LabeledField(
            label: 'Command (optional)',
            controller: _cmdCtrl,
            hint: 'sh -c "sleep 300"',
            mono: true,
            enabled: !_submitting,
          ),
          LabeledField(
            label: 'Ports (optional)',
            controller: _portsCtrl,
            hint: '8080:80, 127.0.0.1:9000:9000',
            helper: 'Published ports bind on 127.0.0.1 inside PRoot.',
            mono: true,
            enabled: !_submitting,
          ),
          LabeledField(
            label: 'Volumes / binds (optional)',
            controller: _bindsCtrl,
            hint: 'mydata:/data',
            mono: true,
            enabled: !_submitting,
          ),
          LabeledField(
            label: 'Working directory (optional)',
            controller: _workDirCtrl,
            hint: '/workspace',
            mono: true,
            enabled: !_submitting,
          ),
          LabeledField(
            label: 'Environment (one KEY=VALUE per line)',
            controller: _envCtrl,
            hint: 'PORT=8080',
            minLines: 2,
            maxLines: 4,
            mono: true,
            enabled: !_submitting,
          ),
          const SizedBox(height: Gap.xs),
          Text('Restart policy', style: Type.label.copyWith(color: ds.textSecondary)),
          const SizedBox(height: Gap.xs),
          Wrap(
            spacing: Gap.sm,
            runSpacing: Gap.xs,
            children: [
              for (final p in _restartOptions)
                AppChip(
                  label: p,
                  selected: _restartPolicy == p,
                  enabled: !_submitting,
                  onTap: () => setState(() => _restartPolicy = p),
                ),
            ],
          ),
          const SizedBox(height: Gap.sm),
          SwitchRow(
            title: 'Start immediately',
            value: _startImmediately,
            enabled: !_submitting,
            onChanged: (v) => setState(() => _startImmediately = v),
          ),
          SwitchRow(
            title: 'Allocate pseudo-TTY',
            value: _tty,
            enabled: !_submitting,
            onChanged: (v) => setState(() => _tty = v),
          ),
          SwitchRow(
            title: 'Auto-remove when stopped',
            value: _autoRemove,
            enabled: !_submitting,
            onChanged: (v) => setState(() => _autoRemove = v),
          ),
          if (_error != null) ...[
            const SizedBox(height: Gap.md),
            StatusPanel(
              color: ds.danger,
              icon: LucideIcons.circleAlert,
              title: 'Couldn’t create container',
              message: _error,
              messageMaxLines: 4,
            ),
          ],
        ],
      ),
    );
  }
}

/// Hold-to-confirm danger button for destructive container engine operations.
///
/// Clearly displays `"Mantenha pressionado para confirmar"` before and during the
/// hold gesture, keeping the hold sweep visually distinct from the deletion
/// loading indicator ([BusySpinner]) shown once the operation starts.
class DockHoldConfirmButton extends StatefulWidget {
  const DockHoldConfirmButton({
    super.key,
    required this.label,
    required this.onConfirmed,
    this.loading = false,
    this.loadingLabel = 'Excluindo…',
    this.enabled = true,
  });

  final String label;
  final VoidCallback onConfirmed;
  final bool loading;
  final String loadingLabel;
  final bool enabled;

  @override
  State<DockHoldConfirmButton> createState() => _DockHoldConfirmButtonState();
}

class _DockHoldConfirmButtonState extends State<DockHoldConfirmButton> {
  Timer? _unprime;
  bool _primed = false;

  @override
  void dispose() {
    _unprime?.cancel();
    super.dispose();
  }

  void _activate() {
    if (!widget.enabled || widget.loading) return;
    if (_primed) {
      _unprime?.cancel();
      widget.onConfirmed();
      return;
    }
    setState(() => _primed = true);
    _unprime = Timer(Dwell.confirm, () {
      if (mounted) setState(() => _primed = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    if (widget.loading) {
      return Container(
        constraints: const BoxConstraints(minHeight: kMinTap + Gap.xs),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: Gap.lg, vertical: Gap.sm + Gap.hair),
        decoration: BoxDecoration(
          color: ds.fill,
          borderRadius: BorderRadius.circular(Radii.sm),
          border: Border.all(color: ds.hairline),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            BusySpinner(color: ds.textSecondary),
            const SizedBox(width: Gap.sm),
            Flexible(
              child: Text(
                widget.loadingLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Type.button.copyWith(color: ds.text),
              ),
            ),
          ],
        ),
      );
    }

    return HoldToConfirm(
      enabled: widget.enabled,
      onConfirmed: widget.onConfirmed,
      onActivate: _activate,
      semanticLabel: _primed ? 'Confirmar: ${widget.label}' : '${widget.label}, mantenha pressionado para confirmar',
      scale: PressScale.panel,
      builder: (context, hold) {
        final instruction = _primed ? 'Toque novamente para confirmar' : 'Mantenha pressionado para confirmar';
        return AnimatedContainer(
          duration: Motion.pressing(hold.holding),
          curve: Motion.easeOut,
          constraints: const BoxConstraints(minHeight: kMinTap + Gap.xs + Gap.hair),
          width: double.infinity,
          decoration: BoxDecoration(
            color: hold.holding ? ds.washPressed(ds.danger) : ds.wash(ds.danger),
            borderRadius: BorderRadius.circular(Radii.sm),
            border: Border.all(color: _primed || hold.holding ? ds.armedEdge(ds.danger) : Colors.transparent),
          ),
          child: Stack(
            fit: StackFit.passthrough,
            children: [
              hold.fill,
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Gap.lg, vertical: Gap.sm),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Type.button.copyWith(color: ds.dangerText),
                    ),
                    const SizedBox(height: Gap.hair),
                    Text(
                      instruction,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Type.caption.copyWith(color: ds.dangerText),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

enum _ContainerDeleteStep { none, confirmNormal, confirmStopAndRemove, confirmForce }

/// Opens the Container Detail sheet with lifecycle actions, metadata, exec runner,
/// interactive terminal shell shortcut, and live logs link.
Future<void> showContainerDetailSheet(
  BuildContext context,
  ThothDockService dock,
  DockContainer container, {
  MachineConnection? machine,
}) {
  return showAppSheet<void>(
    context,
    builder: (ctx) => _ContainerDetailSheet(dock: dock, container: container, machine: machine),
  );
}

class _ContainerDetailSheet extends StatefulWidget {
  const _ContainerDetailSheet({required this.dock, required this.container, this.machine});

  final ThothDockService dock;
  final DockContainer container;
  final MachineConnection? machine;

  @override
  State<_ContainerDetailSheet> createState() => _ContainerDetailSheetState();
}

class _ContainerDetailSheetState extends State<_ContainerDetailSheet> {
  DockContainerDetail? _detail;
  bool _loading = true;
  bool _busy = false;
  String _busyMessage = 'Processando…';
  String? _loadError;
  String? _actionError;
  String? _actionNotice;
  _ContainerDeleteStep _deleteStep = _ContainerDeleteStep.none;
  String _deleteTargetState = '';

  final _execCtrl = TextEditingController(text: 'uname -a');
  bool _execRunning = false;
  DockExecResult? _execResult;
  String? _execError;

  @override
  void initState() {
    super.initState();
    unawaited(_loadDetail());
  }

  @override
  void dispose() {
    _execCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadDetail() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final d = await widget.dock.inspectContainer(widget.container.id);
      if (mounted) {
        setState(() {
          _detail = d;
          _loading = false;
        });
      }
    } on DockException catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = e.message;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = '$e';
        });
      }
    }
  }

  Future<void> _runAction(Future<void> Function() action, String okToast, String busyMsg) async {
    setState(() {
      _busy = true;
      _busyMessage = busyMsg;
      _actionError = null;
      _actionNotice = null;
      _deleteStep = _ContainerDeleteStep.none;
    });
    try {
      await action();
      if (mounted) {
        showToast(context, okToast, kind: ToastKind.success);
        await _loadDetail();
      }
    } on DockException catch (e) {
      if (mounted) {
        setState(() => _actionError = e.message);
        showToast(context, e.message, kind: ToastKind.failed);
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() => _actionError = '$e');
        showToast(context, '$e', kind: ToastKind.failed);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _prepareRemove() async {
    if (_busy || widget.dock.isDeletingContainer(widget.container.id)) return;
    setState(() {
      _busy = true;
      _busyMessage = 'Consultando estado atual do container…';
      _actionError = null;
      _actionNotice = null;
      _deleteStep = _ContainerDeleteStep.none;
    });
    try {
      final fresh = await widget.dock.inspectContainer(widget.container.id);
      if (!mounted) return;
      final state = fresh.stateStatus.toLowerCase();
      setState(() {
        _detail = fresh;
        _busy = false;
        _deleteTargetState = state;
        if (fresh.isRemoving) {
          _deleteStep = _ContainerDeleteStep.none;
          _actionNotice = 'Este container já está sendo removido no daemon (removing).';
        } else if (fresh.isPaused) {
          _deleteStep = _ContainerDeleteStep.confirmForce;
        } else if (fresh.isRestarting || fresh.running || fresh.isStarting) {
          _deleteStep = _ContainerDeleteStep.confirmStopAndRemove;
        } else {
          _deleteStep = _ContainerDeleteStep.confirmNormal;
        }
      });
    } on DockException catch (e) {
      if (!mounted) return;
      if (e.isNotFound) {
        await widget.dock.refreshAll().catchError((Object _) {});
        if (mounted) {
          showToast(context, 'Container já não existe no daemon.', kind: ToastKind.success);
          Navigator.of(context).pop();
        }
        return;
      }
      setState(() {
        _busy = false;
        _actionError = e.message;
      });
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _actionError = '$e';
        });
      }
    }
  }

  Future<void> _executeRemove({required bool stopFirst, required bool force}) async {
    if (_busy || widget.dock.isDeletingContainer(widget.container.id)) return;
    final name = _detail?.name.isNotEmpty == true ? _detail!.name : widget.container.name;
    setState(() {
      _busy = true;
      _actionError = null;
      _actionNotice = null;
    });
    try {
      if (stopFirst) {
        setState(() => _busyMessage = 'Parando container antes da remoção…');
        await widget.dock.stopContainer(widget.container.id);
        if (!mounted) return;
      }
      setState(() {
        _busyMessage = force ? 'Forçando remoção do container…' : 'Removendo container…';
      });
      final res = await widget.dock.removeContainer(widget.container.id, force: force);
      if (!mounted) return;
      if (res.isConfirmedDeleted) {
        showToast(context, 'Removed $name', kind: ToastKind.success);
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _busy = false;
        _deleteStep = _ContainerDeleteStep.none;
        _actionNotice = res.message;
      });
      await _loadDetail();
    } on DockException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = e.message;
        if (!force && (e.isConflict || stopFirst)) {
          _deleteStep = _ContainerDeleteStep.confirmForce;
        }
      });
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _actionError = '$e';
        });
      }
    }
  }

  Future<void> _reconcileRemoval() async {
    if (_busy || widget.dock.isDeletingContainer(widget.container.id)) return;
    final name = _detail?.name.isNotEmpty == true ? _detail!.name : widget.container.name;
    setState(() {
      _busy = true;
      _busyMessage = 'Verificando estado real no container engine…';
      _actionError = null;
      _actionNotice = null;
    });
    try {
      final res = await widget.dock.reconcileContainerRemoval(widget.container.id);
      if (!mounted) return;
      if (res.isConfirmedDeleted) {
        showToast(context, 'Removed $name', kind: ToastKind.success);
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _busy = false;
        _actionNotice = res.message;
      });
      await _loadDetail();
    } on DockException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _actionError = e.message;
        });
      }
    }
  }

  Future<void> _runExec() async {
    final raw = _execCtrl.text.trim();
    if (raw.isEmpty) return;
    final args = splitShellArgs(raw);
    if (args.isEmpty) return;
    setState(() {
      _execRunning = true;
      _execError = null;
    });
    try {
      final res = await widget.dock.execContainer(widget.container.id, args);
      if (mounted) {
        setState(() {
          _execRunning = false;
          _execResult = res;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _execRunning = false;
          _execError = '$e';
        });
      }
    }
  }

  static String _shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

  List<int> _publishedHostPorts(DockContainerDetail? detail) {
    final ports = <int>{};
    for (final p in widget.container.ports) {
      if (p.publicPort > 0) ports.add(p.publicPort);
    }
    if (detail != null) {
      for (final binding in detail.portBindings) {
        final arrow = binding.indexOf('→');
        if (arrow <= 0) continue;
        final hostSide = binding.substring(0, arrow);
        final lastColon = hostSide.lastIndexOf(':');
        final portStr = lastColon >= 0 ? hostSide.substring(lastColon + 1) : hostSide;
        final parsed = int.tryParse(portStr.trim());
        if (parsed != null && parsed > 0) ports.add(parsed);
      }
    }
    return ports.toList()..sort();
  }

  Future<void> _openInteractiveShell() async {
    final machine =
        widget.machine ??
        context.read<FleetRepository?>()?.connections.where((c) => c.profile.isLocalDebian).firstOrNull;
    if (machine == null || !machine.isLive) {
      setState(() => _actionError = 'Local Debian terminal isn’t ready yet.');
      return;
    }
    setState(() {
      _busy = true;
      _busyMessage = 'Abrindo terminal no container…';
      _actionError = null;
    });
    try {
      final ws = machine.snapshot.workspaces.firstOrNull;
      final String paneId;
      if (ws != null) {
        final res = await MachineActions(machine).newTab(ws);
        if (res.error case final err?) {
          if (mounted) setState(() => _actionError = err);
          return;
        }
        paneId = res.paneId!;
      } else {
        final created = await machine.api.createWorkspace();
        unawaited(machine.refresh());
        paneId = created.rootPaneId;
      }
      final name = _detail?.name.isNotEmpty == true ? _detail!.name : widget.container.name;
      await machine.api.sendLine(paneId, 'docker exec -it ${_shellQuote(name)} sh');
      if (!mounted) return;
      final navigator = Navigator.of(context);
      navigator.pop();
      await openAgent(context, PaneAgent(machine.profile.id, paneId), view: AgentView.terminal);
    } on Object catch (e) {
      if (mounted) setState(() => _actionError = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    final localMachine =
        widget.machine ??
        context.watch<FleetRepository?>()?.connections.where((c) => c.profile.isLocalDebian).firstOrNull;
    return ListenableBuilder(
      listenable: widget.dock,
      builder: (context, _) {
        final d = _detail;
        final liveSummary = widget.dock.containers.where((c) => c.id == widget.container.id).firstOrNull;
        final deletionState = widget.dock.deletionStateForContainer(widget.container.id);
        final deletingInFlight = deletionState?.isInFlight == true;
        final busy = _busy || deletingInFlight;

        final name = d?.name.isNotEmpty == true ? d!.name : (liveSummary?.name ?? widget.container.name);
        final stateLabel = (d?.stateStatus ?? liveSummary?.state ?? widget.container.state).toLowerCase();
        final isRestarting = d?.isRestarting ?? (liveSummary?.isRestarting ?? stateLabel == 'restarting');
        final isRemoving = d?.isRemoving ?? (liveSummary?.isRemoving ?? stateLabel == 'removing');
        final isPaused = d?.isPaused ?? (liveSummary?.isPaused ?? stateLabel == 'paused');
        final isRunning =
            !isRestarting &&
            !isRemoving &&
            !isPaused &&
            ((d?.running ?? liveSummary?.isRunning ?? widget.container.isRunning) || stateLabel == 'starting');
        final isStopped = !isRunning && !isRestarting && !isRemoving && !isPaused;
        final publishedPorts = _publishedHostPorts(d);

        final statusColor = isRunning
            ? ds.done
            : isRestarting || isRemoving
            ? ds.working
            : isPaused
            ? ds.blocked
            : ds.textTertiary;

        return SheetScaffold(
          title: name,
          kind: SheetKind.list,
          actions: [
            if (_deleteStep != _ContainerDeleteStep.none) ...[
              DockHoldConfirmButton(
                label: switch (_deleteStep) {
                  _ContainerDeleteStep.confirmStopAndRemove => 'Parar e remover',
                  _ContainerDeleteStep.confirmForce => 'Forçar remoção (force=true)',
                  _ContainerDeleteStep.confirmNormal || _ContainerDeleteStep.none => 'Remover container',
                },
                loading: busy,
                loadingLabel: _busyMessage,
                enabled: !busy,
                onConfirmed: () => unawaited(
                  _executeRemove(
                    stopFirst: _deleteStep == _ContainerDeleteStep.confirmStopAndRemove,
                    force: _deleteStep == _ContainerDeleteStep.confirmForce,
                  ),
                ),
              ),
              AppButton(
                label: 'Cancel',
                kind: AppButtonKind.secondary,
                expand: true,
                onPressed: busy ? null : () => setState(() => _deleteStep = _ContainerDeleteStep.none),
              ),
            ] else if (isRemoving)
              AppButton(
                label: 'Verificar estado',
                icon: LucideIcons.refreshCw,
                kind: AppButtonKind.secondary,
                loading: busy,
                expand: true,
                onPressed: busy ? null : () => unawaited(_reconcileRemoval()),
              )
            else if (isStopped)
              AppButton(
                label: 'Start container',
                icon: LucideIcons.play,
                loading: busy,
                expand: true,
                onPressed: busy
                    ? null
                    : () => unawaited(
                        _runAction(
                          () => widget.dock.startContainer(widget.container.id),
                          'Container started',
                          'Iniciando container…',
                        ),
                      ),
              )
            else if (isRunning)
              AppButton(
                label: 'Open interactive shell',
                icon: LucideIcons.terminal,
                loading: busy,
                expand: true,
                onPressed: busy ? null : _openInteractiveShell,
              ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              StatusStrip(
                color: statusColor,
                title: stateLabel.toUpperCase(),
                detail: d != null
                    ? (isRunning && d.pid > 0
                          ? 'PID ${d.pid} · ${d.image}'
                          : isRestarting
                          ? 'Reinício automático ativo · ${d.image}'
                          : 'Exit ${d.exitCode} · ${d.image}')
                    : widget.container.image,
                action: (isRunning || isRestarting)
                    ? AppButton(
                        label: 'Stop',
                        kind: AppButtonKind.secondary,
                        compact: true,
                        onPressed: busy
                            ? null
                            : () => unawaited(
                                _runAction(
                                  () => widget.dock.stopContainer(widget.container.id),
                                  'Container stopped',
                                  'Parando container…',
                                ),
                              ),
                      )
                    : null,
              ),
              if (busy || deletionState != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: deletionState?.phase == DockDeletionPhase.unknown ? ds.blocked : ds.accent,
                  icon: busy ? null : LucideIcons.clock,
                  title: busy ? (deletionState?.message ?? _busyMessage) : 'Estado da remoção',
                  message: busy ? null : deletionState?.message,
                  trailing: busy
                      ? const BusySpinner()
                      : AppButton(
                          label: 'Atualizar',
                          kind: AppButtonKind.secondary,
                          compact: true,
                          onPressed: () => unawaited(_loadDetail()),
                        ),
                ),
              ],
              if (_actionNotice != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: ds.working,
                  icon: LucideIcons.info,
                  title: 'Atenção',
                  message: _actionNotice,
                  trailing: AppButton(
                    label: 'Atualizar',
                    kind: AppButtonKind.secondary,
                    compact: true,
                    onPressed: busy ? null : () => unawaited(_loadDetail()),
                  ),
                ),
              ],
              if (_actionError != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: ds.danger,
                  icon: LucideIcons.circleAlert,
                  title: 'Não foi possível concluir a operação',
                  message: _actionError,
                ),
              ],
              if (_deleteStep != _ContainerDeleteStep.none) ...[
                const SizedBox(height: Gap.md),
                StatusPanel(
                  color: ds.danger,
                  icon: LucideIcons.triangleAlert,
                  title: switch (_deleteStep) {
                    _ContainerDeleteStep.confirmStopAndRemove =>
                      _deleteTargetState == 'restarting'
                          ? 'Parar e remover container em reinício'
                          : 'Parar e remover container ativo',
                    _ContainerDeleteStep.confirmForce => 'Forçar remoção do container',
                    _ContainerDeleteStep.confirmNormal || _ContainerDeleteStep.none => 'Remover container',
                  },
                  message: switch (_deleteStep) {
                    _ContainerDeleteStep.confirmStopAndRemove =>
                      _deleteTargetState == 'restarting'
                          ? 'O container $name está em estado restarting (reinício automático ativo). Ele será parado antes da remoção definitiva.'
                          : 'O container $name está em estado $_deleteTargetState. Ele será parado antes da remoção definitiva.',
                    _ContainerDeleteStep.confirmForce =>
                      _deleteTargetState == 'paused'
                          ? 'O container $name está em estado paused. O container engine não implementa unpause; confirme a remoção forçada (force=true).'
                          : 'A remoção normal/parada não concluiu. Confirme apenas se deseja forçar a remoção de $name (force=true).',
                    _ContainerDeleteStep.confirmNormal || _ContainerDeleteStep.none =>
                      'O container $name ($_deleteTargetState) e seu sistema de arquivos gravável serão removidos.',
                  },
                ),
              ],
              const SizedBox(height: Gap.md),
              Wrap(
                spacing: Gap.sm,
                runSpacing: Gap.xs,
                children: [
                  if (isRunning && localMachine != null)
                    for (final port in publishedPorts)
                      AppChip(
                        label: 'Open :$port',
                        icon: LucideIcons.globe,
                        onTap: () => unawaited(
                          openWebPreview(
                            context,
                            localMachine,
                            ServerPage(
                              Uri(scheme: 'http', host: 'localhost', port: port, path: '/'),
                              name: name,
                            ),
                          ),
                        ),
                      ),
                  AppChip(
                    label: 'Logs',
                    icon: LucideIcons.scrollText,
                    onTap: () => unawaited(showContainerLogsSheet(context, widget.dock, widget.container)),
                  ),
                  if (isRunning)
                    AppChip(
                      label: 'Restart',
                      icon: LucideIcons.rotateCw,
                      enabled: !busy,
                      onTap: () => unawaited(
                        _runAction(
                          () => widget.dock.restartContainer(widget.container.id),
                          'Container restarted',
                          'Reiniciando container…',
                        ),
                      ),
                    ),
                  AppChip(
                    label: 'Remove',
                    icon: LucideIcons.trash2,
                    tint: ds.dangerText,
                    enabled: !busy && !isRemoving,
                    onTap: () => unawaited(_prepareRemove()),
                  ),
                ],
              ),
              if (isRunning) ...[
                const SizedBox(height: Gap.lg),
                Text('Run command (exec)', style: Type.labelStrong.copyWith(color: ds.textSecondary)),
                const SizedBox(height: Gap.sm),
                LabeledField(
                  label: 'Command inside $name',
                  controller: _execCtrl,
                  hint: 'sh -c "ls -la /"',
                  mono: true,
                  enabled: !_execRunning,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => unawaited(_runExec()),
                  suffix: CircleButton(
                    icon: LucideIcons.play,
                    tooltip: 'Execute',
                    size: CircleButton.compact,
                    onPressed: _execRunning ? null : _runExec,
                  ),
                ),
                if (_execRunning)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: Gap.sm),
                    child: Row(
                      children: [
                        BusySpinner(),
                        SizedBox(width: Gap.sm),
                        Text('Running command…', style: Type.secondary),
                      ],
                    ),
                  ),
                if (_execError != null)
                  StatusPanel(
                    color: ds.danger,
                    icon: LucideIcons.circleAlert,
                    title: 'Exec failed',
                    message: _execError,
                  ),
                if (_execResult case final res?) ...[
                  const SizedBox(height: Gap.xs),
                  Container(
                    padding: const EdgeInsets.all(Gap.md),
                    decoration: BoxDecoration(
                      color: ds.fill,
                      borderRadius: BorderRadius.circular(Radii.sm),
                      border: Border.all(color: ds.hairline),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'Exit ${res.exitCode ?? '?'}'
                                '${res.truncated ? ' · output truncated' : ''}',
                                style: Type.labelStrong.copyWith(color: res.exitCode == 0 ? ds.done : ds.dangerText),
                              ),
                            ),
                            TextAction(
                              label: 'Copy',
                              onTap: () => copyText(
                                context,
                                [
                                  if (res.stdout.isNotEmpty) res.stdout,
                                  if (res.stderr.isNotEmpty) res.stderr,
                                ].join('\n'),
                                what: 'Output copied',
                              ),
                            ),
                          ],
                        ),
                        if (res.stdout.isNotEmpty) ...[
                          const SizedBox(height: Gap.xs),
                          SelectableText(res.stdout, style: Mono.small.copyWith(color: ds.text)),
                        ],
                        if (res.stderr.isNotEmpty) ...[
                          const SizedBox(height: Gap.xs),
                          SelectableText(res.stderr, style: Mono.small.copyWith(color: ds.dangerText)),
                        ],
                        if (res.stdout.isEmpty && res.stderr.isEmpty)
                          Text('(no output)', style: Mono.small.copyWith(color: ds.textMuted)),
                      ],
                    ),
                  ),
                ],
              ],
              const SizedBox(height: Gap.lg),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: Gap.md),
                  child: Row(
                    children: [
                      BusySpinner(),
                      SizedBox(width: Gap.sm),
                      Text('Loading details…', style: Type.secondary),
                    ],
                  ),
                )
              else if (_loadError != null)
                StatusPanel(color: ds.danger, icon: LucideIcons.circleAlert, message: _loadError)
              else if (d != null) ...[
                _MetaLine(label: 'Container ID', value: d.shortId, mono: true),
                _MetaLine(label: 'Image', value: d.image, mono: true),
                if (d.cmd.isNotEmpty) _MetaLine(label: 'Command', value: d.cmd.join(' '), mono: true),
                if (d.workingDir.isNotEmpty) _MetaLine(label: 'Working dir', value: d.workingDir, mono: true),
                if (d.networkMode.isNotEmpty) _MetaLine(label: 'Network', value: d.networkMode),
                if (d.restartPolicy.isNotEmpty) _MetaLine(label: 'Restart policy', value: d.restartPolicy),
                if (d.portBindings.isNotEmpty) _MetaLine(label: 'Ports', value: d.portBindings.join(', '), mono: true),
                if (d.mounts.isNotEmpty)
                  _MetaLine(
                    label: 'Mounts',
                    value: d.mounts.map((m) => '${m.displaySource} → ${m.destination}').join('\n'),
                    mono: true,
                  ),
                if (d.error.isNotEmpty) _MetaLine(label: 'Last error', value: d.error),
              ],
              const SizedBox(height: Gap.md),
            ],
          ),
        );
      },
    );
  }
}

enum _ImageDeleteStep { none, confirmNormal, confirmForce }

/// Opens the Image Detail sheet with metadata, container usage check,
/// normal deletion, and explicit force confirmation when a stopped container references it.
Future<void> showImageDetailSheet(BuildContext context, ThothDockService dock, DockImage image) {
  return showAppSheet<void>(
    context,
    builder: (ctx) => _ImageDetailSheet(dock: dock, image: image),
  );
}

class _ImageDetailSheet extends StatefulWidget {
  const _ImageDetailSheet({required this.dock, required this.image});

  final ThothDockService dock;
  final DockImage image;

  @override
  State<_ImageDetailSheet> createState() => _ImageDetailSheetState();
}

class _ImageDetailSheetState extends State<_ImageDetailSheet> {
  bool _busy = false;
  String _busyMessage = 'Removendo imagem…';
  String? _error;
  String? _notice;
  _ImageDeleteStep _deleteStep = _ImageDeleteStep.none;
  List<DockContainer> _conflictContainers = const [];

  String _targetRef(DockImage img) => img.repoTags.isNotEmpty ? img.primaryTag : img.id;

  Future<void> _executeRemove(DockImage img, {required bool force}) async {
    if (_busy || widget.dock.isDeletingImage(img)) return;
    final ref = _targetRef(img);
    setState(() {
      _busy = true;
      _busyMessage = force ? 'Forçando remoção da imagem…' : 'Removendo imagem…';
      _error = null;
      _notice = null;
    });
    try {
      final res = await widget.dock.removeImage(ref, force: force, imageId: img.id);
      if (!mounted) return;
      if (res.isConfirmedDeleted) {
        showToast(context, 'Removed ${img.primaryTag}', kind: ToastKind.success);
        Navigator.of(context).pop();
        return;
      }
      if (res.isUntaggedOnly) {
        setState(() {
          _busy = false;
          _deleteStep = _ImageDeleteStep.none;
          _notice = res.message;
        });
        showToast(context, res.message, kind: ToastKind.success);
        return;
      }
      setState(() {
        _busy = false;
        _deleteStep = _ImageDeleteStep.none;
        _notice = res.message;
      });
    } on DockException catch (e) {
      if (!mounted) return;
      if (e.isConflict && !force) {
        final analysis = widget.dock.analyzeImageConflict(img, e.message);
        if (analysis.blockedByRunning) {
          final refsText = analysis.runningContainers.isNotEmpty
              ? analysis.runningContainers.map((c) => '${c.name} (${c.state})').join(', ')
              : 'container(s) em execução';
          setState(() {
            _busy = false;
            _deleteStep = _ImageDeleteStep.none;
            _conflictContainers = analysis.runningContainers;
            _error =
                'Não é possível remover esta imagem porque ela está sendo usada por $refsText. '
                'Pare e remova os containers em execução antes de excluir a imagem.\n\nDetalhe do daemon: ${e.message}';
          });
          return;
        }
        if (analysis.canOfferForce) {
          final refsText = analysis.stoppedContainers.isNotEmpty
              ? analysis.stoppedContainers.map((c) => '${c.name} (${c.state})').join(', ')
              : 'container(s) parado(s)';
          setState(() {
            _busy = false;
            _conflictContainers = analysis.stoppedContainers;
            _deleteStep = _ImageDeleteStep.confirmForce;
            _error =
                'A exclusão normal falhou (HTTP 409) porque a imagem está referenciada por $refsText.\n\n'
                'Detalhe do daemon: ${e.message}';
          });
          return;
        }
      }
      setState(() {
        _busy = false;
        _deleteStep = _ImageDeleteStep.none;
        _error = e.message;
      });
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _deleteStep = _ImageDeleteStep.none;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    return ListenableBuilder(
      listenable: widget.dock,
      builder: (context, _) {
        final img = widget.dock.images.where((i) => i.id == widget.image.id).firstOrNull ?? widget.image;
        final deletionState = widget.dock.deletionStateForImage(img);
        final deletingInFlight = deletionState?.isInFlight == true;
        final busy = _busy || deletingInFlight;

        final referencing = widget.dock.containersUsingImage(img);
        final runningRefs = [
          for (final c in referencing)
            if (c.isActive || c.isPaused) c,
        ];
        final stoppedRefs = [
          for (final c in referencing)
            if (!c.isActive && !c.isPaused) c,
        ];

        return SheetScaffold(
          title: img.primaryTag,
          kind: SheetKind.list,
          actions: [
            if (_deleteStep != _ImageDeleteStep.none) ...[
              DockHoldConfirmButton(
                label: _deleteStep == _ImageDeleteStep.confirmForce ? 'Forçar exclusão (force=true)' : 'Remover imagem',
                loading: busy,
                loadingLabel: _busyMessage,
                enabled: !busy,
                onConfirmed: () => unawaited(_executeRemove(img, force: _deleteStep == _ImageDeleteStep.confirmForce)),
              ),
              AppButton(
                label: 'Cancel',
                kind: AppButtonKind.secondary,
                expand: true,
                onPressed: busy ? null : () => setState(() => _deleteStep = _ImageDeleteStep.none),
              ),
            ] else
              AppButton(
                label: 'Create container',
                icon: LucideIcons.play,
                expand: true,
                onPressed: busy
                    ? null
                    : () {
                        Navigator.of(context).pop();
                        unawaited(showCreateContainerSheet(context, widget.dock, initialImage: img.primaryTag));
                      },
              ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              StatusStrip(color: ds.textSecondary, title: img.shortId, detail: formatDockBytes(img.sizeBytes)),
              if (busy || deletionState != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: deletionState?.phase == DockDeletionPhase.unknown ? ds.blocked : ds.accent,
                  icon: busy ? null : LucideIcons.clock,
                  title: busy ? (deletionState?.message ?? _busyMessage) : 'Estado da remoção',
                  message: busy ? null : deletionState?.message,
                  trailing: busy
                      ? const BusySpinner()
                      : AppButton(
                          label: 'Atualizar',
                          kind: AppButtonKind.secondary,
                          compact: true,
                          onPressed: () => unawaited(widget.dock.refreshAll()),
                        ),
                ),
              ],
              if (_notice != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: ds.working,
                  icon: LucideIcons.info,
                  title: 'Resultado da operação',
                  message: _notice,
                  trailing: AppButton(
                    label: 'Atualizar',
                    kind: AppButtonKind.secondary,
                    compact: true,
                    onPressed: busy ? null : () => unawaited(widget.dock.refreshAll()),
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: ds.danger,
                  icon: LucideIcons.circleAlert,
                  title: 'Não foi possível excluir a imagem',
                  message: _error,
                ),
              ],
              if (_deleteStep == _ImageDeleteStep.confirmNormal) ...[
                const SizedBox(height: Gap.md),
                StatusPanel(
                  color: ds.danger,
                  icon: LucideIcons.triangleAlert,
                  title: 'Remover ${img.primaryTag}?',
                  message: runningRefs.isNotEmpty
                      ? 'Atenção: há container(s) em execução usando esta imagem (${runningRefs.map((c) => '${c.name} (${c.state})').join(', ')}). '
                            'A exclusão normal será tentada primeiro e pode ser bloqueada.'
                      : stoppedRefs.isNotEmpty
                      ? 'Esta imagem está referenciada por ${stoppedRefs.map((c) => '${c.name} (${c.state})').join(', ')}. '
                            'A exclusão normal (force=false) será tentada primeiro.'
                      : 'Remove esta imagem do armazenamento local de containers.',
                ),
              ],
              if (_deleteStep == _ImageDeleteStep.confirmForce) ...[
                const SizedBox(height: Gap.md),
                StatusPanel(
                  color: ds.danger,
                  icon: LucideIcons.triangleAlert,
                  title: 'Confirmar exclusão forçada (force=true)?',
                  message:
                      'Esta imagem pode estar sendo utilizada por containers '
                      '(${(_conflictContainers.isNotEmpty ? _conflictContainers : stoppedRefs).map((c) => '${c.name} (${c.state})').join(', ')}). '
                      'Deseja forçar a exclusão da imagem mesmo assim?',
                ),
              ],
              if (referencing.isNotEmpty) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: runningRefs.isNotEmpty ? ds.blocked : ds.textTertiary,
                  icon: LucideIcons.box,
                  title: runningRefs.isNotEmpty
                      ? 'Containers em execução utilizam esta imagem'
                      : 'Containers referenciam esta imagem',
                  message: referencing.map((c) => '${c.name} (${c.state})').join('\n'),
                ),
              ],
              const SizedBox(height: Gap.md),
              Wrap(
                spacing: Gap.sm,
                runSpacing: Gap.xs,
                children: [
                  AppChip(
                    label: 'Copy image ID',
                    icon: LucideIcons.copy,
                    onTap: () => copyText(context, img.id, what: 'Image ID copied'),
                  ),
                  AppChip(
                    label: 'Remove',
                    icon: LucideIcons.trash2,
                    tint: ds.dangerText,
                    enabled: !busy,
                    onTap: () => setState(() {
                      _error = null;
                      _notice = null;
                      _deleteStep = _ImageDeleteStep.confirmNormal;
                    }),
                  ),
                ],
              ),
              const SizedBox(height: Gap.lg),
              _MetaLine(label: 'Image ID', value: img.id, mono: true),
              if (img.repoTags.isNotEmpty) _MetaLine(label: 'Tags', value: img.repoTags.join('\n'), mono: true),
              _MetaLine(label: 'Size', value: formatDockBytes(img.sizeBytes)),
              const SizedBox(height: Gap.md),
            ],
          ),
        );
      },
    );
  }
}

/// Opens the Volume Detail sheet with container reference inspection and safe removal.
Future<void> showVolumeDetailSheet(BuildContext context, ThothDockService dock, DockVolume volume) {
  return showAppSheet<void>(
    context,
    builder: (ctx) => _VolumeDetailSheet(dock: dock, volume: volume),
  );
}

class _VolumeDetailSheet extends StatefulWidget {
  const _VolumeDetailSheet({required this.dock, required this.volume});

  final ThothDockService dock;
  final DockVolume volume;

  @override
  State<_VolumeDetailSheet> createState() => _VolumeDetailSheetState();
}

class _VolumeDetailSheetState extends State<_VolumeDetailSheet> {
  bool _busy = false;
  bool _confirming = false;
  String? _error;
  String? _notice;
  List<DockContainer> _conflictContainers = const [];

  Future<void> _executeRemove(DockVolume vol) async {
    if (_busy || widget.dock.isDeletingVolume(vol.name)) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final res = await widget.dock.removeVolume(vol.name);
      if (!mounted) return;
      if (res.isConfirmedDeleted) {
        showToast(context, 'Removed ${vol.name}', kind: ToastKind.success);
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _busy = false;
        _confirming = false;
        _notice = res.message;
      });
    } on DockException catch (e) {
      if (!mounted) return;
      if (e.isConflict) {
        final byMount = widget.dock.containersUsingVolume(vol.name);
        final resolved = byMount.isNotEmpty ? byMount : widget.dock.resolveContainersFromConflictMessage(e.message);
        final listText = resolved.isNotEmpty ? resolved.map((c) => '• ${c.name} (${c.state})').join('\n') : e.message;
        setState(() {
          _busy = false;
          _confirming = false;
          _conflictContainers = resolved;
          _error =
              'Este volume está referenciado por containers e não pode ser removido:\n$listText\n\n'
              'Remova esses containers antes de excluir o volume.';
        });
        return;
      }
      setState(() {
        _busy = false;
        _confirming = false;
        _error = e.message;
      });
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _confirming = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    return ListenableBuilder(
      listenable: widget.dock,
      builder: (context, _) {
        final vol = widget.dock.volumes.where((v) => v.name == widget.volume.name).firstOrNull ?? widget.volume;
        final deletionState = widget.dock.deletionStateForVolume(vol.name);
        final deletingInFlight = deletionState?.isInFlight == true;
        final busy = _busy || deletingInFlight;

        final byMount = widget.dock.containersUsingVolume(vol.name);
        final referencing = byMount.isNotEmpty ? byMount : _conflictContainers;
        final blocked = referencing.isNotEmpty;

        return SheetScaffold(
          title: vol.name,
          kind: SheetKind.list,
          actions: [
            if (_confirming && !blocked) ...[
              DockHoldConfirmButton(
                label: 'Remover volume',
                loading: busy,
                loadingLabel: 'Removendo volume…',
                enabled: !busy,
                onConfirmed: () => unawaited(_executeRemove(vol)),
              ),
              AppButton(
                label: 'Cancel',
                kind: AppButtonKind.secondary,
                expand: true,
                onPressed: busy ? null : () => setState(() => _confirming = false),
              ),
            ],
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              StatusStrip(
                color: blocked ? ds.blocked : ds.textSecondary,
                title: blocked ? 'EM USO' : 'DISPONÍVEL',
                detail: '${vol.driver} · ${vol.scope}',
              ),
              if (blocked) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: ds.blocked,
                  icon: LucideIcons.triangleAlert,
                  title: 'Volume referenciado por containers',
                  message:
                      '${referencing.map((c) => '• ${c.name} (${c.state})').join('\n')}\n\n'
                      'Remova esses containers antes de excluir o volume.',
                ),
              ],
              if (busy || deletionState != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: deletionState?.phase == DockDeletionPhase.unknown ? ds.blocked : ds.accent,
                  icon: busy ? null : LucideIcons.clock,
                  title: busy ? (deletionState?.message ?? 'Removendo volume…') : 'Estado da remoção',
                  message: busy ? null : deletionState?.message,
                  trailing: busy
                      ? const BusySpinner()
                      : AppButton(
                          label: 'Atualizar',
                          kind: AppButtonKind.secondary,
                          compact: true,
                          onPressed: () => unawaited(widget.dock.refreshAll()),
                        ),
                ),
              ],
              if (_notice != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: ds.working,
                  icon: LucideIcons.info,
                  title: 'Resultado da operação',
                  message: _notice,
                  trailing: AppButton(
                    label: 'Atualizar',
                    kind: AppButtonKind.secondary,
                    compact: true,
                    onPressed: busy ? null : () => unawaited(widget.dock.refreshAll()),
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: Gap.sm),
                StatusPanel(
                  color: ds.danger,
                  icon: LucideIcons.circleAlert,
                  title: 'Não foi possível excluir o volume',
                  message: _error,
                ),
              ],
              if (_confirming && !blocked) ...[
                const SizedBox(height: Gap.md),
                StatusPanel(
                  color: ds.danger,
                  icon: LucideIcons.triangleAlert,
                  title: 'Remover volume ${vol.name}?',
                  message: 'Todos os arquivos armazenados neste volume serão apagados permanentemente.',
                ),
              ],
              const SizedBox(height: Gap.md),
              Wrap(
                spacing: Gap.sm,
                runSpacing: Gap.xs,
                children: [
                  AppChip(
                    label: 'Copy mountpoint',
                    icon: LucideIcons.copy,
                    onTap: () => copyText(context, vol.mountpoint, what: 'Mountpoint copied'),
                  ),
                  AppChip(
                    label: 'Remove',
                    icon: LucideIcons.trash2,
                    tint: ds.dangerText,
                    enabled: !busy && !blocked,
                    onTap: () => setState(() {
                      _error = null;
                      _notice = null;
                      _confirming = true;
                    }),
                  ),
                ],
              ),
              const SizedBox(height: Gap.lg),
              _MetaLine(label: 'Driver', value: vol.driver),
              _MetaLine(label: 'Scope', value: vol.scope),
              _MetaLine(label: 'Mountpoint', value: vol.mountpoint, mono: true),
              if (vol.createdAt.isNotEmpty) _MetaLine(label: 'Created at', value: vol.createdAt, mono: true),
              const SizedBox(height: Gap.md),
            ],
          ),
        );
      },
    );
  }
}

class _MetaLine extends StatelessWidget {
  const _MetaLine({required this.label, required this.value, this.mono = false});

  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    return Padding(
      padding: const EdgeInsets.only(bottom: Gap.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: Type.caption.copyWith(color: ds.textMuted)),
          const SizedBox(height: Gap.hair),
          SelectableText(value, style: (mono ? Mono.small : Type.secondary).copyWith(color: ds.text)),
        ],
      ),
    );
  }
}

/// Opens a scrollable container log viewer with live follow and copy support.
Future<void> showContainerLogsSheet(BuildContext context, ThothDockService dock, DockContainer container) {
  return showAppSheet<void>(
    context,
    builder: (ctx) => _ContainerLogsSheet(dock: dock, container: container),
  );
}

class _ContainerLogsSheet extends StatefulWidget {
  const _ContainerLogsSheet({required this.dock, required this.container});

  final ThothDockService dock;
  final DockContainer container;

  @override
  State<_ContainerLogsSheet> createState() => _ContainerLogsSheetState();
}

class _ContainerLogsSheetState extends State<_ContainerLogsSheet> {
  static const _maxChars = 160000;

  final _scrollCtrl = ScrollController();
  StreamSubscription<({String containerId, String text, String? error})>? _sub;
  String _logs = '';
  bool _loading = true;
  bool _following = false;
  bool _timestamps = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _sub = widget.dock.logChunks.listen((chunk) {
      if (chunk.containerId != widget.container.id || !mounted) return;
      if (chunk.error != null) {
        setState(() {
          _following = false;
          _error = chunk.error;
        });
        return;
      }
      if (chunk.text.isEmpty) return;
      setState(() {
        var next = _logs + chunk.text;
        if (next.length > _maxChars) {
          next = next.substring(next.length - _maxChars);
        }
        _logs = next;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollCtrl.hasClients) {
          _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
        }
      });
    });
    unawaited(_loadOnce());
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    if (_following) {
      unawaited(widget.dock.stopLogStream());
    }
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadOnce() async {
    if (_following) {
      await widget.dock.stopLogStream();
    }
    setState(() {
      _loading = true;
      _following = false;
      _error = null;
    });
    try {
      final text = await widget.dock.getContainerLogs(widget.container.id, tail: 300, timestamps: _timestamps);
      if (mounted) {
        setState(() {
          _logs = text;
          _loading = false;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _toggleFollow(bool next) async {
    if (!next) {
      await widget.dock.stopLogStream();
      if (mounted) setState(() => _following = false);
      return;
    }
    setState(() {
      _logs = '';
      _following = true;
      _error = null;
    });
    try {
      await widget.dock.startLogStream(widget.container.id, tail: 200, timestamps: _timestamps);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _following = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    return SheetScaffold(
      title: 'Logs · ${widget.container.name}',
      kind: SheetKind.list,
      actions: [
        AppButton(
          label: 'Copy logs',
          icon: LucideIcons.copy,
          kind: AppButtonKind.secondary,
          expand: true,
          onPressed: _logs.isEmpty ? null : () => copyText(context, _logs, what: 'Logs copied'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: Gap.sm,
            runSpacing: Gap.xs,
            children: [
              AppChip(
                label: _following ? 'Live' : 'Follow',
                icon: LucideIcons.radio,
                selected: _following,
                onTap: () => unawaited(_toggleFollow(!_following)),
              ),
              AppChip(
                label: 'Timestamps',
                icon: LucideIcons.clock,
                selected: _timestamps,
                onTap: () {
                  setState(() => _timestamps = !_timestamps);
                  if (_following) {
                    unawaited(_toggleFollow(true));
                  } else {
                    unawaited(_loadOnce());
                  }
                },
              ),
              AppChip(label: 'Refresh', icon: LucideIcons.refreshCw, onTap: () => unawaited(_loadOnce())),
            ],
          ),
          const SizedBox(height: Gap.md),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: Gap.sm),
              child: StatusPanel(color: ds.danger, icon: LucideIcons.circleAlert, message: _error),
            ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: Gap.lg),
              child: Row(
                children: [
                  BusySpinner(),
                  SizedBox(width: Gap.sm),
                  Text('Reading logs…', style: Type.secondary),
                ],
              ),
            )
          else if (_logs.isEmpty)
            const EmptyState.inline('No log output yet.')
          else
            Container(
              padding: const EdgeInsets.all(Gap.md),
              decoration: BoxDecoration(
                color: ds.fill,
                borderRadius: BorderRadius.circular(Radii.sm),
                border: Border.all(color: ds.hairline),
              ),
              child: SingleChildScrollView(
                controller: _scrollCtrl,
                child: SelectableText(_logs, style: Mono.small.copyWith(color: ds.text)),
              ),
            ),
          const SizedBox(height: Gap.md),
        ],
      ),
    );
  }
}

/// Opens the Create Volume sheet.
Future<void> showCreateVolumeSheet(BuildContext context, ThothDockService dock) {
  return showAppSheet<void>(context, builder: (ctx) => _CreateVolumeSheet(dock: dock));
}

class _CreateVolumeSheet extends StatefulWidget {
  const _CreateVolumeSheet({required this.dock});

  final ThothDockService dock;

  @override
  State<_CreateVolumeSheet> createState() => _CreateVolumeSheetState();
}

class _CreateVolumeSheetState extends State<_CreateVolumeSheet> {
  final _nameCtrl = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final name = _nameCtrl.text.trim();
      final vol = await widget.dock.createVolume(name: name.isEmpty ? null : name);
      if (mounted) {
        showToast(context, 'Volume ${vol.name} created', kind: ToastKind.success);
        Navigator.of(context).pop();
      }
    } on DockException catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.message;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    return SheetScaffold(
      title: 'Create volume',
      kind: SheetKind.form,
      actions: [
        AppButton(
          label: 'Create volume',
          icon: LucideIcons.plus,
          loading: _saving,
          expand: true,
          onPressed: _saving ? null : _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LabeledField(
            label: 'Volume name (optional)',
            controller: _nameCtrl,
            hint: 'e.g. app-data',
            mono: true,
            enabled: !_saving,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => unawaited(_submit()),
          ),
          if (_error != null) ...[
            const SizedBox(height: Gap.sm),
            StatusPanel(color: ds.danger, icon: LucideIcons.circleAlert, message: _error),
          ],
        ],
      ),
    );
  }
}

/// Opens the Create Network sheet.
Future<void> showCreateNetworkSheet(BuildContext context, ThothDockService dock) {
  return showAppSheet<void>(context, builder: (ctx) => _CreateNetworkSheet(dock: dock));
}

class _CreateNetworkSheet extends StatefulWidget {
  const _CreateNetworkSheet({required this.dock});

  final ThothDockService dock;

  @override
  State<_CreateNetworkSheet> createState() => _CreateNetworkSheetState();
}

class _CreateNetworkSheetState extends State<_CreateNetworkSheet> {
  final _nameCtrl = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Enter a network name.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.dock.createNetwork(name);
      if (mounted) {
        showToast(context, 'Network $name created', kind: ToastKind.success);
        Navigator.of(context).pop();
      }
    } on DockException catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.message;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    return SheetScaffold(
      title: 'Create network',
      kind: SheetKind.form,
      actions: [
        AppButton(
          label: 'Create network',
          icon: LucideIcons.plus,
          loading: _saving,
          expand: true,
          onPressed: _saving ? null : _submit,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LabeledField(
            label: 'Network name',
            controller: _nameCtrl,
            hint: 'e.g. dev-net',
            mono: true,
            enabled: !_saving,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => unawaited(_submit()),
          ),
          if (_error != null) ...[
            const SizedBox(height: Gap.sm),
            StatusPanel(color: ds.danger, icon: LucideIcons.circleAlert, message: _error),
          ],
        ],
      ),
    );
  }
}

/// Splits a shell-like command string respecting single and double quotes.
@visibleForTesting
List<String> splitShellArgs(String input) {
  final out = <String>[];
  final cur = StringBuffer();
  var inSingle = false;
  var inDouble = false;
  var escaping = false;
  var hasToken = false;

  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    if (escaping) {
      cur.write(ch);
      escaping = false;
      hasToken = true;
      continue;
    }
    if (ch == r'\' && !inSingle) {
      escaping = true;
      hasToken = true;
      continue;
    }
    if (ch == "'" && !inDouble) {
      inSingle = !inSingle;
      hasToken = true;
      continue;
    }
    if (ch == '"' && !inSingle) {
      inDouble = !inDouble;
      hasToken = true;
      continue;
    }
    if (ch.trim().isEmpty && !inSingle && !inDouble) {
      if (hasToken) {
        out.add(cur.toString());
        cur.clear();
        hasToken = false;
      }
      continue;
    }
    cur.write(ch);
    hasToken = true;
  }
  if (hasToken) out.add(cur.toString());
  return out;
}
