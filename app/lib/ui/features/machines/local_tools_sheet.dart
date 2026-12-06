import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import 'package:senzu_term/ui/core/kit.dart';

import '../../../data/repositories/agent_screens.dart' show AgentView, PaneAgent;
import '../../../data/repositories/app_settings.dart';
import '../../../data/repositories/machine_connection.dart';
import '../../../data/services/local_herdr_transport.dart';
import '../../../data/services/local_runtime_service.dart';
import '../../../data/services/local_runtime_tools.dart';
import '../../../data/services/thoth_dock_service.dart';
import '../agents/agent_navigation.dart' show openAgent;
import '../create/machine_actions.dart';

/// Opens the local Debian 13 runtime diagnostics, tool provisioning,
/// screen-awake toggle, and recovery actions sheet.
Future<void> showLocalToolsSheet(
  BuildContext context, {
  required MachineConnection machine,
  required LocalRuntimeService runtime,
  ThothDockService? dock,
}) {
  return showAppSheet<void>(
    context,
    builder: (_) => _LocalToolsSheet(machine: machine, runtime: runtime, dock: dock),
  );
}

class _LocalToolsSheet extends StatefulWidget {
  const _LocalToolsSheet({required this.machine, required this.runtime, this.dock});

  final MachineConnection machine;
  final LocalRuntimeService runtime;
  final ThothDockService? dock;

  @override
  State<_LocalToolsSheet> createState() => _LocalToolsSheetState();
}

class _LocalToolsSheetState extends State<_LocalToolsSheet> {
  LocalToolsReport? _report;
  bool _probing = true;
  bool _busy = false;
  String? _probeError;

  @override
  void initState() {
    super.initState();
    unawaited(_probe());
  }

  Future<void> _probe() async {
    final transport = widget.machine.api.transport;
    if (transport is! LocalHerdrTransport) {
      if (mounted) {
        setState(() {
          _probing = false;
          _probeError = 'Local transport unavailable.';
        });
      }
      return;
    }
    if (!_probing || _probeError != null) {
      setState(() {
        _probing = true;
        _probeError = null;
      });
    }
    try {
      await widget.runtime.refreshState();
      if (!widget.runtime.state.ready) {
        if (mounted) {
          setState(() {
            _probing = false;
            _probeError = '${widget.runtime.state.shortName} runtime isn’t ready yet.';
          });
        }
        return;
      }
      final report = await LocalRuntimeTools.probe(transport);
      if (mounted) {
        setState(() {
          _report = report;
          _probing = false;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _probing = false;
          _probeError = '$e';
        });
      }
    }
  }

