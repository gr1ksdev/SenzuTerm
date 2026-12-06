import 'dart:async';

import 'herdr_transport.dart';

typedef LocalExecRunner = Future<({int? exitCode, String stdout, String stderr})> Function(
  String command, {
  Duration timeout,
});

/// Parsed entry from `git worktree list --porcelain`.
class ParsedGitWorktree {
  const ParsedGitWorktree({
    required this.path,
    this.branch,
    this.isDetached = false,
    this.isBare = false,
    this.isPrunable = false,
    required this.isLinked,
  });

  final String path;
  final String? branch;
  final bool isDetached;
  final bool isBare;
  final bool isPrunable;
  final bool isLinked;

  String get label {
    if (branch != null && branch!.isNotEmpty) return branch!;
    final parts = path.split('/').where((s) => s.isNotEmpty).toList();
    return parts.isEmpty ? '/' : parts.last;
  }

  Map<String, dynamic> toJson({String? openWorkspaceId}) => {
    'path': path,
    'label': label,
    'branch': branch,
    'is_linked_worktree': isLinked,
    'is_detached': isDetached,
    'is_bare': isBare,
    'is_prunable': isPrunable,
    if (openWorkspaceId != null && openWorkspaceId.isNotEmpty) 'open_workspace_id': openWorkspaceId,
  };
}

/// Git worktree inspection & lifecycle for [LocalHerdrTransport] (Path A, using
/// `git` inside the local Debian PRoot runtime).
class LocalWorktrees {
  const LocalWorktrees({
    required LocalExecRunner runExec,
    required Future<Map<String, dynamic>> Function() getSnapshot,
    required Future<Map<String, dynamic>> Function(Map<String, Object?> params) createSession,
    required Future<Map<String, dynamic>> Function(String workspaceId, Map<String, Object?>? worktree)
        setWorkspaceWorktree,
    required Future<Map<String, dynamic>> Function(String workspaceId) closeWorkspace,
  }) : _runExec = runExec,
       _getSnapshot = getSnapshot,
       _createSession = createSession,
       _setWorkspaceWorktree = setWorkspaceWorktree,
       _closeWorkspace = closeWorkspace;

  final LocalExecRunner _runExec;
  final Future<Map<String, dynamic>> Function() _getSnapshot;
  final Future<Map<String, dynamic>> Function(Map<String, Object?> params) _createSession;
  final Future<Map<String, dynamic>> Function(String workspaceId, Map<String, Object?>? worktree) _setWorkspaceWorktree;
  final Future<Map<String, dynamic>> Function(String workspaceId) _closeWorkspace;

  static String posixQuote(String value) {
    if (value.contains('\u0000')) {
      throw const HerdrApiException('invalid_request', 'Argument contains NUL byte');
    }
    return "'${value.replaceAll("'", "'\\''")}'";
  }

  static List<ParsedGitWorktree> parsePorcelain(String output) {
    final entries = <ParsedGitWorktree>[];
    String? path;
    String? branch;
    var isDetached = false;
    var isBare = false;
    var isPrunable = false;

    void flush() {
      final p = path;
      if (p == null || p.isEmpty) return;
      entries.add(
        ParsedGitWorktree(
          path: p,
          branch: branch,
          isDetached: isDetached,
          isBare: isBare,
          isPrunable: isPrunable,
          isLinked: entries.isNotEmpty,
        ),
      );
      path = null;
      branch = null;
      isDetached = false;
      isBare = false;
      isPrunable = false;
    }

    for (final rawLine in output.split('\n')) {
      final line = rawLine.trimRight();
      if (line.isEmpty) {
        flush();
        continue;
      }
      if (line.startsWith('worktree ')) {
        flush();
        path = line.substring('worktree '.length).trim();
      } else if (line.startsWith('branch ')) {
        final ref = line.substring('branch '.length).trim();
        const headsPrefix = 'refs/heads/';
        branch = ref.startsWith(headsPrefix) ? ref.substring(headsPrefix.length) : ref;
      } else if (line == 'detached') {
        isDetached = true;
      } else if (line == 'bare') {
        isBare = true;
      } else if (line == 'prunable' || line.startsWith('prunable ')) {
        isPrunable = true;
      }
    }
    flush();
    return entries;
  }

