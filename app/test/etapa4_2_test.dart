import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:senzu_term/app.dart';
import 'package:senzu_term/boot.dart';
import 'package:senzu_term/data/models/machine_profile.dart';
import 'package:senzu_term/data/models/remote_file.dart';
import 'package:senzu_term/data/models/web_bridge.dart';
import 'package:senzu_term/data/repositories/agent_screens.dart';
import 'package:senzu_term/data/repositories/app_settings.dart';
import 'package:senzu_term/data/repositories/fleet_repository.dart';
import 'package:senzu_term/data/repositories/machine_connection.dart';
import 'package:senzu_term/data/repositories/machine_repository.dart';
import 'package:senzu_term/data/repositories/notification_settings.dart';
import 'package:senzu_term/data/repositories/pane_previews.dart';
import 'package:senzu_term/data/repositories/quick_phrases.dart';
import 'package:senzu_term/data/repositories/terminal_settings.dart';
import 'package:senzu_term/data/services/herdr_api.dart';
import 'package:senzu_term/data/services/local_runtime_service.dart';
import 'package:senzu_term/data/services/notifier.dart';
import 'package:senzu_term/data/services/snapshot_cache.dart';
import 'package:senzu_term/data/services/thoth_dock_service.dart';
import 'package:senzu_term/ui/core/kit.dart';
import 'package:senzu_term/ui/features/files/file_viewer_screen.dart';
import 'package:senzu_term/ui/features/machines/machines_screen.dart';
import 'package:senzu_term/ui/features/pane/link_sheet.dart';
import 'package:senzu_term/ui/features/pane/pane_screen.dart';
import 'package:senzu_term/ui/features/settings/settings_screen.dart';
import 'package:senzu_term/ui/features/settings/third_party_notices_screen.dart';
import 'package:senzu_term/ui/features/web/web_preview_screen.dart';
import 'package:senzu_term/ui/shell/home_shell.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_fs.dart';
import 'support/fake_network.dart';
import 'support/fake_transport.dart';
import 'support/fake_webview.dart';
import 'support/memory_app_settings_store.dart';
import 'support/memory_quick_phrases_store.dart';
import 'support/memory_snapshot_cache.dart';
import 'support/memory_stores.dart';
import 'support/memory_terminal_settings_store.dart';
import 'support/settings_support.dart';
import 'ui/ui_harness.dart';

class _ReadyLocalRuntime extends LocalRuntimeService {
  @override
  LocalRuntimeState get state => const LocalRuntimeState(
    supported: true,
    embedded: true,
    ready: true,
    running: false,
    failed: false,
    condition: 'INSTALLED_OK',
    setupState: 'READY',
    terminalUsable: true,
    needsDownload: false,
    downloadSizeMb: 0,
    imageVersion: 'trixie-arm64',
    message: 'Debian 13 ready',
    percent: 100,
    downloadPercent: 100,
    entries: 0,
    error: null,
    attentionCondition: null,
    optionalStatus: 'READY',
    optionalError: null,
    activeSessionCount: 1,
    serviceBound: true,
    rootfsPath: '/data/local/rootfs',
    homePath: '/home/senzu',
  );

  @override
  Future<LocalRuntimeState> ensureRuntimeReady() async => state;
}

class _ArchNeedsDownloadRuntime extends LocalRuntimeService {
  _ArchNeedsDownloadRuntime() : super(machineId: localArchMachineId);

  bool initializeCalled = false;

  @override
  LocalRuntimeState get state => const LocalRuntimeState(
    machineId: localArchMachineId,
    distroName: 'Arch Linux ARM',
    editionName: 'SenzuTerm Rolling',
    packageManager: 'pacman',
    imageSourceUrl: 'https://github.com/gr1ksdev/SenzuTerm/releases/download/v1/arch.tar.gz',
    supported: true,
    embedded: false,
    ready: false,
    running: false,
    failed: false,
    condition: 'NOT_INSTALLED',
    setupState: 'NOT_INSTALLED',
    terminalUsable: false,
    needsDownload: true,
    downloadSizeMb: 145,
    imageVersion: 'rolling',
    message: 'Tap Download to install Arch Linux ARM.',
    percent: 0,
    downloadPercent: -1,
    entries: 0,
    error: null,
    attentionCondition: null,
    optionalStatus: 'NOT_STARTED',
    optionalError: null,
    activeSessionCount: 0,
    serviceBound: false,
    rootfsPath: '/data/local/arch',
    homePath: '/home/senzu',
  );