  Future<void> _installMissingBase() async {
    final report = _report;
    if (report == null) return;
    final missingNames = [for (final t in report.missingBaseTools) t.name];
    final cmd = LocalRuntimeTools.installCommand(missingNames, packageManager: widget.runtime.state.packageManager);
    if (cmd == null) return;
    setState(() => _busy = true);
    try {
      final ws = widget.machine.snapshot.workspaces.firstOrNull;
      final String paneId;
      if (ws != null) {
        final res = await MachineActions(widget.machine).newTab(ws);
        if (res.error case final err?) {
          if (mounted) showToast(context, err, kind: ToastKind.failed);
          return;
        }
        paneId = res.paneId!;
      } else {
        final created = await widget.machine.api.createWorkspace();
        unawaited(widget.machine.refresh());
        paneId = created.rootPaneId;
      }
      await widget.machine.api.sendLine(paneId, cmd);
      if (!mounted) return;
      Navigator.of(context).pop();
      await openAgent(context, PaneAgent(widget.machine.profile.id, paneId), view: AgentView.terminal);
    } on Object catch (e) {
      if (mounted) showToast(context, '$e', kind: ToastKind.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restoreSessions() async {
    setState(() => _busy = true);
    try {
      await widget.runtime.restoreSavedSessions();
      await widget.machine.refresh();
      if (mounted) {
        showToast(context, 'Previous terminal tabs restored', kind: ToastKind.success);
        Navigator.of(context).pop();
      }
    } on Object catch (e) {
      if (mounted) showToast(context, '$e', kind: ToastKind.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _shutdownRuntime() async {
    setState(() => _busy = true);
    try {
      if (widget.dock?.status.isRunning == true) {
        await widget.dock!.stopDaemon();
      }
      await widget.runtime.shutdownRuntime();
      await widget.machine.refresh();
      if (mounted) {
        showToast(context, 'Background runtime stopped', kind: ToastKind.success);
        Navigator.of(context).pop();
      }
    } on Object catch (e) {
      if (mounted) showToast(context, '$e', kind: ToastKind.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmReinstall() async {
    final s = widget.runtime.state;
    final ok = await showConfirmSheet(
      context,
      title: 'Reinstall ${s.shortName}?',
      message: s.needsDownload
          ? 'Stops running local terminals and re-downloads & extracts ${s.shortName} while keeping ${s.homePath}.'
          : 'Stops running local terminals and re-extracts the ${s.shortName} system while keeping ${s.homePath}.',
      confirmLabel: 'Reinstall',
      hold: true,
    );
    if (!ok || !mounted) return;
    await widget.runtime.requestReset();
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    final appSettings = context.watch<AppSettings?>();
    return ListenableBuilder(
      listenable: widget.runtime,
      builder: (context, _) {
        final state = widget.runtime.state;
        final missingBase = _report?.missingBaseTools ?? const <LocalToolStatus>[];
        return SheetScaffold(
          title: 'Runtime & tools',
          kind: SheetKind.list,
          actions: [
            if (state.needsDownload && !state.ready && !state.running)
              AppButton(
                label: 'Download ${state.shortName}',
                icon: LucideIcons.download,
                loading: _busy,
                expand: true,
                onPressed: _busy ? null : () => unawaited(widget.runtime.initializeRuntime()),
              )
            else if (missingBase.isNotEmpty)
              AppButton(
                label: 'Install ${missingBase.map((t) => t.name).join(', ')}',
                icon: LucideIcons.download,
                loading: _busy,
                expand: true,
                onPressed: _busy ? null : _installMissingBase,
              )
            else if (state.savedSessionCount > 0 && state.activeSessionCount == 0)
              AppButton(
                label: 'Restore ${state.savedSessionCount} saved tab${state.savedSessionCount == 1 ? '' : 's'}',
                icon: LucideIcons.history,
                loading: _busy,
                expand: true,
                onPressed: _busy ? null : _restoreSessions,
              ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              StatusStrip(
                color: state.ready ? ds.done : (state.failed ? ds.danger : ds.working),
                leading: Icon(LucideIcons.cpu, size: IconSize.bar, color: state.ready ? ds.done : ds.textSecondary),
                title: state.ready ? '${state.archLabel} · Ready' : '${state.shortName} · ${state.condition}',
                detail: [
                  if (state.imageVersion.isNotEmpty) state.imageVersion,
                  '${state.activeSessionCount} active pane${state.activeSessionCount == 1 ? '' : 's'}',
                  if (state.freeStorageMb > 0) '${state.freeStorageMb} MB free',
                ].join(' · '),
                action: CircleButton(
                  icon: LucideIcons.refreshCw,
                  tooltip: 'Refresh status',
                  size: CircleButton.compact,
                  onPressed: _probing ? null : () => unawaited(_probe()),
                ),
              ),
              if (appSettings != null) ...[
                const SizedBox(height: Gap.sm),
                SwitchRow(
                  title: 'Keep screen awake',
                  subtitle: 'Keep the display on while SenzuTerm is in front.',
                  value: appSettings.keepScreenAwake,
                  onChanged: (next) => unawaited(appSettings.setKeepScreenAwake(next)),
                ),
              ],
              const SizedBox(height: Gap.md),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Gap.lg),
                child: Text('Installed tools', style: Type.labelStrong.copyWith(color: ds.textSecondary)),
              ),
              const SizedBox(height: Gap.xs),
              if (_probing)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Gap.lg, vertical: Gap.md),
                  child: Row(
                    children: [
                      const BusySpinner(),
                      const SizedBox(width: Gap.sm),
                      Expanded(child: Text('Checking ${state.shortName} tools & agent CLIs…', style: Type.secondary)),
                    ],
                  ),
                )
              else if (_probeError != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Gap.lg),
                  child: StatusPanel(
                    color: ds.danger,
                    icon: LucideIcons.circleAlert,
                    title: 'Couldn’t inspect tools',
                    message: _probeError,
                  ),
                )
              else if (_report != null)
                for (var i = 0; i < _report!.tools.length; i++) ...[
                  _ToolRow(tool: _report!.tools[i]),
                  if (i < _report!.tools.length - 1) Hairline(indent: ListRow.textIndent()),
                ],
              const SizedBox(height: Gap.md),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Gap.lg),
                child: Wrap(
                  spacing: Gap.sm,
                  runSpacing: Gap.xs,
                  children: [
                    if (state.activeSessionCount > 0 || (widget.dock?.status.isRunning == true && !state.isArch))
                      AppChip(
                        label: 'Stop background runtime',
                        icon: LucideIcons.powerOff,
                        tint: ds.dangerText,
                        enabled: !_busy,
                        onTap: () => unawaited(_shutdownRuntime()),
                      ),
                    AppChip(
                      label: 'Reinstall ${state.shortName} (keep /home)',
                      icon: LucideIcons.rotateCcw,
                      tint: ds.dangerText,
                      enabled: !_busy,
                      onTap: () => unawaited(_confirmReinstall()),
                    ),
                  ],
                ),
              ),
              SizedBox(height: MediaQuery.paddingOf(context).bottom + Gap.md),
            ],
          ),
        );
      },
    );
  }
}

class _ToolRow extends StatelessWidget {
  const _ToolRow({required this.tool});

  final LocalToolStatus tool;

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    final detail = tool.available
        ? (tool.version.isNotEmpty ? '${tool.purpose} · ${tool.version}' : tool.purpose)
        : '${tool.purpose} · not installed';
    return ListRow(
      leading: Icon(
        tool.available ? LucideIcons.circleCheck : (tool.isBase ? LucideIcons.triangleAlert : LucideIcons.circle),
        size: IconSize.lead,
        color: tool.available ? ds.done : (tool.isBase ? ds.blocked : ds.textTertiary),
      ),
      title: tool.name,
      subtitle: detail,
      dim: !tool.available,
    );
  }
}
