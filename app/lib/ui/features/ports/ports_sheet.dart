import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderBox, RenderFlex, RenderObject;
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../data/repositories/machine_connection.dart';

import 'package:senzu_term/ui/core/kit.dart';

import '../../render/visible_text.dart';
import '../web/web_preview_screen.dart';
import 'ports_view_model.dart';

/// What listens on [machine], live: its TCP ports, one row each, with the
/// process and pid where the machine says them. A tap opens the port as a page
/// in herdr (`WebPreviewScreen`, through the SSH connection); a port that is not
/// a web page (SSH, a database) or is not on `localhost` stays listed, dimmed,
/// with the reason. The sheet watches the machine only while it is open and the
/// app is in front.
Future<void> showPortsSheet(BuildContext context, MachineConnection machine) =>
    showAppSheet<void>(context, builder: (ctx) => PortsSheet(machine: machine));

class PortsSheet extends StatefulWidget {
  const PortsSheet({super.key, required this.machine});

  final MachineConnection machine;

  @override
  State<PortsSheet> createState() => _PortsSheetState();
}

class _PortsSheetState extends State<PortsSheet> with WidgetsBindingObserver {
  late final _vm = PortsViewModel(ports: widget.machine.ports, machineName: widget.machine.profile.label)..start();
  final _portCtrl = TextEditingController();
  bool _probing = false;
  String? _probeError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  /// Nobody looks while the app is in the background: the host stops watching.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _vm.pause();
    } else if (state == AppLifecycleState.resumed) {
      _vm.resume();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _portCtrl.dispose();
    _vm.dispose();
    super.dispose();
  }

  void _open(PortRow row) => unawaited(openWebPreview(context, widget.machine, ServerPage(row.url, name: row.process)));

  Future<void> _probeAndOpen() async {
    final raw = _portCtrl.text.trim();
    final port = int.tryParse(raw);
    if (port == null || port < 1 || port > 65535) {
      setState(() => _probeError = 'Enter a port between 1 and 65535.');
      return;
    }
    setState(() {
      _probing = true;
      _probeError = null;
    });
    try {
      final res = await widget.machine.api.transport.hostCall('ports', 'probe', {
        'host': '127.0.0.1',
        'port': port,
      });
      final open = res is Map && res['open'] == true;
      if (!mounted) return;
      if (!open) {
        setState(() {
          _probing = false;
          _probeError = 'Nothing responded on localhost:$port yet.';
        });
        return;
      }
      _portCtrl.clear();
      setState(() => _probing = false);
      _vm.retry();
      await openWebPreview(
        context,
        widget.machine,
        ServerPage(Uri(scheme: 'http', host: 'localhost', port: port, path: '/')),
      );
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _probing = false;
          _probeError = '$e';
        });
      }
    }
  }

  Widget _localProbeSection() => Padding(
    padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.xs, Gap.gutter, Gap.sm),
    child: LabeledField(
      label: 'Open localhost port',
      controller: _portCtrl,
      hint: 'e.g. 3000, 5173, 8080',
      helper: _probeError ?? 'Probes 127.0.0.1:<port> and opens it in WebPreview.',
      mono: true,
      enabled: !_probing,
      keyboardType: TextInputType.number,
      textInputAction: TextInputAction.go,
      onChanged: (_) {
        if (_probeError != null) setState(() => _probeError = null);
      },
      onSubmitted: (_) => unawaited(_probeAndOpen()),
      suffix: _probing
          ? const Padding(
              padding: EdgeInsets.all(Gap.md),
              child: SizedBox(width: IconSize.bar, height: IconSize.bar, child: BusySpinner()),
            )
          : CircleButton(
              icon: LucideIcons.arrowUpRight,
              tooltip: 'Probe & open port',
              size: CircleButton.compact,
              onPressed: _probeAndOpen,
            ),
    ),
  );

  final _bodyKey = GlobalKey();

  /// The height the list had when its first rows arrived, kept for the life of
  /// the sheet: its own plus the room the sheet's floor leaves under it (a
  /// short list has room for a port that opens next). A bottom sheet grows
  /// upward, so a port that opened later would push every row up under the
  /// thumb that is about to tap one: the new row joins at the end, inside this
  /// height, and scrolls in when it does not fit. It is a floor for what the
  /// body shows, not its height: an error or a note that replaces the list
  /// takes the room it needs.
  double? _locked;

  void _lock() {
    if (_locked != null || _vm.phase != PortsPhase.live || _vm.rows.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final body = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
      if (!mounted || _locked != null || body == null || !body.hasSize) return;
      setState(() => _locked = body.size.height + _floorRoom());
    });
  }

  /// How much taller than its content the sheet is: the floor's room, under
  /// the content and above the bottom inset (the surface column's height less
  /// what its child, the content and the inset, takes).
  double _floorRoom() {
    RenderObject? child = context.findRenderObject();
    while (child != null && child.parent is! RenderFlex) {
      child = child.parent;
    }
    final surface = child?.parent;
    if (child is! RenderBox || surface is! RenderFlex) return 0;
    final below = surface.size.height - child.localToGlobal(Offset.zero, ancestor: surface).dy - child.size.height;
    return math.max(0, below);
  }

  @override
  Widget build(BuildContext context) => SheetScaffold(
    title: 'Ports',
    kind: SheetKind.list,
    scrolls: true,
    child: ListenableBuilder(
      listenable: _vm,
      builder: (context, _) {
        _lock();
        final locked = _locked;
        final isLocal = widget.machine.profile.isLocal;
        final body = ConstrainedBox(
          key: _bodyKey,
          constraints: BoxConstraints(minHeight: isLocal ? 0 : (locked ?? 0)),
          child: _body(context),
        );
        if (!isLocal) return body;
        final showProbe = _vm.phase == PortsPhase.live || _vm.phase == PortsPhase.unsupported;
        if (!showProbe) return body;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _localProbeSection(),
            Flexible(fit: FlexFit.loose, child: body),
          ],
        );
      },
    ),
  );

  Widget _body(BuildContext context) {
    final ds = context.ds;
    // The list kind's inset 4 + 12: the rows sit 16 from the edge.
    const side = EdgeInsets.symmetric(horizontal: Gap.md);
    // Rows and panels are laid out in a column, as everywhere in the app: a
    // row handed the sheet's bounded height would stretch to fill it.
    Widget top(Widget child) =>
        Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [child]);
    Widget note(String text) => top(
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: Gap.lg + Gap.xs, vertical: Gap.lg),
        child: Text(text, style: Type.secondary.copyWith(color: ds.textSecondary)),
      ),
    );
    switch (_vm.phase) {
      case PortsPhase.loading:
        return note('Looking for open ports…');
      case PortsPhase.unsupported:
        final why = _vm.unsupported!;
        return top(
          Padding(
            padding: side,
            child: ListRow(
              leading: const IconTile(icon: LucideIcons.plugZap),
              leadingOnTitle: false,
              title: why.helperMissing
                  ? 'Needs the agent helper on this machine.'
                  : 'Can’t list ports on this machine.',
              subtitle: why.helperMissing ? null : visibleText(why.reason),
              subtitleMaxLines: 3,
              dim: true,
            ),
          ),
        );
      case PortsPhase.failed:
        return top(
          Padding(
            padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.sm, Gap.lg, Gap.sm),
            child: StatusPanel(
              color: ds.danger,
              icon: LucideIcons.circleAlert,
              title: 'Couldn’t list the ports',
              message: _vm.error,
              messageMaxLines: 4,
              trailing: AppButton(label: 'Retry', kind: AppButtonKind.secondary, compact: true, onPressed: _vm.retry),
            ),
          ),
        );
      case PortsPhase.live:
        final rows = _vm.rows;
        if (rows.isEmpty) return note('Nothing is listening on this machine.');
        final list = ListView.builder(
          shrinkWrap: _locked == null,
          padding: side,
          itemCount: rows.length,
          itemBuilder: (context, i) => _PortTile(row: rows[i], divider: i < rows.length - 1, onTap: _open),
        );
        // Locked: the list fills the height it had and scrolls inside it.
        if (_locked == null) return list;
        if (!widget.machine.profile.isLocal) {
          return SizedBox(height: _locked, child: list);
        }
        return LayoutBuilder(
          builder: (context, constraints) {
            final maxH = constraints.hasBoundedHeight ? math.min(_locked!, constraints.maxHeight) : _locked!;
            return SizedBox(height: maxH, child: list);
          },
        );
    }
  }
}

/// One port: the process (else `Port 3000`), under it where it listens, its pid
/// and, when a tap would do nothing, why.
class _PortTile extends StatelessWidget {
  const _PortTile({required this.row, required this.divider, required this.onTap});

  final PortRow row;
  final bool divider;
  final ValueChanged<PortRow> onTap;

  @override
  Widget build(BuildContext context) {
    final reason = row.reason;
    final tile = ListRow(
      leading: const IconTile(icon: HerdrIcons.madeServer),
      leadingOnTitle: false,
      title: visibleText(row.title),
      subtitle: row.subtitle,
      // The reason is the answer, not a detail: it wraps instead of being cut,
      // even at large text on a narrow phone.
      subtitleMaxLines: 3,
      dim: reason != null,
      onTap: reason == null ? () => onTap(row) : null,
    );
    if (!divider) return tile;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        tile,
        Hairline(indent: ListRow.textIndent()),
      ],
    );
  }
}