  @override
  Future<LocalRuntimeState> initializeRuntime() async {
    initializeCalled = true;
    return state;
  }
}

class _FakeThothDock extends ThothDockService {}

void main() {
  test('bootApp disables upstream GitHub APK self-updater', () async {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({});

    final app = await bootApp(
      network: FakeNetwork(),
      secrets: MemorySecretStore(),
      snapshotCache: PrefsSnapshotCache(),
    );
    addTearDown(() => app.fleet?.dispose());

    expect(app.update, isNull);
  });

  testWidgets('HerdrMobileApp sets MaterialApp title to SenzuTerm', (tester) async {
    final machines = MachineRepository(profiles: MemoryProfileStore(), secrets: MemorySecretStore());
    await machines.load();
    final appSettings = AppSettings(MemoryAppSettingsStore());
    await appSettings.load();
    final screens = AgentScreens();
    addTearDown(screens.dispose);

    await tester.pumpWidget(
      HerdrMobileApp(
        machines: machines,
        network: FakeNetwork(),
        snapshotCache: MemorySnapshotCache(),
        terminalSettings: TerminalSettings(MemoryTerminalSettingsStore()),
        appSettings: appSettings,
        agentScreens: screens,
      ),
    );
    await tester.pump();

    expect(tester.widget<MaterialApp>(find.byType(MaterialApp)).title, 'SenzuTerm');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('MachinesScreen integrates local Debian 13 alongside native Add machine, Edit, and Remove', (
    tester,
  ) async {
    const remote = MachineProfile(id: 'remote-1', label: 'Workstation', host: 'workstation.local', username: 'dev');
    final h = await UiHarness.create([
      (
        profile: MachineProfile.localDebian(),
        snapshot: snapshotWith([(id: 'w1:p1', ws: 'w1', agent: null, status: 'idle')]),
      ),
      (profile: remote, snapshot: snapshotWith([(id: 'w2:p1', ws: 'w2', agent: 'claude', status: 'idle')])),
    ]);
    final dock = _FakeThothDock();
    addTearDown(dock.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: h.machines),
          ChangeNotifierProvider.value(value: h.fleet),
          ChangeNotifierProvider<ThothDockService?>.value(value: dock),
          attentionSetProvider(),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const MachinesScreen()),
      ),
    );
    await settle(tester);

    expect(find.text('Machines'), findsOneWidget);
    expect(find.text('Debian 13 (Local)'), findsOneWidget);
    expect(find.text('Workstation'), findsOneWidget);
    expect(find.byTooltip('Add machine'), findsOneWidget);

    await tester.tap(find.byTooltip('More options for Debian 13 (Local)'));
    await settle(tester);
    expect(find.text('Open Debian'), findsOneWidget);
    expect(find.text('Containers'), findsOneWidget);
    expect(find.text('Edit'), findsNothing);
    expect(find.text('Remove'), findsNothing);

    await tester.tapAt(const Offset(10, 10));
    await settle(tester);

    await tester.tap(find.byTooltip('More options for Workstation'));
    await settle(tester);
    expect(find.text('Edit'), findsOneWidget);
    expect(find.text('Remove'), findsOneWidget);

    await teardownUi(tester, h);
  });

  testWidgets('AgentsScreen preserves native Agents header while integrating local Debian 13 section', (tester) async {
    final h = await UiHarness.create([
      (
        profile: MachineProfile.localDebian(),
        snapshot: snapshotWith([(id: 'w1:p1', ws: 'w1', agent: null, status: 'idle')]),
      ),
    ]);
    final t = h.transports[localMachineId]!;
    t.answers['tab.create'] = {
      'type': 'tab_created',
      'tab': {'tab_id': 'w1:t2'},
      'root_pane': {'pane_id': 'w1:p2'},
    };
    final runtime = _ReadyLocalRuntime();
    addTearDown(runtime.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: h.machines),
          ChangeNotifierProvider.value(value: h.fleet),
          ChangeNotifierProvider.value(value: h.appSettings),
          ChangeNotifierProvider.value(value: h.terminalSettings),
          ChangeNotifierProvider.value(value: h.agentScreens),
          ChangeNotifierProvider<LocalRuntimeService?>.value(value: runtime),
          Provider<PanePreviews>.value(value: h.previews),
          attentionSetProvider(),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const HomeShell()),
      ),
    );
    await settle(tester);

    expect(find.text('Agents'), findsOneWidget);
    expect(find.byTooltip('New agent session'), findsOneWidget);
    expect(find.text('Debian 13 (Local)'), findsOneWidget);
    expect(find.text('New terminal'), findsOneWidget);

    await tester.tap(find.text('New terminal'));
    await settle(tester);

    expect(find.byType(PaneScreen), findsOneWidget);
    expect(t.calls.where((c) => c.$1 == 'tab.create'), isNotEmpty);

    await teardownUi(tester, h);
  });

  testWidgets('PaneScreen options combine native Duplicate / Show chat with local Debian and ThothDock actions', (
    tester,
  ) async {
    final h = await UiHarness.create([
      (
        profile: MachineProfile.localDebian(),
        snapshot: snapshotWith([(id: 'w1:p1', ws: 'w1', agent: 'claude', status: 'idle')]),
      ),
    ]);
    final runtime = _ReadyLocalRuntime();
    final dock = _FakeThothDock();
    addTearDown(runtime.dispose);
    addTearDown(dock.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: h.machines),
          ChangeNotifierProvider.value(value: h.fleet),
          ChangeNotifierProvider.value(value: h.appSettings),
          ChangeNotifierProvider.value(value: h.terminalSettings),
          ChangeNotifierProvider.value(value: h.agentScreens),
          ChangeNotifierProvider<LocalRuntimeService?>.value(value: runtime),
          ChangeNotifierProvider<ThothDockService?>.value(value: dock),
          Provider<PanePreviews>.value(value: h.previews),
          attentionSetProvider(),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const PaneScreen(agent: PaneAgent(localMachineId, 'w1:p1')),
        ),
      ),
    );
    await settle(tester);

    await tester.tap(find.byTooltip('Pane options'));
    await settle(tester);

    expect(find.text('New local terminal tab'), findsOneWidget);
    expect(find.text('Containers'), findsOneWidget);
    expect(find.text('Duplicate'), findsOneWidget);
    expect(find.text('Copy title'), findsOneWidget);
    expect(find.text('Close terminal'), findsOneWidget);

    await teardownUi(tester, h);
  });

  testWidgets('SettingsScreen exposes native Agents group alongside Connection & runtime and Third-party notices', (
    tester,
  ) async {
    final phrases = QuickPhrases(MemoryQuickPhrasesStore(['docker ps', 'uname -a']));
    await phrases.load();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => AppSettings(MemoryAppSettingsStore())),
          ChangeNotifierProvider(create: (_) => TerminalSettings(MemoryTerminalSettingsStore())),
          ChangeNotifierProvider(create: (_) => NotificationSettings(MemoryNotificationStore())),
          Provider<Notifier>.value(value: const NullNotifier()),
          ChangeNotifierProvider.value(value: phrases),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const SettingsScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    await openSettingsGroup(tester, 'Agents');
    expect(find.text('Open agents as'), findsOneWidget);
    expect(find.text('Stay connected when away'), findsOneWidget);
    expect(find.text('Quick phrases'), findsOneWidget);

    await openSettingsGroup(tester, 'About');
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Connection & runtime'), findsOneWidget);
    expect(find.text('Check for updates'), findsNothing);
    expect(find.text('Third-party notices'), findsOneWidget);
    expect(find.text('Licenses'), findsOneWidget);

    await tester.ensureVisible(find.text('Third-party notices'));
    await tester.pump();
    await tester.tap(find.text('Third-party notices'));
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(ThirdPartyNoticesScreen), findsOneWidget);
    expect(find.textContaining('herdr mobile', findRichText: true), findsWidgets);

    await tester.tap(find.byTooltip('Back'));
    await settle(tester);

    await tester.ensureVisible(find.text('Licenses'));
    await tester.pump();
    await tester.tap(find.text('Licenses'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(LicensePage), findsOneWidget);
    expect(find.text('SenzuTerm'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('FileViewerScreen and showLinkSheet enable local WebBridge on local machine', (tester) async {
    final fs = FakeFs()..addFile('/home/senzu/index.html', '<h1>local</h1>');
    final transport = FakeTransport()..fs = fs;
    final web = FakeWebView.install();

    final repo = MachineRepository(profiles: MemoryProfileStore(), secrets: MemorySecretStore());
    await repo.load();
    await repo.save(MachineProfile.localDebian());
    final fleet = FleetRepository(
      machines: repo,
      network: FakeNetwork(),
      connect: (profile, _) =>
          MachineConnection(profile: profile, api: HerdrApi(transport), backoff: (_) => const Duration(hours: 1)),
    );
    await fleet.settled();
    final localConn = fleet.connection(localMachineId)!;

    await tester.pumpWidget(
      withFleet(
        fleet,
        MaterialApp(
          theme: AppTheme.light(),
          home: FileViewerScreen(
            machine: localConn,
            stat: RemoteStat(
              path: '/home/senzu/index.html',
              kind: RemoteEntryKind.file,
              size: fs.nodes['/home/senzu/index.html']!.bytes.length,
            ),
          ),
        ),
      ),
    );
    await settle(tester);

    expect(find.byTooltip('Show as page'), findsOneWidget);
    await tester.tap(find.byTooltip('Show as page'));
    await settle(tester);
    expect(find.byType(WebPreviewScreen), findsOneWidget);
    expect(transport.webBridges.single, isA<StaticSite>().having((s) => s.root, 'root', '/home/senzu'));
    expect(web.loaded.first.queryParameters['to'], '/index.html');

    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    await tester.pumpWidget(
      withFleet(
        fleet,
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showLinkSheet(context, 'http://localhost:8080/app', machine: localConn),
                child: const Text('Open link sheet'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Open link sheet'));
    await settle(tester);
    expect(find.text('Open page'), findsOneWidget);
    expect(find.text('Copy link'), findsOneWidget);

    await tester.tap(find.text('Open page'));
    await settle(tester);
    expect(transport.webBridges.length, 2);
    expect(transport.webBridges.last, isA<PortForward>().having((p) => p.port, 'port', 8080));

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    fleet.dispose();
  });

  testWidgets('AgentsScreen renders Debian 13 and Arch Linux dual cards with on-demand Arch download consent', (
    tester,
  ) async {
    final h = await UiHarness.create([
      (
        profile: MachineProfile.localDebian(),
        snapshot: snapshotWith([(id: 'w1:p1', ws: 'w1', agent: null, status: 'idle')]),
      ),
      (profile: MachineProfile.localArch(), snapshot: snapshotWith([])),
    ]);
    final debian = _ReadyLocalRuntime();
    final arch = _ArchNeedsDownloadRuntime();
    final runtimes = LocalRuntimes(debian: debian, arch: arch);
    addTearDown(runtimes.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: h.machines),
          ChangeNotifierProvider.value(value: h.fleet),
          ChangeNotifierProvider.value(value: h.appSettings),
          ChangeNotifierProvider.value(value: h.terminalSettings),
          ChangeNotifierProvider.value(value: h.agentScreens),
          ChangeNotifierProvider<LocalRuntimes>.value(value: runtimes),
          ChangeNotifierProvider<LocalRuntimeService?>.value(value: debian),
          Provider<PanePreviews>.value(value: h.previews),
          attentionSetProvider(),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const HomeShell()),
      ),
    );
    await settle(tester);

    expect(find.text('Debian 13 (Local)'), findsOneWidget);
    expect(find.text('Arch Linux (Local)'), findsOneWidget);
    expect(find.textContaining('GitHub Releases (github.com)'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('download-local-$localArchMachineId')));
    await settle(tester);
    expect(arch.initializeCalled, isTrue);

    await teardownUi(tester, h);
  });
}
