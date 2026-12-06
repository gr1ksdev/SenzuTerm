import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import 'package:senzu_term/ui/core/kit.dart';

import '../../../data/repositories/machine_connection.dart';
import '../../../data/services/thoth_dock_service.dart';
import 'thoth_dock_sheets.dart';

enum _DockTab { containers, images, volumes, networks }

/// Pushes the local ThothDock container, image, volume, and network manager.
Future<void> openThothDock(BuildContext context, {MachineConnection? machine}) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => ThothDockScreen(machine: machine)),
  );
}

class ThothDockScreen extends StatefulWidget {
  const ThothDockScreen({super.key, this.machine});

  final MachineConnection? machine;

  @override
  State<ThothDockScreen> createState() => _ThothDockScreenState();
}

class _ThothDockScreenState extends State<ThothDockScreen> {
  _DockTab _tab = _DockTab.containers;
  bool _togglingEngine = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final dock = context.read<ThothDockService?>();
      if (dock != null) {
        unawaited(_refreshSafe(dock));
      }
    });
  }

  Future<void> _refreshSafe(ThothDockService dock) async {
    try {
      final snap = await dock.refreshStatus();
      if (snap.isRunning) {
        await dock.refreshAll();
      }
    } on DockException catch (e) {
      if (mounted) showToast(context, e.message, kind: ToastKind.failed);
    } on Object {
      // Handled via status banner.
    }
  }

  Future<void> _toggleEngine(ThothDockService dock, bool start) async {
    setState(() => _togglingEngine = true);
    try {
      if (start) {
        await dock.startDaemon();
      } else {
        await dock.stopDaemon();
      }
    } on DockException catch (e) {
      if (mounted) showToast(context, e.message, kind: ToastKind.failed);
    } on Object catch (e) {
      if (mounted) showToast(context, '$e', kind: ToastKind.failed);
    } finally {
      if (mounted) setState(() => _togglingEngine = false);
    }
  }

  void _onPrimaryAdd(BuildContext context, ThothDockService dock) {
    switch (_tab) {
      case _DockTab.containers:
        unawaited(showCreateContainerSheet(context, dock));
      case _DockTab.images:
        unawaited(showPullImageSheet(context, dock));
      case _DockTab.volumes:
        unawaited(showCreateVolumeSheet(context, dock));
      case _DockTab.networks:
        unawaited(showCreateNetworkSheet(context, dock));
    }
  }

  String _addTooltip() => switch (_tab) {
    _DockTab.containers => 'Create container',
    _DockTab.images => 'Pull image',
    _DockTab.volumes => 'Create volume',
    _DockTab.networks => 'Create network',
  };

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    final dock = context.watch<ThothDockService?>();

    if (dock == null) {
      return Scaffold(
        backgroundColor: ds.bg,
        body: CustomScrollView(
          slivers: [
            const SliverLargeTitle.back(title: 'Containers'),
            const SliverFillRemaining(
              hasScrollBody: false,
              child: EmptyState(
                icon: LucideIcons.box,
                title: 'Containers unavailable',
                message: 'Local containers run on Android ARM64 builds with Debian 13 ready.',
              ),
            ),
          ],
        ),
      );
    }

    final status = dock.status;
    final running = status.isRunning;
    final starting = status.isStarting;
    final statusColor = running
        ? ds.done
        : starting
        ? ds.working
        : status.status == DockEngineStatus.unavailable || status.status == DockEngineStatus.absent
        ? ds.danger
        : ds.textTertiary;

    final subtitleText = running
        ? '${dock.runningContainerCount} running · ${dock.containers.length} total · ${dock.images.length} images'
        : '${status.status.label} · Debian 13 ARM64';

    final tabBar = Padding(
      padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.xs, Gap.gutter, Gap.xs),
      child: Segmented<_DockTab>(
        value: _tab,
        onChanged: (next) => setState(() => _tab = next),
        options: [
          SegmentOption(_DockTab.containers, 'Containers', count: dock.containers.length),
          SegmentOption(_DockTab.images, 'Images', count: dock.images.length),
          SegmentOption(_DockTab.volumes, 'Volumes', count: dock.volumes.length),
          SegmentOption(_DockTab.networks, 'Networks', count: dock.networks.length),
        ],
      ),
    );

    return Scaffold(
      backgroundColor: ds.bg,
      body: AppRefresh(
        onRefresh: () => _refreshSafe(dock),
        edgeOffset: SliverLargeTitle.extent(context, hasSubtitle: true, bottomHeight: kMinTap + Gap.sm),
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverLargeTitle.back(
              title: 'Containers',
              subtitle: Text(
                subtitleText,
                style: Type.secondary.copyWith(color: ds.textSecondary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              bottom: tabBar,
              bottomHeight: kMinTap + Gap.sm,
              actions: [
                CircleButton(
                  icon: LucideIcons.refreshCw,
                  tooltip: 'Refresh containers',
                  onPressed: () => unawaited(_refreshSafe(dock)),
                ),
                CircleButton(
                  icon: LucideIcons.plus,
                  tooltip: _addTooltip(),
                  onPressed: running ? () => _onPrimaryAdd(context, dock) : null,
                ),
              ],
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.xs, Gap.gutter, Gap.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    StatusStrip(
                      color: statusColor,
                      leading: Icon(
                        running ? LucideIcons.box : LucideIcons.power,
                        size: IconSize.bar,
                        color: statusColor,
                      ),
                      title: status.version.isNotEmpty
                          ? '${status.status.label} · v${status.version}'
                          : status.status.label,
                      detail: status.apiVersion.isNotEmpty
                          ? 'API ${status.apiVersion} · ${status.os}/${status.arch}'
                          : (!status.rootfsReady ? 'Prepare Debian 13 first' : 'Local Unix socket'),
                      action: status.bundled && status.rootfsReady
                          ? AppButton(
                              label: running || starting ? 'Stop' : 'Start',
                              kind: running || starting ? AppButtonKind.secondary : AppButtonKind.primary,
                              compact: true,
                              loading: _togglingEngine,
                              onPressed: _togglingEngine ? null : () => unawaited(_toggleEngine(dock, !running && !starting)),
                            )
                          : null,
                    ),
                    if (status.guard case final guard? when guard.isWarning) ...[
                      const SizedBox(height: Gap.sm),
                      StatusPanel(
                        color: ds.blocked,
                        icon: LucideIcons.triangleAlert,
                        title: 'Android process guard',
                        message: guard.message,
                        messageMaxLines: 4,
                      ),
                    ],
                    if (dock.pullProgress case final pull? when !pull.done) ...[
                      const SizedBox(height: Gap.sm),
                      StatusPanel(
                        color: pull.error != null ? ds.danger : ds.accent,
                        icon: pull.error != null ? LucideIcons.circleAlert : LucideIcons.download,
                        title: pull.error != null ? 'Pull failed · ${pull.reference}' : 'Pulling ${pull.reference}',
                        message: pull.status,
                        messageMaxLines: 3,
                        footer: pull.error == null && pull.fraction != null
                            ? ProgressLine(fraction: pull.fraction!)
                            : null,
                        trailing: pull.error != null
                            ? AppButton(
                                label: 'Dismiss',
                                kind: AppButtonKind.secondary,
                                compact: true,
                                onPressed: dock.clearPullProgress,
                              )
                            : null,
                      ),
                    ],
                    if (dock.lastError != null && running) ...[
                      const SizedBox(height: Gap.sm),
                      StatusPanel(
                        color: ds.danger,
                        icon: LucideIcons.circleAlert,
                        message: dock.lastError,
                        messageMaxLines: 3,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (!running)
              SliverFillRemaining(
                hasScrollBody: false,
                child: EmptyState(
                  icon: LucideIcons.box,
                  title: starting ? 'Starting container engine…' : 'Container engine isn’t running',
                  message: status.rootfsReady
                      ? 'Start the container engine to pull OCI images, run rootless containers, and use docker in the terminal.'
                      : 'Finish preparing the Debian 13 runtime before starting containers.',
                  action: status.bundled && status.rootfsReady && !starting
                      ? AppButton(
                          label: 'Start engine',
                          icon: LucideIcons.play,
                          loading: _togglingEngine,
                          onPressed: _togglingEngine ? null : () => unawaited(_toggleEngine(dock, true)),
                        )
                      : null,
                ),
              )
            else ...[
              ..._buildTabSlivers(context, dock),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.lg, Gap.gutter, Gap.sm),
                  child: StatusPanel(
                    color: ds.textTertiary,
                    icon: LucideIcons.info,
                    title: 'Rootless PRoot engine',
                    message:
                        'Containers run inside rootless PRoot/bwrap without kernel namespaces or cgroups. '
                        'CPU/RAM stats aren’t reported and published ports bind on 127.0.0.1.',
                  ),
                ),
              ),
            ],
            SliverToBoxAdapter(child: SizedBox(height: Gap.xxl + MediaQuery.paddingOf(context).bottom)),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildTabSlivers(BuildContext context, ThothDockService dock) {
    return switch (_tab) {
      _DockTab.containers => _containersSlivers(context, dock),
      _DockTab.images => _imagesSlivers(context, dock),
      _DockTab.volumes => _volumesSlivers(context, dock),
      _DockTab.networks => _networksSlivers(context, dock),
    };
  }

  List<Widget> _containersSlivers(BuildContext context, ThothDockService dock) {
    final ds = context.ds;
    final containers = dock.containers;
    if (containers.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: EmptyState(
            icon: LucideIcons.box,
            title: 'No containers yet',
            message: 'Create a container from a local image or pull one from Docker Hub.',
            action: AppButton(
              label: dock.images.isEmpty ? 'Pull an image' : 'Create container',
              icon: dock.images.isEmpty ? LucideIcons.download : LucideIcons.plus,
              onPressed: () => dock.images.isEmpty
                  ? unawaited(showPullImageSheet(context, dock))
                  : unawaited(showCreateContainerSheet(context, dock)),
            ),
          ),
        ),
      ];
    }
    final stoppedCount = containers.where((c) => c.isStopped).length;
    return [
      if (stoppedCount > 0)
        SliverToBoxAdapter(
          child: SectionLabel(
            label: 'Containers',
            count: containers.length,
            trailing: TextAction(
              label: 'Prune stopped',
              onTap: () => unawaited(_pruneContainers(context, dock)),
            ),
          ),
        ),
      SliverList.builder(
        itemCount: containers.length,
        itemBuilder: (ctx, i) {
          final c = containers[i];
          final delState = dock.deletionStateForContainer(c.id);
          final portsSummary = c.ports.map((p) => p.label).join(', ');
          final extra = [
            if (delState != null) delState.message,
            if (portsSummary.isNotEmpty) portsSummary,
            if (c.mounts.isNotEmpty) '${c.mounts.length} mount${c.mounts.length == 1 ? '' : 's'}',
            if (c.command.isNotEmpty && portsSummary.isEmpty && c.mounts.isEmpty) c.command,
          ].join(' · ');

          final Widget leading = c.isRemoving || (delState?.isInFlight == true)
              ? const BusySpinner()
              : Icon(
                  c.isRunning || c.isStarting
                      ? LucideIcons.circlePlay
                      : c.isRestarting
                      ? LucideIcons.rotateCw
                      : c.isPaused
                      ? LucideIcons.circlePause
                      : LucideIcons.circleStop,
                  size: IconSize.lead,
                  color: c.isRunning || c.isStarting
                      ? ds.done
                      : c.isRestarting
                      ? ds.working
                      : c.isPaused
                      ? ds.blocked
                      : ds.textTertiary,
                );

          final bool canToggle = !c.isRemoving && !c.isPaused && delState?.isInFlight != true;
          final bool showStop = c.isRunning || c.isStarting || c.isRestarting;

          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListRow(
                leading: leading,
                title: c.name,
                subtitle: '${c.image}${c.statusText.isNotEmpty ? ' · ${c.statusText}' : ' · ${c.state}'}',
                subtitle2: extra.isNotEmpty ? extra : null,
                trailing: canToggle
                    ? CircleButton(
                        icon: showStop ? LucideIcons.square : LucideIcons.play,
                        tooltip: showStop ? 'Stop ${c.name}' : 'Start ${c.name}',
                        size: CircleButton.compact,
                        onPressed: () => unawaited(_quickToggleContainer(context, dock, c)),
                      )
                    : null,
                onTap: () => unawaited(
                  showContainerDetailSheet(context, dock, c, machine: widget.machine),
                ),
              ),
              if (i < containers.length - 1) Hairline(indent: ListRow.textIndent()),
            ],
          );
        },
      ),
    ];
  }

  List<Widget> _imagesSlivers(BuildContext context, ThothDockService dock) {
    final ds = context.ds;
    final images = dock.images;
    if (images.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: EmptyState(
            icon: LucideIcons.layers,
            title: 'No local images',
            message: 'Pull an ARM64 OCI image like busybox:latest or alpine:latest.',
            action: AppButton(
              label: 'Pull image',
              icon: LucideIcons.download,
              onPressed: () => unawaited(showPullImageSheet(context, dock)),
            ),
          ),
        ),
      ];
    }
    return [
      SliverList.builder(
        itemCount: images.length,
        itemBuilder: (ctx, i) {
          final img = images[i];
          final delState = dock.deletionStateForImage(img);
          final refs = dock.containersUsingImage(img);
          final secondaryLines = [
            if (delState != null) delState.message,
            if (refs.isNotEmpty) 'Usada por: ${refs.map((c) => '${c.name} (${c.state})').join(', ')}',
            if (img.repoTags.length > 1) img.repoTags.skip(1).join(', '),
          ];
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListRow(
                leading: delState?.isInFlight == true
                    ? const BusySpinner()
                    : Icon(LucideIcons.layers, size: IconSize.lead, color: ds.textSecondary),
                title: img.primaryTag,
                subtitle: '${img.shortId} · ${formatDockBytes(img.sizeBytes)}',
                subtitle2: secondaryLines.isNotEmpty ? secondaryLines.join(' · ') : null,
                trailing: CircleButton(
                  icon: LucideIcons.play,
                  tooltip: 'Create container from ${img.primaryTag}',
                  size: CircleButton.compact,
                  onPressed: delState?.isInFlight == true
                      ? null
                      : () => unawaited(showCreateContainerSheet(context, dock, initialImage: img.primaryTag)),
                ),
                onTap: () => unawaited(showImageDetailSheet(context, dock, img)),
              ),
              if (i < images.length - 1) Hairline(indent: ListRow.textIndent()),
            ],
          );
        },
      ),
    ];
  }

  List<Widget> _volumesSlivers(BuildContext context, ThothDockService dock) {
    final ds = context.ds;
    final volumes = dock.volumes;
    if (volumes.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: EmptyState(
            icon: LucideIcons.hardDrive,
            title: 'No volumes yet',
            message: 'Create a named volume to persist data across container runs.',
            action: AppButton(
              label: 'Create volume',
              icon: LucideIcons.plus,
              onPressed: () => unawaited(showCreateVolumeSheet(context, dock)),
            ),
          ),
        ),
      ];
    }
    return [
      SliverList.builder(
        itemCount: volumes.length,
        itemBuilder: (ctx, i) {
          final v = volumes[i];
          final delState = dock.deletionStateForVolume(v.name);
          final refs = dock.containersUsingVolume(v.name);
          final extra = [
            if (delState != null) delState.message,
            if (refs.isNotEmpty) 'Em uso por: ${refs.map((c) => '${c.name} (${c.state})').join(', ')}',
          ].join(' · ');
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListRow(
                leading: delState?.isInFlight == true
                    ? const BusySpinner()
                    : Icon(
                        LucideIcons.hardDrive,
                        size: IconSize.lead,
                        color: refs.isNotEmpty ? ds.blocked : ds.textSecondary,
                      ),
                title: v.name,
                subtitle: '${v.driver} · ${v.mountpoint}',
                subtitle2: extra.isNotEmpty ? extra : null,
                onTap: () => unawaited(showVolumeDetailSheet(context, dock, v)),
              ),
              if (i < volumes.length - 1) Hairline(indent: ListRow.textIndent()),
            ],
          );
        },
      ),
    ];
  }

  List<Widget> _networksSlivers(BuildContext context, ThothDockService dock) {
    final ds = context.ds;
    final networks = dock.networks;
    if (networks.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: EmptyState(
            icon: LucideIcons.network,
            title: 'No networks',
            message: 'Create an isolated network for containers.',
            action: AppButton(
              label: 'Create network',
              icon: LucideIcons.plus,
              onPressed: () => unawaited(showCreateNetworkSheet(context, dock)),
            ),
          ),
        ),
      ];
    }
    return [
      SliverList.builder(
        itemCount: networks.length,
        itemBuilder: (ctx, i) {
          final n = networks[i];
          final meta = [
            if (n.driver.isNotEmpty) n.driver,
            if (n.subnet.isNotEmpty) n.subnet,
            if (n.builtin) 'built-in',
            if (n.attached > 0) '${n.attached} attached',
          ].join(' · ');
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListRow(
                leading: Icon(LucideIcons.network, size: IconSize.lead, color: ds.textSecondary),
                title: n.name,
                subtitle: meta.isNotEmpty ? meta : n.scope,
                subtitle2: n.summary.isNotEmpty ? n.summary : null,
                onTap: n.builtin ? null : () => _showNetworkActions(context, dock, n),
              ),
              if (i < networks.length - 1) Hairline(indent: ListRow.textIndent()),
            ],
          );
        },
      ),
    ];
  }

  Future<void> _quickToggleContainer(BuildContext context, ThothDockService dock, DockContainer c) async {
    try {
      if (c.isActive) {
        await dock.stopContainer(c.id);
        if (context.mounted) showToast(context, 'Stopped ${c.name}', kind: ToastKind.success);
      } else {
        await dock.startContainer(c.id);
        if (context.mounted) showToast(context, 'Started ${c.name}', kind: ToastKind.success);
      }
    } on Object catch (e) {
      if (context.mounted) showToast(context, '$e', kind: ToastKind.failed);
    }
  }

  Future<void> _pruneContainers(BuildContext context, ThothDockService dock) async {
    final ok = await showConfirmSheet(
      context,
      title: 'Prune stopped containers?',
      message: 'Removes all stopped containers while keeping named volumes and images.',
      confirmLabel: 'Prune',
    );
    if (!ok || !context.mounted) return;
    try {
      await dock.pruneContainers();
      if (context.mounted) showToast(context, 'Stopped containers pruned', kind: ToastKind.success);
    } on Object catch (e) {
      if (context.mounted) showToast(context, '$e', kind: ToastKind.failed);
    }
  }

  void _showNetworkActions(BuildContext context, ThothDockService dock, DockNetwork net) {
    showActionSheet(
      context,
      title: net.name,
      actions: [
        SheetAction(
          label: 'Remove network',
          icon: LucideIcons.trash2,
          destructive: true,
          unavailable: dock.isDeletingNetwork(net.name) ? 'Exclusão já em andamento' : null,
          onTap: () => unawaited(_confirmRemoveNetwork(context, dock, net)),
        ),
      ],
    );
  }

  Future<void> _confirmRemoveNetwork(BuildContext context, ThothDockService dock, DockNetwork net) async {
    if (dock.isDeletingNetwork(net.name)) return;
    final ok = await showConfirmSheet(
      context,
      title: 'Remove network ${net.name}?',
      message: 'Containers attached to this network should be stopped first. Mantenha pressionado para confirmar.',
      confirmLabel: 'Remove',
      hold: true,
    );
    if (!ok || !context.mounted) return;
    try {
      final res = await dock.removeNetwork(net.name);
      if (context.mounted) {
        showToast(
          context,
          res.isConfirmedDeleted ? 'Removed ${net.name}' : res.message,
          kind: res.isConfirmedDeleted ? ToastKind.success : ToastKind.failed,
        );
      }
    } on Object catch (e) {
      if (context.mounted) showToast(context, '$e', kind: ToastKind.failed);
    }
  }
}
