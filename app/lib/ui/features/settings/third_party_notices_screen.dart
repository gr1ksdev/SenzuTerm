import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import 'package:senzu_term/ui/core/kit.dart';

/// Reads the third-party attribution and license file bundled with the app.
typedef NoticesLoader = Future<String> Function();

Future<String> _bundled() => rootBundle.loadString('assets/THIRD_PARTY_NOTICES.md');

/// Opens the bundled third-party notices and full license texts screen.
Future<void> openThirdPartyNotices(BuildContext context, {NoticesLoader load = _bundled}) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ThirdPartyNoticesScreen(load: load)));

/// Displays `assets/THIRD_PARTY_NOTICES.md` in lazily rendered sections so
/// large license texts remain fast and selectable offline.
class ThirdPartyNoticesScreen extends StatefulWidget {
  const ThirdPartyNoticesScreen({super.key, this.load = _bundled});

  final NoticesLoader load;

  @override
  State<ThirdPartyNoticesScreen> createState() => _ThirdPartyNoticesScreenState();
}

class _ThirdPartyNoticesScreenState extends State<ThirdPartyNoticesScreen> {
  List<String>? _chunks;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  Future<void> _read() async {
    try {
      final raw = await widget.load();
      if (!mounted) return;
      setState(() => _chunks = _splitIntoChunks(raw));
    } on Object {
      if (!mounted) return;
      setState(() => _failed = true);
    }
  }

  /// Splits the document into manageable blocks (by markdown horizontal rule,
  /// and further by line count) so [ListView.builder] only builds visible text.
  static List<String> _splitIntoChunks(String raw) {
    final normalized = raw.replaceAll('\r\n', '\n').trim();
    if (normalized.isEmpty) return const [];
    final out = <String>[];
    const maxLinesPerChunk = 60;
    for (final section in normalized.split('\n---\n')) {
      final lines = section.split('\n');
      for (var i = 0; i < lines.length; i += maxLinesPerChunk) {
        final end = (i + maxLinesPerChunk < lines.length) ? i + maxLinesPerChunk : lines.length;
        final part = lines.sublist(i, end).join('\n').trimRight();
        if (part.isNotEmpty) out.add(part);
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final ds = context.ds;
    final chunks = _chunks;
    return Scaffold(
      backgroundColor: ds.bg,
      body: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppTopBar(
              title: 'Third-party notices',
              subtitle: 'Bundled attributions and full license texts',
            ),
            Expanded(
              child: _failed || (chunks != null && chunks.isEmpty)
                  ? Padding(
                      padding: const EdgeInsets.all(Gap.gutter),
                      child: Text(
                        'Third-party notices couldn’t be read on this phone.',
                        style: Type.secondary.copyWith(color: ds.textSecondary),
                      ),
                    )
                  : chunks == null
                  ? const Center(child: BusySpinner())
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(Gap.gutter, Gap.md, Gap.gutter, Gap.xl),
                      itemCount: chunks.length,
                      separatorBuilder: (_, _) => const Padding(
                        padding: EdgeInsets.symmetric(vertical: Gap.md),
                        child: Hairline(),
                      ),
                      itemBuilder: (context, index) => SelectableText(
                        chunks[index],
                        style: Mono.small.copyWith(color: ds.textSecondary),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