  Future<Map<String, dynamic>?> provenanceForFolder(String cwd) async {
    if (cwd.isEmpty || !cwd.startsWith('/')) return null;
    try {
      final listed = await _inspectRepo(cwd);
      final normalizedCwd = _normPath(cwd);
      final match = _findContainingWorktree(listed.worktrees, normalizedCwd) ?? listed.mainWorktree;
      final repoRoot = listed.mainWorktree.path;
      return {
        'repo_key': repoRoot,
        'repo_name': _basename(repoRoot),
        'repo_root': repoRoot,
        'checkout_path': match.path,
        'is_linked_worktree': match.isLinked,
      };
    } on Object {
      return null;
    }
  }

  Future<Map<String, dynamic>> list({String? cwd, String? workspaceId}) async {
    final snap = await _getSnapshot();
    final targetCwd = _resolveTargetCwd(snap, cwd: cwd, workspaceId: workspaceId);
    if (targetCwd == null || targetCwd.isEmpty) {
      throw const HerdrApiException('invalid_request', 'cwd or workspace_id is required');
    }
    final repo = await _inspectRepo(targetCwd);
    final openByPath = _openWorkspacesByCheckout(snap);
    return {
      'worktrees': [
        for (final w in repo.worktrees) w.toJson(openWorkspaceId: openByPath[_normPath(w.path)]),
      ],
    };
  }

  Future<Map<String, dynamic>> create({required String cwd, String? branch}) async {
    if (cwd.trim().isEmpty || !cwd.startsWith('/')) {
      throw const HerdrApiException('invalid_request', 'cwd must be an absolute path');
    }
    final repo = await _inspectRepo(cwd);
    final repoRoot = repo.mainWorktree.path;
    final repoName = _basename(repoRoot);
    final branchName = (branch != null && branch.trim().isNotEmpty)
        ? branch.trim()
        : 'worktree-${DateTime.now().millisecondsSinceEpoch}';
    if (branchName.startsWith('-') || branchName.contains('..') || branchName.contains('\u0000')) {
      throw const HerdrApiException('invalid_request', 'Invalid branch name');
    }

    final slug = branchName.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    final safeSlug = slug.isEmpty ? 'wt-${DateTime.now().millisecondsSinceEpoch}' : slug;
    final parentDir = _parentPath(repoRoot);
    final worktreesDir = '$parentDir/.worktrees/$repoName';
    final targetPath = '$worktreesDir/$safeSlug';

    final qRoot = posixQuote(repoRoot);
    final qParent = posixQuote(worktreesDir);
    final qTarget = posixQuote(targetPath);
    final qBranch = posixQuote(branchName);

    final createCmd =
        'mkdir -p $qParent && ('
        'git -C $qRoot worktree add -b $qBranch $qTarget 2>&1 || '
        'git -C $qRoot worktree add $qTarget $qBranch 2>&1'
        ')';
    final res = await _runExec(createCmd, timeout: const Duration(seconds: 20));
    if (res.exitCode != 0) {
      final msg = '${res.stdout}\n${res.stderr}'.trim();
      throw HerdrApiException('worktree_create_failed', msg.isEmpty ? 'git worktree add failed' : msg);
    }

    final provenance = <String, Object?>{
      'repo_key': repoRoot,
      'repo_name': repoName,
      'repo_root': repoRoot,
      'checkout_path': targetPath,
      'is_linked_worktree': true,
    };
    final created = await _createSession({'cwd': targetPath, 'label': branchName});
    final wsId = (created['workspace'] as Map?)?['workspace_id'] as String?;
    if (wsId != null && wsId.isNotEmpty) {
      await _setWorkspaceWorktree(wsId, provenance);
    }

    final info = ParsedGitWorktree(path: targetPath, branch: branchName, isLinked: true);
    return {
      'worktree': info.toJson(openWorkspaceId: wsId),
      'workspace': created['workspace'],
      'tab': created['tab'],
      'root_pane': created['root_pane'],
    };
  }

