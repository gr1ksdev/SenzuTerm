import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../../data/models/herdr_models.dart';
import '../../../data/models/machine_layout.dart';
import '../../../data/models/machine_profile.dart' show Multiplexer;
import '../../../data/repositories/agent_screens.dart' show AgentView, PaneAgent;
import '../../../data/repositories/agent_session.dart';
import '../../../data/repositories/machine_connection.dart';
import '../../../data/services/local_runtime_service.dart';
import '../../../data/services/thoth_dock_service.dart';
import 'approval_button.dart';
import 'start_mux_button.dart';
import '../../../data/words/place_name.dart';

import 'package:senzu_term/ui/core/kit.dart';

import '../../support/local_runtime_scope.dart';
import '../agents/agent_navigation.dart' show openAgent;
import '../create/machine_actions.dart';
import '../create/management_sheets.dart';
import '../create/new_agent_session_screen.dart';
import '../dock/thoth_dock_screen.dart';
import '../files/files_navigation.dart';
import 'closed_worktrees.dart';
import 'local_tools_sheet.dart';
import 'machine_pane_rows.dart';
import 'machine_removal.dart';
import 'machine_repo_section.dart';

/// Everything running on one machine: workspaces (herdr's order) → tabs
/// (newest first) → panes.
class MachineScreen extends StatelessWidget {
  const MachineScreen({super.key, required this.machine});

  final MachineConnection machine;

  @override
  Widget build(BuildContext context) => ChangeNotifierProvider.value(value: machine, child: const _MachineView());
}

class _MachineView extends StatefulWidget {
  const _MachineView();

  @override
  State<_MachineView> createState() => _MachineViewState();
}

class _MachineViewState extends State<_MachineView> {
  /// Workspaces the person opened or closed by hand. Kept here, not in the
  /// list items, because a virtualized list drops off-screen item state.
  final _toggled = <String, bool>{};

  /// Workspaces whose pane list was lifted past the cap.
  final _showAll = <String>{};

  /// Open by default when something here needs a look, or when there is little
  /// to scroll. [key] is a workspace id or a repo key.
  bool _isOpen(String key, AgentStatus status, int sections) =>
      _toggled[key] ?? (sections <= 4 || status == AgentStatus.blocked || status == AgentStatus.done);

  /// Removes the machine and leaves: a removed machine has no screen to stay on.
  Future<void> _remove(BuildContext context, MachineConnection machine) async {
    final navigator = Navigator.of(context);
    final removed = await confirmRemoveMachine(context, machine.profile);
    if (removed && navigator.mounted) navigator.pop();
  }

