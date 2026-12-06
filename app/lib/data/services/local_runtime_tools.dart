import 'package:flutter/foundation.dart';

import 'local_herdr_transport.dart';

@immutable
class LocalToolStatus {
  const LocalToolStatus({
    required this.name,
    required this.available,
    required this.purpose,
    this.version = '',
    this.isBase = false,
  });

  final String name;
  final bool available;
  final String purpose;
  final String version;
  final bool isBase;
}

@immutable
class LocalToolsReport {
  const LocalToolsReport({required this.tools});

  final List<LocalToolStatus> tools;

  List<LocalToolStatus> get missingBaseTools => [
    for (final t in tools)
      if (t.isBase && !t.available) t,
  ];

  List<LocalToolStatus> get availableAgents => [
    for (final t in tools)
      if (!t.isBase && t.available) t,
  ];
}

/// Probes and provisions CLI dependencies inside an on-device PRoot Linux
/// environment via [LocalHerdrTransport].
class LocalRuntimeTools {
  static const _toolSpecs = <({String name, String purpose, bool isBase, String? aptPkg, String? pacmanPkg})>[
    (name: 'python3', purpose: 'Agent sessions & keeper', isBase: true, aptPkg: 'python3', pacmanPkg: 'python'),
    (name: 'git', purpose: 'Worktrees & repo detection', isBase: true, aptPkg: 'git', pacmanPkg: 'git'),
    (name: 'curl', purpose: 'CLI & model downloads', isBase: true, aptPkg: 'curl', pacmanPkg: 'curl'),
    (name: 'node', purpose: 'Node.js runtime', isBase: false, aptPkg: 'nodejs', pacmanPkg: 'nodejs'),
    (name: 'opencode', purpose: 'OpenCode agent CLI', isBase: false, aptPkg: null, pacmanPkg: null),
    (name: 'claude', purpose: 'Claude Code CLI', isBase: false, aptPkg: null, pacmanPkg: null),
    (name: 'codex', purpose: 'Codex CLI', isBase: false, aptPkg: null, pacmanPkg: null),
    (name: 'omp', purpose: 'Oh My Pi (omp) CLI', isBase: false, aptPkg: null, pacmanPkg: null),
  ];

  static const _probeScript = r'''
for tool in python3 git curl node opencode claude codex omp; do
  if command -v "$tool" >/dev/null 2>&1; then
    ver=$("$tool" --version 2>/dev/null | head -n 1 | tr '\t\r\n' '   ' | cut -c1-60)
    printf "OK|%s|%s\n" "$tool" "$ver"
  else
    printf "MISSING|%s|\n" "$tool"
  fi
done
''';

  static Future<LocalToolsReport> probe(LocalHerdrTransport transport) async {
    final res = await transport.runCommand(_probeScript, timeout: const Duration(seconds: 12));
    return parseProbeOutput(res.stdout);
  }

  static LocalToolsReport parseProbeOutput(String stdout) {
    final byName = <String, ({bool ok, String ver})>{};
    for (final line in stdout.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final parts = trimmed.split('|');
      if (parts.length < 2) continue;
      final ok = parts[0] == 'OK';
      final name = parts[1].trim();
      final ver = parts.length >= 3 ? parts.sublist(2).join('|').trim() : '';
      byName[name] = (ok: ok, ver: ver);
    }
    return LocalToolsReport(
      tools: [
        for (final spec in _toolSpecs)
          LocalToolStatus(
            name: spec.name,
            available: byName[spec.name]?.ok ?? false,
            purpose: spec.purpose,
            version: byName[spec.name]?.ver ?? '',
            isBase: spec.isBase,
          ),
      ],
    );
  }

  static String? installCommand(List<String> toolNames, {String packageManager = 'dpkg'}) {
    final isPacman = packageManager == 'pacman';
    final pkgs = <String>[];
    for (final name in toolNames) {
      for (final spec in _toolSpecs) {
        if (spec.name == name) {
          final pkg = isPacman ? spec.pacmanPkg : spec.aptPkg;
          if (pkg != null) pkgs.add(pkg);
        }
      }
    }
    if (pkgs.isEmpty) return null;
    final joined = pkgs.join(' ');
    if (isPacman) {
      return 'if [ "\$(id -u)" -eq 0 ]; then '
          'pacman -Syu --noconfirm $joined; '
          'else sudo pacman -Syu --noconfirm $joined; fi';
    }
    return 'if [ "\$(id -u)" -eq 0 ]; then '
        'apt-get update && apt-get install -y $joined; '
        'else sudo apt-get update && sudo apt-get install -y $joined; fi';
  }

  static String? aptInstallCommand(List<String> toolNames) => installCommand(toolNames, packageManager: 'dpkg');
}