  Future<Map<String, dynamic>> open({required String repoPath, required String path}) async {
    if (repoPath.trim().isEmpty || !repoPath.startsWith('/') || path.trim().isEmpty || !path.startsWith('/')) {
      throw const HerdrApiException('invalid_request', 'cwd and path must be absolute paths');
    }
    final repo = await _inspectRepo(repoPath);
    final normRepo = _normPath(repoPath);
    final normMain = _normPath(repo.mainWorktree.path);
    if (normRepo != normMain) {
      final containing = _findContainingWorktree(repo.worktrees, normRepo);
      if (containing != null && containing.isLinked) {
        throw const HerdrApiException(
          'linked_worktree_source',
          'Open worktrees from the main repository checkout.',
        );
      }
    }

    final normTarget = _normPath(path);
    final target = repo.worktrees.cast<ParsedGitWorktree?>().firstWhere(
      (w) => _normPath(w!.path) == normTarget && !w.isBare && !w.isPrunable,
      orElse: () => null,
    );
    if (target == null) {
      throw HerdrApiException('worktree_not_found', 'Worktree not found: $path');
    }

    final snap = await _getSnapshot();
    final openByPath = _openWorkspacesByCheckout(snap);
    final existingId = openByPath[_normPath(target.path)];
    if (existingId != null) {
      return {
        'workspace': {'workspace_id': existingId},
        'already_open': true,
      };
    }

    final created = await _createSession({'cwd': target.path, 'label': target.label});
    final wsId = (created['workspace'] as Map)['workspace_id'] as String;
    await _setWorkspaceWorktree(wsId, {
      'repo_key': repo.mainWorktree.path,
      'repo_name': _basename(repo.mainWorktree.path),
      'repo_root': repo.mainWorktree.path,
      'checkout_path': target.path,
      'is_linked_worktree': target.isLinked,
    });
    return {
      'workspace': {'workspace_id': wsId},
      'already_open': false,
    };
  }

  Future<Map<String, dynamic>> remove(String workspaceId) async {
    if (workspaceId.trim().isEmpty) {
      throw const HerdrApiException('invalid_request', 'workspace_id is required');
    }
    final snap = await _getSnapshot();
    final ws = _findWorkspace(snap, workspaceId);
    if (ws == null) {
      throw HerdrApiException('workspace_not_found', 'Workspace $workspaceId not found');
    }
    final wtMap = ws['worktree'] as Map?;
    final checkoutPath = (wtMap?['checkout_path'] as String?) ?? _firstPaneCwd(snap, workspaceId);
    if (checkoutPath == null || checkoutPath.isEmpty) {
      throw const HerdrApiException('bad_request', 'Workspace has no git checkout path');
    }
    final repo = await _inspectRepo(checkoutPath);
    if (_normPath(checkoutPath) == _normPath(repo.mainWorktree.path)) {
      throw const HerdrApiException('bad_request', 'Cannot remove the main repository checkout');
    }

    final qCheckout = posixQuote(checkoutPath);
    final statusRes = await _runExec('git -C $qCheckout status --porcelain');
    if (statusRes.exitCode != 0) {
      final err = statusRes.stderr.trim();
      throw HerdrApiException('failed', err.isEmpty ? 'Failed to inspect git status' : err);
    }
    if (statusRes.stdout.trim().isNotEmpty) {
      throw const HerdrApiException(
        'dirty_worktree_requires_force',
        'Worktree has uncommitted changes; pass --force to remove.',
      );
    }

    final qRoot = posixQuote(repo.mainWorktree.path);
    final rmRes = await _runExec('git -C $qRoot worktree remove $qCheckout', timeout: const Duration(seconds: 20));
    if (rmRes.exitCode != 0) {
      final err = '${rmRes.stderr}\n${rmRes.stdout}'.trim();
      if (err.contains('contains modified or untracked files')) {
        throw const HerdrApiException(
          'dirty_worktree_requires_force',
          'Worktree has uncommitted changes; pass --force to remove.',
        );
      }
      throw HerdrApiException('failed', err.isEmpty ? 'git worktree remove failed' : err);
    }

    await _closeWorkspace(workspaceId);
    return const {};
  }