  @override
  void initState() {
    super.initState();
    // Branches are decoration read once on arrival and on pull-to-refresh: no
    // timer, no subscription.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(context.read<MachineConnection>().loadBranches(every: true));
    });
  }

  Future<void> _openLocalTerminal(MachineConnection machine) async {
    try {
      final ws = machine.snapshot.workspaces.firstOrNull;
      final String paneId;
      if (ws != null) {
        final res = await MachineActions(machine).newTab(ws);
        if (res.error case final err?) {
          if (mounted) showToast(context, err, kind: ToastKind.failed);
          return;
        }
        paneId = res.paneId!;
      } else {
        final created = await machine.api.createWorkspace();
        unawaited(machine.refresh());
        paneId = created.rootPaneId;
      }
      if (!mounted) return;
      await openAgent(context, PaneAgent(machine.profile.id, paneId), view: AgentView.terminal);
    } on Object catch (e) {
      if (mounted) showToast(context, '$e', kind: ToastKind.failed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    final machine = context.watch<MachineConnection>();
    final isLocal = machine.profile.isLocal;
    final isLocalDebian = machine.profile.isLocalDebian;
    final localRuntime = isLocal ? localRuntimeOf(context, machine.profile.id, watch: true) : null;
    final localState = localRuntime?.state;
    final dock = isLocalDebian ? context.watch<ThothDockService?>() : null;
    final hasAgentSessions = context.watch<AgentSessions?>() != null;
    final snap = machine.snapshot;
    final items = machineLayout(snap, machine.places, machine.keeperPanes.keys.toSet());
    final state = machine.state;
    final approval = machine.approvalUrl;

    final loud = state == LinkState.attention || state == LinkState.approval;
    final defaultArchLabel = machine.profile.isLocalArch ? 'Arch Linux ARM64' : 'Debian 13 ARM64';
    final localMeta = localState == null
        ? defaultArchLabel
        : localState.isDownloading
        ? '${localState.message.isNotEmpty ? localState.message : 'Downloading'} (${localState.downloadPercent}%)'
        : localState.running
        ? '${localState.message} (${localState.percent}%)'
        : localState.ready
        ? localState.archLabel
        : localState.needsDownload
        ? 'Download required'
        : localState.condition;
    final subtitle = Row(
      children: [
        LinkDot(state: state),
        const SizedBox(width: Gap.sm),
        Expanded(
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: state.label,
                  style: Type.secondary.copyWith(color: loud ? ds.blockedText : ds.textSecondary),
                ),
                if (isLocal)
                  TextSpan(
                    text: ' · $localMeta',
                    style: Type.secondary.copyWith(color: ds.textMuted),
                  )
                else if (snap.version.isNotEmpty)
                  TextSpan(
                    text: ' · ${machine.profile.backend.label} ${snap.version}',
                    style: Type.secondary.copyWith(color: ds.textMuted),
                  ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Type.secondary,
          ),
        ),
      ],
    );

    return Scaffold(
      backgroundColor: ds.bg,
      body: AppRefresh(
        onRefresh: () async {
          if (machine.isLive) {
            await machine.refresh();
            unawaited(machine.loadBranches(every: true));
          } else {
            machine.retry();
          }
        },
        edgeOffset: SliverLargeTitle.extent(context, hasSubtitle: true),
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverLargeTitle.back(
              title: machine.profile.label,
              subtitle: subtitle,
              actions: [
                if (isLocal && localRuntime != null)
                  CircleButton(
                    icon: LucideIcons.wrench,
                    tooltip: 'Runtime & tools',
                    onPressed: () =>
                        unawaited(showLocalToolsSheet(context, machine: machine, runtime: localRuntime, dock: dock)),
                  ),
                if (isLocalDebian && dock != null)
                  CircleButton(
                    icon: LucideIcons.box,
                    tooltip: 'Containers',
                    onPressed: () => unawaited(openThothDock(context, machine: machine)),
                  ),
                if (machineSupportsFiles(machine))
                  CircleButton(
                    icon: HerdrIcons.folder,
                    tooltip: 'Browse files',
                    onPressed: () => openFileBrowser(context, machine, startDir: isLocal ? localState?.homePath : null),
                  ),
                if (isLocal && hasAgentSessions)
                  CircleButton(
                    icon: HerdrIcons.agents,
                    tooltip: 'Start agent session',
                    onPressed: machine.isLive && localState?.ready != false
                        ? () => unawaited(openNewAgentSession(context, machine: machine))
                        : null,
                  ),
                CircleButton(
                  icon: LucideIcons.plus,
                  tooltip: isLocal ? 'New local terminal' : 'New agent session',
                  onPressed: isLocal
                      ? (machine.isLive && localState?.ready != false
                            ? () => unawaited(_openLocalTerminal(machine))
                            : null)
                      : (machine.isLive ? () => unawaited(openNewAgentSession(context, machine: machine)) : null),
                ),
              ],
            ),
            if (isLocalDebian && dock != null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.xs, Gap.gutter, Gap.xs),
                  child: StatusStrip(
                    color: dock.status.isRunning
                        ? ds.done
                        : dock.status.isStarting
                        ? ds.working
                        : ds.textTertiary,
                    leading: Icon(
                      LucideIcons.box,
                      size: IconSize.bar,
                      color: dock.status.isRunning ? ds.done : ds.textSecondary,
                    ),
                    title: 'Containers · ${dock.status.status.label}',
                    detail: dock.status.isRunning
                        ? '${dock.runningContainerCount} running · ${dock.images.length} images'
                        : 'Rootless containers',
                    action: AppButton(
                      label: 'Open',
                      kind: AppButtonKind.secondary,
                      compact: true,
                      onPressed: () => unawaited(openThothDock(context, machine: machine)),
                    ),
                    onTap: () => unawaited(openThothDock(context, machine: machine)),
                  ),
                ),
              ),
            if (isLocal && localState != null && !localState.ready)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.xs, Gap.gutter, Gap.xs),
                  child: _buildLocalSetupPanel(ds, localRuntime!, localState),
                ),
              ),
            if (machine.muxDown)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.xs, Gap.gutter, Gap.xs),
                  child: StatusPanel(
                    color: state.color(ds),
                    icon: LucideIcons.serverCrash,
                    message:
                        '${machine.profile.backend.label} isn’t running on this machine. Start it to bring the agents back.',
                    trailing: StartMuxButton(machine: machine),
                  ),
                ),
              )
            else if (machine.error != null && !machine.isLive)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.xs, Gap.gutter, Gap.xs),
                  child: StatusPanel(
                    color: state.color(ds),
                    icon: LucideIcons.cloudOff,
                    message: machine.error,
                    // A changed host key is not cured by trying again: the way out is Remove, under
                    // the whole sentence (it says when to use it, and must not be cut to make room).
                    messageMaxLines: hostKeyChanged(machine) ? null : 3,
                    trailing: hostKeyChanged(machine)
                        ? null
                        : AppButton(
                            label: 'Retry',
                            kind: AppButtonKind.secondary,
                            compact: true,
                            onPressed: machine.retry,
                          ),
                    footer: hostKeyChanged(machine)
                        ? Align(
                            alignment: Alignment.centerLeft,
                            child: AppButton(
                              label: 'Remove',
                              kind: AppButtonKind.secondary,
                              compact: true,
                              onPressed: () => unawaited(_remove(context, machine)),
                            ),
                          )
                        : null,
                  ),
                ),
              ),
            if (approval != null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.xs, Gap.gutter, Gap.xs),
                  child: StatusPanel(
                    color: ds.blocked,
                    icon: LucideIcons.shieldCheck,
                    title: 'Approve this sign-in',
                    message: 'Tailscale needs you to approve this sign-in.',
                    footer: Align(
                      alignment: Alignment.centerLeft,
                      child: ApprovalButton(url: approval),
                    ),
                  ),
                ),
              ),
            if (snap.workspaces.isEmpty && machine.isLive)
              SliverFillRemaining(
                hasScrollBody: false,
                child: isLocal
                    ? EmptyState(
                        icon: LucideIcons.squareTerminal,
                        title: machine.profile.label,
                        message: 'Open an interactive $defaultArchLabel shell session.',
                        action: localState?.ready != false
                            ? AppButton(
                                label:
                                    'Open ${localState?.shortName ?? (machine.profile.isLocalArch ? 'Arch Linux' : 'Debian')} Terminal',
                                icon: LucideIcons.terminal,
                                onPressed: () => unawaited(_openLocalTerminal(machine)),
                              )
                            : null,
                      )
                    : EmptyState(
                        title: 'No workspaces',
                        message: machine.profile.backend == Multiplexer.rex
                            ? 'Start an agent in rex and it will show up here.'
                            : 'Create a workspace in herdr and it will show up here.',
                      ),
              )
            else
              SliverList.builder(
                itemCount: items.length,
                itemBuilder: (_, i) => switch (items[i]) {
                  WorkspaceItem(:final workspace, :final panes) => _WorkspaceSection(
                    key: ValueKey(workspace.id),
                    machine: machine,
                    workspace: workspace,
                    panes: panes,
                    open: _isOpen(workspace.id, workspace.status, items.length),
                    showAll: _showAll.contains(workspace.id),
                    onToggle: () =>
                        setState(() => _toggled[workspace.id] = !_isOpen(workspace.id, workspace.status, items.length)),
                    onShowAll: () => setState(() => _showAll.add(workspace.id)),
                  ),
                  final RepoItem repo => MachineRepoSection(
                    key: ValueKey(repo.group.repoKey),
                    machine: machine,
                    item: repo,
                    open: _isOpen(repo.group.repoKey, repo.status, items.length),
                    onToggle: () => setState(
                      () => _toggled[repo.group.repoKey] = !_isOpen(repo.group.repoKey, repo.status, items.length),
                    ),
                    showAll: _showAll.contains,
                    onShowAll: (id) => setState(() => _showAll.add(id)),
                  ),
                },
              ),
            SliverToBoxAdapter(child: SizedBox(height: Gap.xxl + MediaQuery.paddingOf(context).bottom)),
          ],
        ),
      ),
    );
  }

  Widget _buildLocalSetupPanel(Ds ds, LocalRuntimeService runtime, LocalRuntimeState state) {
    if (state.running) {
      final downloading = state.isDownloading;
      final pct = downloading ? state.downloadPercent : state.percent;
      return StatusPanel(
        color: ds.accent,
        icon: downloading ? LucideIcons.download : LucideIcons.terminal,
        title: state.message.isNotEmpty
            ? state.message
            : (downloading ? 'Downloading ${state.shortName}…' : 'Preparing ${state.shortName}…'),
        message: downloading
            ? '$pct%${state.downloadSizeMb > 0 ? ' · ~${state.downloadSizeMb} MB' : ''}'
            : '${state.percent}% · ${state.entries} files',
        footer: ProgressLine(fraction: pct.clamp(0, 100) / 100.0),
      );
    }
    if (state.needsDownload && !state.failed && !state.needsAttention) {
      final host = Uri.tryParse(state.imageSourceUrl)?.host;
      final hostLabel = (host != null && host.isNotEmpty) ? host : 'github.com';
      final sizeLabel = state.downloadSizeMb > 0 ? '~${state.downloadSizeMb} MB' : 'compressed archive';
      return StatusPanel(
        color: ds.textSecondary,
        icon: LucideIcons.download,
        title: '${state.shortName} download required',
        message: 'Download ${state.distroName} rootfs ($sizeLabel) from GitHub Releases ($hostLabel).',
        trailing: AppButton(
          label: 'Download',
          icon: LucideIcons.download,
          compact: true,
          onPressed: () => unawaited(runtime.initializeRuntime()),
        ),
      );
    }
    return StatusPanel(
      color: state.failed || state.needsAttention ? ds.danger : ds.accent,
      icon: LucideIcons.terminal,
      title: '${state.shortName} setup',
      message: state.error ?? state.message,
      trailing: AppButton(
        label: state.needsDownload ? 'Retry download' : 'Retry',
        kind: AppButtonKind.secondary,
        compact: true,
        onPressed: () => unawaited(runtime.initializeRuntime()),
      ),
    );
  }
}