  Future<({ParsedGitWorktree mainWorktree, List<ParsedGitWorktree> worktrees})> _inspectRepo(String cwd) async {
    final qCwd = posixQuote(cwd);
    final res = await _runExec('git -C $qCwd worktree list --porcelain');
    if (res.exitCode != 0) {
      final err = res.stderr.trim();
      throw HerdrApiException(
        'not_a_git_repo',
        err.isEmpty ? 'Folder is not inside a git repository' : err,
      );
    }
    final list = parsePorcelain(res.stdout);
    if (list.isEmpty) {
      throw const HerdrApiException('not_a_git_repo', 'No git worktrees found');
    }
    return (mainWorktree: list.first, worktrees: list);
  }

  static String? _resolveTargetCwd(Map<String, dynamic> snap, {String? cwd, String? workspaceId}) {
    if (cwd != null && cwd.trim().isNotEmpty) return cwd.trim();
    if (workspaceId != null && workspaceId.trim().isNotEmpty) {
      final ws = _findWorkspace(snap, workspaceId);
      final wt = ws?['worktree'] as Map?;
      final cp = wt?['checkout_path'] as String?;
      if (cp != null && cp.isNotEmpty) return cp;
      return _firstPaneCwd(snap, workspaceId);
    }
    return null;
  }

  static Map<String, dynamic>? _findWorkspace(Map<String, dynamic> snap, String workspaceId) {
    final list = snap['workspaces'];
    if (list is! List) return null;
    for (final row in list) {
      if (row is Map && row['workspace_id'] == workspaceId) {
        return row is Map<String, dynamic> ? row : Map<String, dynamic>.from(row);
      }
    }
    return null;
  }

  static String? _firstPaneCwd(Map<String, dynamic> snap, String workspaceId) {
    final panes = snap['panes'];
    if (panes is! List) return null;
    for (final row in panes) {
      if (row is Map && row['workspace_id'] == workspaceId) {
        final c = (row['foreground_cwd'] ?? row['cwd']) as String?;
        if (c != null && c.startsWith('/')) return c;
      }
    }
    return null;
  }

  static Map<String, String> _openWorkspacesByCheckout(Map<String, dynamic> snap) {
    final out = <String, String>{};
    final workspaces = snap['workspaces'];
    if (workspaces is List) {
      for (final row in workspaces) {
        if (row is! Map) continue;
        final id = row['workspace_id'] as String?;
        final wt = row['worktree'] as Map?;
        final path = wt?['checkout_path'] as String?;
        if (id != null && path != null && path.isNotEmpty) {
          out[_normPath(path)] = id;
        }
      }
    }
    final panes = snap['panes'];
    if (panes is List) {
      for (final row in panes) {
        if (row is! Map) continue;
        final wsId = row['workspace_id'] as String?;
        final cwd = (row['foreground_cwd'] ?? row['cwd']) as String?;
        if (wsId != null && cwd != null && cwd.startsWith('/')) {
          out.putIfAbsent(_normPath(cwd), () => wsId);
        }
      }
    }
    return out;
  }

  static ParsedGitWorktree? _findContainingWorktree(List<ParsedGitWorktree> list, String normPath) {
    ParsedGitWorktree? best;
    for (final w in list) {
      final wp = _normPath(w.path);
      if (normPath == wp || normPath.startsWith('$wp/')) {
        if (best == null || wp.length > best.path.length) best = w;
      }
    }
    return best;
  }

  static String _normPath(String p) {
    if (p == '/') return '/';
    return p.endsWith('/') ? p.substring(0, p.length - 1) : p;
  }

  static String _basename(String p) {
    final parts = p.split('/').where((s) => s.isNotEmpty).toList();
    return parts.isEmpty ? '/' : parts.last;
  }

  static String _parentPath(String p) {
    final norm = _normPath(p);
    final idx = norm.lastIndexOf('/');
    if (idx <= 0) return '/';
    return norm.substring(0, idx);
  }
}