class _WorkspaceSection extends StatelessWidget {
  const _WorkspaceSection({
    super.key,
    required this.machine,
    required this.workspace,
    required this.panes,
    required this.open,
    required this.showAll,
    required this.onToggle,
    required this.onShowAll,
  });

  final MachineConnection machine;
  final Workspace workspace;
  final List<PaneEntry> panes;
  final bool open;
  final bool showAll;
  final VoidCallback onToggle;
  final VoidCallback onShowAll;

  @override
  Widget build(BuildContext context) {
    final live = machine.isLive;
    final place = machine.places.ofWorkspace(workspace.id);

    // These are row descriptions only: [Collapse] builds nothing for a
    // workspace that is closed.
    final rows = machinePaneRows(
      machine: machine,
      entries: panes,
      showAll: showAll,
      onShowAll: onShowAll,
      folderOf: (pane) => placeName(machine.places, pane.cwd),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionLabel(
          label: workspace.label.isEmpty ? workspace.id : workspace.label,
          // The rows listed, not herdr's count: sessions placed under a
          // checkout elsewhere are not in this list.
          count: panes.length,
          expanded: open,
          onTap: onToggle,
          leading: StatusGlyph(status: workspace.status, size: IconSize.inline, dim: !live),
          // Nudged right so the dots line up with the chevrons of the rows below;
          // the hit box moves with them.
          trailing: Transform.translate(
            offset: const Offset(machineDotsNudge, 0),
            child: CircleButton(
              icon: LucideIcons.ellipsis,
              tooltip: 'Workspace actions',
              filled: false,
              size: CircleButton.compact,
              onPressed: live ? () => showWorkspaceActions(context, machine, workspace) : null,
            ),
          ),
        ),
        Collapse(
          open: open,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              RowColumn(rows: rows),
              if (place != null) ClosedWorktreesRow(machine: machine, repoKey: place.repoKey, repoName: place.repoName),
            ],
          ),
        ),
      ],
    );
  }
}
