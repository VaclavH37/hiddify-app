@Tags(['design'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Executable versions of the decisions recorded in
/// `docs/upstream/DESIGN-INVARIANTS.md`.
///
/// These are deliberately unlike the rest of the suite: they assert on *source
/// and build files* rather than on behaviour. That is the point. Each one guards
/// a decision whose regression is silent — re-adding a dependency, restoring a
/// permission, dropping a build flag — and which every behavioural test in the
/// repo would happily stay green through. They exist because the upstream
/// catch-up will be applying commits from a codebase that made the opposite
/// choice in each case.
///
/// The Go-side counterparts live in `hiddify-core/v2/{config,hcore}`:
/// no FakeIP, no `experimental.debug` listener, no ungated `SaveCurrentConfig`
/// call, nothing serving `http.DefaultServeMux`.
void main() {
  group('Sentry stays removed', () {
    // Removed entirely, including the native crashpad checkouts under external/.
    // Upstream still ships it, so any merge that touches pubspec or bootstrap is
    // a chance for it to come back — and it would come back as ambient telemetry
    // from a VPN client, reporting on users who cannot see it happening.
    // DESIGN-INVARIANTS.md#no-sentry

    test('no sentry dependency in pubspec.yaml', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final offenders = const ['sentry_flutter', 'sentry_dart_plugin', 'sentry:'].where(pubspec.contains).toList();
      expect(
        offenders,
        isEmpty,
        reason:
            'pubspec.yaml declares $offenders. Sentry was removed from this '
            'fork; see DESIGN-INVARIANTS.md#no-sentry.',
      );
    });

    test('no sentry package resolved in pubspec.lock', () {
      final lock = File('pubspec.lock').readAsStringSync();
      expect(
        RegExp(r'^\s{2}sentry\w*:', multiLine: true).hasMatch(lock),
        isFalse,
        reason:
            'pubspec.lock resolves a sentry package, so something still '
            'depends on it transitively.',
      );
    });

    test('no sentry import anywhere in lib/', () {
      final offenders = _dartFilesUnder(
        'lib',
      ).where((f) => f.readAsStringSync().contains("package:sentry")).map((f) => f.path).toList();
      expect(offenders, isEmpty, reason: 'sentry imported by: $offenders');
    });
  });

  group('the test suite owns its own dependencies', () {
    // flutter_test arrived from upstream commented out, and for a long time
    // nothing noticed: every file under test/ compiled anyway, because
    // accessibility_tools and dynamic_color happen to depend on it. That made
    // the whole suite a hostage of two UI packages — and this fork prunes
    // dependencies (aeb4dc15 dropped nine at once), with accessibility_tools
    // used at exactly one site behind a kDebugMode flag.
    //
    // Losing it would not have failed loudly here; it would have failed as
    // 'Target of URI doesn't exist' across sixty files at once.

    test('flutter_test is a declared dev dependency, not a transitive one', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(
        RegExp(r'^\s{2}flutter_test:\s*$', multiLine: true).hasMatch(pubspec),
        isTrue,
        reason:
            'pubspec.yaml does not declare flutter_test under '
            'dev_dependencies. Every file in test/ then imports a package '
            'this project does not depend on, which is both 30 analyzer infos '
            'and a suite that stops compiling the moment an unrelated UI '
            'package is dropped.',
      );
    });

    test('the lockfile resolves it as a direct dev dependency', () {
      final lock = File('pubspec.lock').readAsStringSync();
      // \s+ rather than \n: this file is CRLF on a Windows checkout.
      final entry = RegExp(r'^  flutter_test:\s+dependency: (.+?)\s*$', multiLine: true).firstMatch(lock);
      expect(entry, isNotNull, reason: 'pubspec.lock has no flutter_test entry');
      expect(
        entry!.group(1),
        '"direct dev"',
        reason:
            'flutter_test resolves as ${entry.group(1)}. If that is '
            '`transitive`, the pubspec declaration was removed and the suite '
            'is once again compiling only by accident.',
      );
    });
  });

  group('Play compliance', () {
    // QUERY_ALL_PACKAGES was dropped together with the per-app-proxy feature.
    // It is a sensitive permission that requires a declaration and blocks
    // release without one. Upstream still requests it for per-app proxy, so any
    // manifest change coming from upstream can silently reinstate it.
    // DESIGN-INVARIANTS.md#no-query-all-packages
    test('QUERY_ALL_PACKAGES is not requested in any manifest', () {
      for (final manifest in _filesNamed('android', 'AndroidManifest.xml')) {
        // Strip XML comments first: main/AndroidManifest.xml documents the
        // removal in prose, and a naive substring search would flag its own
        // explanation.
        final xml = manifest.readAsStringSync().replaceAll(RegExp('<!--.*?-->', dotAll: true), '');
        expect(
          xml.contains('QUERY_ALL_PACKAGES'),
          isFalse,
          reason:
              '${manifest.path} requests QUERY_ALL_PACKAGES. It blocks Play '
              'release without a sensitive-permission declaration and was '
              'removed with per-app proxy.',
        );
      }
    });
  });

  group('rule-set downloads go only through the tunnel', () {
    // A connected client refreshes its rule-sets from the Rayn mirror. The fetch
    // must ride the tunnel: a direct one would show the local network which
    // lists this client loads, and inside a censored network the mirror may not
    // be reachable any other way. The shipped mirror address must be a Rayn host,
    // never an upstream or vendor URL, or the bundle's other reason for existing
    // (no runtime fingerprint) is gone too.
    // DESIGN-INVARIANTS.md#ruleset-downloads-tunnel-only
    test('the updater fetches through the core only', () {
      final updater = File('lib/core/rulesets/ruleset_updater.dart').readAsStringSync();
      expect(updater, contains('getBytes('));
      expect(
        RegExp(r'getBytes\([^;]*proxyOnly: true').hasMatch(updater),
        isTrue,
        reason: 'every rule-set fetch must pass proxyOnly: true',
      );
      expect(updater, isNot(contains('directOnly')));
      expect(updater, isNot(contains('proxyOnly: false')));
    });

    test('the shipped mirror address is not an upstream or vendor host', () {
      final constants = File('lib/core/model/constants.dart').readAsStringSync();
      final shipped = RegExp('_rulesetMirrorBase = "([^"]*)"').firstMatch(constants)?.group(1);
      expect(shipped, isNotNull, reason: 'Constants._rulesetMirrorBase not found');
      for (final banned in ['github', 'hiddify', 'sagernet', 'jsdelivr']) {
        expect(shipped!.toLowerCase(), isNot(contains(banned)));
      }
      if (shipped!.isNotEmpty) expect(shipped, startsWith('https://'));
    });
  });

  group('the fast failover judges the hub by every location', () {
    // The core's main stream carries only each group's chosen entry, and the
    // re-test used to test only the active location, so one location failing
    // behind a healthy hub read as a dead hub (live, 2026-10-18).
    final groups = File('lib/features/proxy/active/active_outbound_groups.dart').readAsStringSync();
    final ladder = File(
      'lib/features/profile/notifier/profiles_update_notifier.dart',
    ).readAsStringSync().replaceAll('\r\n', '\n');

    test('it reads the full outbounds stream, not the chosen entries alone', () {
      expect(groups, contains('.watchProxies()'));
      expect(groups, isNot(contains('.watchActiveProxies()')));
    });

    test('its re-test covers every location, and it judges them all', () {
      final start = ladder.indexOf('Future<void> _retestEveryLocation()');
      expect(start, isNonNegative, reason: 'the re-test of every location not found');
      expect(ladder.substring(start, ladder.indexOf('\n  }\n', start)), contains('_groupTags'));
      expect(ladder, contains('urlTestSnapshotOf(groups)'));
    });
  });

  group('an app-driven core start survives leaving the app', () {
    // On iOS the tunnel comes up first and then waits for the app's `Start`
    // over gRPC. An app suspended in between left a VPN with nothing behind
    // it until the user came back: 15 s in the 2026-10-19 failover test, and
    // for good had they not.
    final service = File('lib/hiddifycore/rayn_core_service.dart').readAsStringSync().replaceAll('\r\n', '\n');
    final ladder = File(
      'lib/features/profile/notifier/profiles_update_notifier.dart',
    ).readAsStringSync().replaceAll('\r\n', '\n');
    final mobile = File('lib/hiddifycore/core_interface/core_interface_mobile.dart').readAsStringSync();
    final handler = File('ios/Runner/Handlers/MethodHandler.swift').readAsStringSync().replaceAll('\r\n', '\n');

    String body(String source, String signature) {
      final start = source.indexOf(signature);
      expect(start, isNonNegative, reason: '$signature not found');
      return source.substring(start, source.indexOf('\n  }\n', start));
    }

    test('every core start holds background time until the core runs', () {
      expect(body(service, 'TaskEither<ConnectionFailure, Unit> start('), contains('core.withBackgroundTime('));
    });

    test('a hub switch and a return to the primary hold it through the probe', () {
      expect(
        body(ladder, 'Future<void> _failOverToStandby('),
        contains('withBackgroundTime(() => _failOverToStandbyLocked('),
      );
      expect(body(ladder, 'Future<void> _returnToPrimary('), contains('withBackgroundTime(() => _restartOnPrimary('));
    });

    test('the hold is asked for on iOS only, through the Runner', () {
      expect(mobile, contains('PlatformUtils.isIOS ? _backgroundTime.hold(body) : body()'));
      expect(mobile, contains('"begin_background_task"'));
      expect(mobile, contains('"end_background_task"'));
      expect(handler, contains('case "begin_background_task":'));
      expect(handler, contains('case "end_background_task":'));
      // The handler is compiled for macOS too, which has no UIApplication.
      final begin = handler.indexOf('beginBackgroundTask(withName:');
      expect(begin, isNonNegative);
      expect(handler.lastIndexOf('#if os(iOS)', begin), greaterThan(handler.lastIndexOf('#endif', begin)));
    });
  });

  test('the iPhone plan screen gets its free trial from StoreKit', () {
    // It was hard-coded to "no trial" from before App Store Connect had one, so
    // iPhone users met the trial only on Apple's own sheet. Eligibility is part
    // of it: someone who already had the trial must not be offered it again.
    final billing = _withoutLineComments(
      File('ios/Runner/Billing/RaynBillingHandler.swift').readAsStringSync().replaceAll('\r\n', '\n'),
      '//',
    );
    expect(billing, contains('subscription.introductoryOffer?.paymentMode == .freeTrial'));
    expect(billing, contains('await subscription.isEligibleForIntroOffer'));
    expect(billing, isNot(contains('isTrial: false')));
  });

  group('the iOS app adopts the UIScene lifecycle', () {
    // iOS 27 refuses to launch an app built with the iOS 27 SDK that still uses
    // the app-delegate lifecycle: UIKit stops it during launch (EXC_BREAKPOINT in
    // _UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption). 1.6.4 was
    // the first build made with Xcode 27 and closed on every iOS 27 device. The
    // three parts below only work together: the manifest makes the app
    // scene-based, which moves the Flutter view's creation after launch, which
    // is why registration has to wait for the engine, and which is why links
    // need a plugin that listens on the scene.
    final plist = File('ios/Runner/Info.plist').readAsStringSync().replaceAll('\r\n', '\n');
    final delegate = _withoutLineComments(
      File('ios/Runner/AppDelegate.swift').readAsStringSync().replaceAll('\r\n', '\n'),
      '//',
    );

    String body(String source, String signature) {
      final start = source.indexOf(signature);
      expect(start, isNonNegative, reason: '$signature not found');
      return source.substring(start, source.indexOf('\n    }\n', start));
    }

    test('Info.plist declares one scene, run by FlutterSceneDelegate, from the Main storyboard', () {
      expect(plist, contains('<key>UIApplicationSceneManifest</key>'));
      expect(RegExp(r'<key>UIApplicationSupportsMultipleScenes</key>\s*<false/>').hasMatch(plist), isTrue);
      expect(
        RegExp(r'<key>UISceneDelegateClassName</key>\s*<string>FlutterSceneDelegate</string>').hasMatch(plist),
        isTrue,
      );
      expect(RegExp(r'<key>UISceneStoryboardFile</key>\s*<string>Main</string>').hasMatch(plist), isTrue);
    });

    test('nothing registers at launch: there is no engine yet under scenes', () {
      final launch = body(delegate, 'didFinishLaunchingWithOptions');
      expect(launch, isNot(contains('register')));
      expect(delegate, isNot(contains('self.registrar(')));
    });

    test('every channel and plugin registers on the implicit engine', () {
      expect(delegate, contains('FlutterImplicitEngineDelegate'));
      final engine = body(delegate, 'func didInitializeImplicitFlutterEngine(');
      for (final handler in const [
        'MethodHandler',
        'PlatformMethodHandler',
        'FileMethodHandler',
        'StatusEventHandler',
        'AlertsEventHandler',
        'RaynBillingHandler',
      ]) {
        expect(engine, contains('$handler.register(with: registry.registrar(forPlugin: $handler.name)!)'));
      }
      expect(engine, contains('GeneratedPluginRegistrant.register(with: registry)'));
    });

    test('app_links is 7 or later, the first version that listens on the scene', () {
      // 6.x registers only as an application delegate, and under scenes iOS no
      // longer calls application(_:open:options:), so every rayn:// link would
      // be dropped without an error.
      final lock = File('pubspec.lock').readAsStringSync().replaceAll('\r\n', '\n');
      final entry = RegExp(r'^  app_links:\n(?:    .*\n)*?    version: "(\d+)\.', multiLine: true).firstMatch(lock);
      expect(entry, isNotNull, reason: 'app_links not found in pubspec.lock');
      expect(int.parse(entry!.group(1)!), greaterThanOrEqualTo(7));
    });
  });

  group('a start in progress is not shown as disconnected', () {
    // The core reports a plain STOPPED until the app's Start reaches it; on iOS
    // that read as Disconnected for 3.2 s mid-failover (2026-10-19).
    final service = File('lib/hiddifycore/rayn_core_service.dart').readAsStringSync().replaceAll('\r\n', '\n');

    test('every start runs with the flag set', () {
      final start = service.indexOf('TaskEither<ConnectionFailure, Unit> start(');
      expect(start, isNonNegative);
      expect(service.substring(start, service.indexOf('\n  }\n', start)), contains('_whileStarting(() => _start('));
    });

    test("the status stream asks before publishing the core's status", () {
      final listener = service.indexOf('Future<void> startListeningStatus(');
      expect(listener, isNonNegative);
      final body = service.substring(listener, service.indexOf('\n  }\n', listener));
      final asks = body.indexOf('coreStatusIsNews(status, startInFlight: _startInFlight)');
      expect(asks, isNonNegative);
      expect(asks, lessThan(body.indexOf('statusController.add(currentState)')));
    });
  });

  group('the probe after a restart gets a second chance', () {
    // A fresh core can drop the first probe while its location group settles:
    // on 2026-10-19 only the HTTP client's own retry kept an Android client
    // from reverting to the blocked hub.
    final ladder = File(
      'lib/features/profile/notifier/profiles_update_notifier.dart',
    ).readAsStringSync().replaceAll('\r\n', '\n');

    String body(String signature) {
      final start = ladder.indexOf(signature);
      expect(start, isNonNegative, reason: '$signature not found');
      return ladder.substring(start, ladder.indexOf('\n  }\n', start));
    }

    for (final signature in ['Future<void> _failOverToStandbyLocked(', 'Future<void> _restartOnPrimary(']) {
      test('${signature.split(' ').last} probes with the retry', () {
        final source = body(signature);
        expect(source, contains('_tunnelCarriesTrafficAfterRestart(profile.url)'));
        expect(source, isNot(contains('_tunnelCarriesTraffic(profile.url)')));
      });
    }
  });

  group("the core's log stream survives a connection reset", () {
    // A reset kills every stream on desktop's single channel, and only setup()
    // opened the log stream there: after the first live failover on Windows
    // (2026-10-18) no core line reached the app for the rest of the session.
    final service = File('lib/hiddifycore/rayn_core_service.dart').readAsStringSync().replaceAll('\r\n', '\n');

    test('every start reopens a dead log stream, before the core starts', () {
      final start = service.indexOf('TaskEither<ConnectionFailure, Unit> start(');
      expect(start, isNonNegative);
      final reopen = service.indexOf('_reopenLogStreamIfDead()', start);
      final setupBackground = service.indexOf('core.setupBackground(', start);
      expect(reopen, isNonNegative, reason: 'start() must reopen a dead log stream');
      expect(reopen, lessThan(setupBackground), reason: "before the start, so the start's own lines are caught");
    });

    test('a stream that ends is dropped from the registry the reopen checks', () {
      final listen = service.indexOf('Future<StreamSubscription<T>?> listenSingle<T>(');
      expect(listen, isNonNegative);
      expect(service.indexOf('onDone:', listen), isNonNegative);
    });

    // Android keeps one log listener because the VPN service shares the app's
    // process (upstream 1685304f). Moved to a process of its own, the skipped
    // listener would be the only one carrying the service's lines.
    test("Android's single log listener rests on the VPN service sharing the app's process", () {
      final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest.replaceAll(RegExp('<!--.*?-->', dotAll: true), ''), isNot(contains('android:process')));
      final mobile = File('lib/hiddifycore/core_interface/core_interface_mobile.dart').readAsStringSync();
      expect(mobile, contains('bool get coreSharesProcess => Platform.isAndroid;'));
    });

    test('with the background listener left out, Android reopens the foreground one', () {
      final reopen = service.indexOf('Future<void> _reopenLogStreamIfDead()');
      expect(reopen, isNonNegative);
      expect(
        service.substring(reopen, service.indexOf('\n  }\n', reopen)),
        contains('core.isSingleChannel() || core.coreSharesProcess'),
      );
    });
  });

  group('a sign-in caches the standby config', () {
    // A blocked primary can only fail over to a cached standby config. The
    // scheduled path fetches one only after a scheduled refresh, and a sign-in
    // counts as the last refresh: live on 2026-10-17, a fresh sign-in got
    // "failover is not available (… standby cached: false …)" for its whole
    // first hour.
    final notifier = File(
      'lib/features/profile/notifier/profiles_update_notifier.dart',
    ).readAsStringSync().replaceAll('\r\n', '\n');
    final import = File(
      'lib/features/profile/notifier/profile_notifier.dart',
    ).readAsStringSync().replaceAll('\r\n', '\n');

    test('a successful import starts the fetch', () {
      final success = import.indexOf('"successfully added profile"');
      expect(success, isNonNegative, reason: 'the import success log line not found');
      final call = import.indexOf('.cacheStandbyAfterSignIn()', success);
      expect(call, isNonNegative, reason: 'the import success path must cache the standby config');
      expect(call, lessThan(import.indexOf('return unit;', success)));
    });

    test("the sign-in fetch skips the scheduled path's due rules", () {
      final start = notifier.indexOf('Future<void> cacheStandbyAfterSignIn()');
      final end = notifier.indexOf('Future<void> _fetchStandby(');
      expect(start, isNonNegative);
      expect(end, greaterThan(start));
      final body = notifier.substring(start, end);
      expect(body, isNot(contains('standbyRefreshDue(')));
      // The stamp dates the previous profile's cache; left in place it would
      // also hold off the scheduled retry after a failed fetch.
      final cleared = body.indexOf('remove(standbyCachedAtKey)');
      expect(cleared, isNonNegative, reason: "the previous profile's cache stamp must not survive a sign-in");
      expect(cleared, lessThan(body.indexOf('_fetchStandby(')));
    });
  });

  group('a tunnel killed by local IP routing is not a hub failure', () {
    // With IPv4 forwarding on for the egress adapter (Windows), the core's own
    // connections are routed back into the tunnel and refused: every hub looks
    // dead from this PC. Failing over would restart the core onto a standby
    // hub that fails the same way and report the primary to the middleware as
    // blocked; a failed check would feed the same wrong verdict into its hub
    // health counts. So every place the ladder acts on a dead tunnel asks
    // first, after its last await.
    final ladder = File(
      'lib/features/profile/notifier/profiles_update_notifier.dart',
    ).readAsStringSync().replaceAll('\r\n', '\n');

    test('the URL-test fast path asks before failing over', () {
      final start = ladder.indexOf('Future<void> _failOverOnUrlTestFailure()');
      final end = ladder.indexOf('bool _localRoutingExplains(');
      expect(start, isNonNegative);
      expect(end, greaterThan(start));
      final body = ladder.substring(start, end);
      final asks = body.indexOf('_localRoutingExplains(');
      expect(asks, isNonNegative, reason: 'the fast path must consult local routing');
      expect(asks, lessThan(body.indexOf('_failOverToStandby(')));
      final clock = body.indexOf('_clockExplains(');
      expect(clock, isNonNegative, reason: 'the fast path must consult the device clock');
      expect(clock, lessThan(body.indexOf('_failOverToStandby(')));
    });

    test('the fast path follows the core session instead of subscribing once', () {
      // The core's URL-test stream ends with its session. One subscription
      // taken when the notifier was built was dead five seconds after a desktop
      // launch, so the fast failover never ran there (production 1.6.2 log,
      // 2026-10-16). activeOutboundGroupsProvider re-opens it on every start.
      expect(ladder, isNot(contains('.watchActiveProxies()')));
      expect(ladder, contains('ref.listen(activeOutboundGroupsProvider'));
    });

    test('a dead session with the clock unread reads it once the core stops', () {
      // On iOS and desktop the app's own requests die with the tunnel, so a
      // wrong clock can only be read after it. Without this, a user whose
      // failover was held off by the offline backoff saw "No response" and
      // no warning (Windows, 2026-11-08).
      expect(ladder, contains('if (!running) _readClockAfterDeadSession();'));
      final body = ladder.substring(ladder.indexOf('void _readClockAfterDeadSession()'));
      expect(body.indexOf('_failoverInFlight'), lessThan(body.indexOf('trigger()')));
    });

    test('the fast path starts afresh with every core session', () {
      // A verdict holds for the rest of its session (UrlTestWatch). The reset
      // that ends it must not wait for the stream's empty list, which can come
      // too late for a pending timer or not at all for a quick restart.
      expect(ladder, contains('ref.listen(serviceRunningProvider, (_, _) => _resetUrlTestWatch())'));
    });

    test('no failed check is recorded without asking', () {
      for (final failed in ['_recordCheck(failed: true)', '_recordCheck(failed: !carrying)']) {
        final at = ladder.indexOf(failed);
        expect(at, isNonNegative, reason: '$failed not found');
        final before = ladder.substring(ladder.lastIndexOf('\n\n', at), at);
        expect(
          before,
          contains('_localRoutingExplains('),
          reason: '$failed must be preceded by the local routing check',
        );
        // A device clock more than 60 s off makes every hub refuse the
        // REALITY handshake: the same false hub failure, on every platform.
        expect(before, contains('_clockExplains('), reason: '$failed must be preceded by the device clock check');
      }
      expect(RegExp(r'_recordCheck\(failed: true\)').allMatches(ladder).length, 1);
    });
  });

  group('self-update exists only in the Windows EXE build', () {
    // The updater installs code as administrator, and Google Play forbids an
    // app that updates itself outside the store; the App Store answer says the
    // app has no update-check host. So it is compiled into the Windows EXE
    // build alone: only `windows-exe-release` defines RAYN_SELF_UPDATE, and
    // every use outside lib/core/app_update/ sits behind the constant, which
    // the compiler folds away everywhere else.
    // DESIGN-INVARIANTS.md#self-update-windows-exe-only
    // DESIGN-INVARIANTS.md#update-integrity
    // DESIGN-INVARIANTS.md#update-downloads-tunnel-only
    final makefile = File('Makefile').readAsStringSync();
    final recipes = _makeRecipes(makefile);
    final libSources = {
      for (final file in Directory('lib').listSync(recursive: true).whereType<File>())
        if (file.path.endsWith('.dart')) file.path.replaceAll(r'\', '/'): file.readAsStringSync(),
    };

    test('only windows-exe-release defines RAYN_SELF_UPDATE', () {
      expect(
        [
          for (final MapEntry(:key, :value) in recipes.entries)
            if (value.contains('RAYN_SELF_UPDATE')) key,
        ],
        ['windows-exe-release'],
      );
      expect(
        makefile.split('\n').where((line) => !line.trimLeft().startsWith('#') && line.contains('RAYN_SELF_UPDATE')),
        hasLength(1),
        reason: 'set once, in that recipe; never in FF_DART_DEFINES or another variable',
      );
    });

    test('every use outside the module sits behind the constant', () {
      for (final MapEntry(key: path, value: source) in libSources.entries) {
        if (path.startsWith('lib/core/app_update/')) continue;
        if (!source.contains('package:hiddify/core/app_update/')) continue;
        expect(source, contains('kSelfUpdate &&'), reason: '$path uses the updater without the kSelfUpdate gate');
      }
    });

    test('the signing code never ships: only the publish tool and the tests use it', () {
      for (final MapEntry(key: path, value: source) in libSources.entries) {
        expect(source, isNot(contains('app_update/update_signing.dart')), reason: path);
      }
    });

    test('the installer is downloaded beside the executable, never to a user-writable folder', () {
      // Program Files is writable by administrators only. The app and the
      // installer run elevated, so a per-user folder would let any process
      // swap the file between the check and the launch.
      final install = libSources['lib/core/app_update/update_install.dart']!;
      expect(install, contains('Platform.resolvedExecutable'));
      for (final MapEntry(key: path, value: source) in libSources.entries) {
        if (!path.startsWith('lib/core/app_update/')) continue;
        for (final userWritable in [
          'systemTemp',
          'getTemporaryDirectory',
          'getApplicationSupportDirectory',
          'appDirectoriesProvider',
          'Platform.environment',
        ]) {
          expect(source, isNot(contains(userWritable)), reason: '$path: $userWritable');
        }
      }
    });

    test('the installer is checked against the manifest right before it is started, and started once', () {
      final checker = libSources['lib/core/app_update/app_update_checker.dart']!;
      final check = checker.indexOf('installerProblem(');
      final launch = checker.indexOf('Process.start(');
      expect(check, isNonNegative, reason: 'the downloaded file must be verified');
      expect(launch, greaterThan(check), reason: 'verify, then launch');
      expect('Process.start('.allMatches(checker), hasLength(1));
      for (final MapEntry(key: path, value: source) in libSources.entries) {
        if (path == 'lib/core/app_update/app_update_checker.dart' || !path.startsWith('lib/core/app_update/')) {
          continue;
        }
        expect(source, isNot(contains('Process.')), reason: '$path starts processes outside the checked path');
      }
    });

    test('the manifest and the installer come through the core only', () {
      final checker = libSources['lib/core/app_update/app_update_checker.dart']!;
      final calls = RegExp(r'\.(getBytes|downloadToFile)\(').allMatches(checker).toList();
      expect(calls.map((m) => m.group(1)).toSet(), {'getBytes', 'downloadToFile'});
      for (final call in calls) {
        final arguments = checker.substring(call.end, checker.indexOf(';', call.end));
        expect(arguments, contains('proxyOnly: true'), reason: 'every ${call.group(1)} must pass proxyOnly: true');
      }
      expect(checker, isNot(contains('directOnly')));
      expect(checker, isNot(contains('proxyOnly: false')));
    });

    test('releases come from the Rayn host over https and must carry a pinned signature', () {
      final check = libSources['lib/core/app_update/update_check.dart']!;
      expect(RegExp("_appUpdateBase = '([^']*)'").firstMatch(check)?.group(1), 'https://cdn.raynlabs.io');
      expect(
        RegExp(
          r"^\s*'[a-z0-9-]+': '[A-Za-z0-9+/=]{88}',$",
          multiLine: true,
        ).hasMatch(libSources['lib/core/app_update/update_keys.dart']!),
        isTrue,
        reason: 'with no pinned key no release can ever verify',
      );
    });
  });

  group('shipped artifacts are obfuscated', () {
    // --obfuscate --split-debug-info is the layer that makes the masked
    // rayn:// key tables worth having. Losing it on one platform is invisible
    // until someone pulls the artifact apart.
    // DESIGN-INVARIANTS.md#obfuscate-shipped-artifacts
    //
    // Note obfuscation does NOT strip string literals — that is why key-path
    // logging is kDebugMode-gated separately.
    const leafReleaseTargets = [
      'android-apk-release',
      'android-aab-release',
      'windows-zip-release',
      'windows-exe-release',
      'windows-msix-release',
      'linux-deb-release',
      'linux-appimage-release',
      // Not macos-release: it is retired and only fails, because the Mac
      // client ships through the Mac App Store rather than as a DMG/PKG.
      'ios-release',
    ];

    final makefile = File('Makefile').readAsStringSync();
    final recipes = _makeRecipes(makefile);

    test('FF_OBFUSCATE is defined and carries both flags', () {
      final definition = RegExp(r'^FF_OBFUSCATE\s*=\s*(.+)$', multiLine: true).firstMatch(makefile)?.group(1);
      expect(definition, isNotNull, reason: 'FF_OBFUSCATE is not defined in the Makefile');
      expect(definition, contains('obfuscate'));
      expect(definition, contains('split-debug-info'));
    });

    for (final target in leafReleaseTargets) {
      test('$target passes \$(FF_OBFUSCATE)', () {
        final recipe = recipes[target];
        expect(
          recipe,
          isNotNull,
          reason:
              'target "$target" no longer exists in the Makefile — if it was '
              'renamed, update this list; if it was removed, remove it here too.',
        );
        expect(recipe, contains(r'$(FF_OBFUSCATE)'), reason: 'release target "$target" builds without --obfuscate.');
      });
    }
  });

  group('Android release runs R8', () {
    // Play scores the DEX code of every bundle for obfuscation, shrinking and
    // optimization and wants 25% in each. 1.6.2 scored 1%: minifyEnabled false
    // kept R8 off, and nothing noticed. The keeps on the Go bridge are the
    // other half — a minified build that strips them still builds and signs,
    // then fails at connect.
    // DESIGN-INVARIANTS.md#android-release-r8
    final gradle = _withoutLineComments(File('android/app/build.gradle').readAsStringSync(), '//');
    final rules = _withoutLineComments(File('android/app/proguard-rules.pro').readAsStringSync(), '#');
    final makefile = File('Makefile').readAsStringSync();
    final recipes = _makeRecipes(makefile);

    test('the release build minifies', () {
      expect(gradle, contains('minifyEnabled true'));
      expect(
        gradle,
        isNot(contains('minifyEnabled false')),
        reason: 'R8 is off again, so every Play DEX score falls to ~1%.',
      );
    });

    for (final keep in const [
      '-keep class go.** { *; }',
      '-keep class com.raynlabs.core.** { *; }',
      '-keep class com.raynlabs.app.** { *; }',
    ]) {
      test('proguard-rules.pro has `$keep`', () {
        expect(
          rules,
          contains(keep),
          reason:
              'Go finds the bridge classes and our callbacks by name over '
              'JNI; R8 renames or removes them without this keep.',
        );
      });
    }

    for (final option in const ['-ignorewarnings', '-dontobfuscate', '-dontshrink', '-dontoptimize']) {
      test('proguard-rules.pro does not use $option', () {
        expect(
          rules,
          isNot(contains(option)),
          reason:
              '$option hides missing classes or zeroes a Play DEX score '
              'for the whole app.',
        );
      });
    }

    test('archive-r8-mapping fails a build that left no mapping', () {
      final definition = RegExp(
        r'^define archive-r8-mapping\n([\s\S]*?)^endef',
        multiLine: true,
      ).firstMatch(makefile.replaceAll('\r\n', '\n'))?.group(1);
      expect(definition, isNotNull, reason: 'archive-r8-mapping is not defined in the Makefile');
      expect(definition, contains('mapping.txt'));
      expect(definition, contains('exit 1'));
    });

    for (final target in const ['android-apk-release', 'android-aab-release']) {
      test('$target clears, then archives, the R8 mapping', () {
        final recipe = recipes[target];
        expect(recipe, isNotNull, reason: 'target "$target" no longer exists in the Makefile');
        expect(
          recipe,
          contains(r'rm -rf $(R8_MAPPING_DIR)'),
          reason:
              'without the delete, a mapping left by an earlier build is '
              'archived and R8 being off goes unnoticed.',
        );
        expect(recipe, contains(r'$(call archive-r8-mapping,'));
      });
    }
  });

  group('Apple builds cannot fetch upstream prebuilt cores', () {
    // ios-libs and macos-libs used to curl Hiddify's compiled core straight into
    // the path the Xcode project bundles, and ios-prepare / macos-prepare
    // depended on them, so a routine prepare staged someone else's binary for
    // shipping and the build succeeded. Both targets now only fail, and the
    // prepare targets no longer depend on them.
    // DESIGN-INVARIANTS.md#never-adopt-prebuilt-core-url
    //
    // Scoped to Apple: windows-prepare and the android/linux prepares still
    // depend on their download targets. A Windows build carrying upstream's core
    // at least fails on the DLL name; a macOS one did not.
    final recipes = _makeRecipes(File('Makefile').readAsStringSync());

    for (final target in const ['ios-libs', 'macos-libs']) {
      test('$target downloads nothing and fails', () {
        final recipe = recipes[target];
        expect(recipe, isNotNull, reason: 'target "$target" no longer exists in the Makefile');
        expect(recipe, isNot(contains('curl')), reason: '$target fetches a prebuilt core again.');
        expect(recipe, contains('exit 1'), reason: '$target no longer fails.');
      });
    }

    for (final target in const ['ios-prepare', 'macos-prepare']) {
      test('$target does not depend on a download target', () {
        final recipe = recipes[target];
        expect(recipe, isNotNull, reason: 'target "$target" no longer exists in the Makefile');
        final prerequisites = recipe!.split('\n').first;
        expect(
          prerequisites,
          isNot(contains('-libs')),
          reason: '$target depends on a *-libs target again: $prerequisites',
        );
      });
    }
  });

  group('the Mac App Store build', () {
    // The macOS client is a sandboxed app whose tunnel runs in the RaynTunnel
    // packet-tunnel app extension. Each property below can be lost by an edit
    // that still builds, and each loss surfaces late: as an App Review
    // rejection, a crash on a customer's Mac, or Flutter linked into the
    // extension. Most of the project is written by
    // tool/configure_macos_xcodeproj.rb; re-run that rather than hand-editing
    // project.pbxproj.
    String read(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');
    String withoutComments(String xml) => xml.replaceAll(RegExp('<!--.*?-->', dotAll: true), '');
    bool hasTrueKey(String plist, String key) => RegExp('<key>${RegExp.escape(key)}</key>\\s*<true/>').hasMatch(plist);

    final pbxproj = read('macos/Runner.xcodeproj/project.pbxproj');
    final tunnelConfigs = _buildConfigurations(
      pbxproj,
    ).where((b) => b.contains('INFOPLIST_FILE = RaynTunnel/Info.plist;')).toList();

    test('the shipped entitlements are sandboxed, JIT-free and packet-tunnel only', () {
      for (final path in ['macos/Runner/Release.entitlements', 'macos/RaynTunnel/RaynTunnel.entitlements']) {
        final plist = withoutComments(read(path));
        expect(
          hasTrueKey(plist, 'com.apple.security.app-sandbox'),
          isTrue,
          reason: '$path is not sandboxed. The Mac App Store refuses an unsandboxed app.',
        );
        expect(
          plist.contains('com.apple.security.cs.allow-jit'),
          isFalse,
          reason: '$path allows JIT. Only DebugProfile.entitlements needs it, for the Dart VM.',
        );
        expect(plist, contains('<string>packet-tunnel-provider</string>'), reason: path);
        expect(
          plist.contains('systemextension'),
          isFalse,
          reason: '$path asks for a system-extension provider; the Mac client is an app extension.',
        );
      }
    });

    test('the extension exists and never links Flutter or a pod', () {
      expect(tunnelConfigs, hasLength(3), reason: 'expected Debug, Release and Profile configurations for RaynTunnel');
      for (final block in tunnelConfigs) {
        final flags = RegExp('OTHER_LDFLAGS = ([^;]+);').firstMatch(block)?.group(1);
        expect(
          flags,
          '"-lresolv"',
          reason:
              'RaynTunnel OTHER_LDFLAGS is $flags. It must not inherit: the '
              'project-level configurations include the Pods-Runner settings, so '
              r'$(inherited) links FlutterMacOS and every plugin into the extension.',
        );
      }
    });

    test('the extension version tracks pubspec', () {
      // The macOS twin of the iOS check in "one version, not four": a mismatched
      // extension version fails App Store Connect validation (ITMS-90473).
      for (final block in tunnelConfigs) {
        expect(block, contains(r'MARKETING_VERSION = "$(FLUTTER_BUILD_NAME)";'));
        expect(block, contains(r'CURRENT_PROJECT_VERSION = "$(FLUTTER_BUILD_NUMBER)";'));
      }
    });

    test('no upstream core or Hiddify name is left in the project', () {
      expect(
        pbxproj.contains('hiddify-core.dylib'),
        isFalse,
        reason: 'the FFI dylib is retired on macOS; the core is RaynCore.xcframework',
      );
      for (final path in [
        'macos/Runner.xcodeproj/project.pbxproj',
        'macos/Runner.xcodeproj/xcshareddata/xcschemes/Runner.xcscheme',
        'macos/Runner/Base.lproj/MainMenu.xib',
      ]) {
        expect(read(path).toLowerCase().contains('hiddify'), isFalse, reason: '$path names Hiddify');
      }
    });

    test('macOS 12 is the floor everywhere', () {
      // Go 1.25, which builds the core, supports macOS 12 and later. A lower
      // target in the project or the Podfile builds, and then fails at launch.
      final targets = RegExp(
        'MACOSX_DEPLOYMENT_TARGET = ([0-9.]+);',
      ).allMatches(pbxproj).map((m) => m.group(1)).toSet();
      expect(targets, {'12.0'});
      expect(read('macos/Podfile'), contains("platform :osx, '12.0'"));
      expect(read('hiddify-core/Makefile'), contains('-macosversion=12.0'));
    });
  });

  group('the committed rayn:// key is the development one', () {
    // CORE_BUILD.md states the committed key file is generated from a throwaway
    // development secret and marked `kRaynLinkKeyIsDev = true`. It never was:
    // every revision of the file in this repo's history carries `false`, i.e.
    // the production key.
    //
    // The cause was `make rayn-link-key-dev`, which used to run the generator
    // with no flags — so it produced the dev key only if RAYN_LINK_SECRET
    // happened to be unset. It exists to be run immediately after a release
    // build, in the same shell, where the secret still IS exported. It has a
    // `--dev` flag now, and this is the assertion that would have caught it.
    //
    // What this does NOT claim: that the key is a secret. CORE_BUILD.md is
    // explicit that it ships in every published binary and is public by
    // construction. What matters here is that the flag stays a working signal —
    // once `false` is normal in the repo, it can no longer distinguish a
    // correctly-cut release from a build that skipped key generation entirely.
    //
    // Expect this to fail on a build host between `make rayn-link-key` and
    // `make rayn-link-key-dev`. That is the intended reading: the tree is
    // holding release key material and must not be committed as-is.
    test('kRaynLinkKeyIsDev is true in the committed file', () {
      final keyData = File('lib/utils/rayn_link_key_data.dart').readAsStringSync();
      expect(
        keyData.contains('const bool kRaynLinkKeyIsDev = true;'),
        isTrue,
        reason:
            'lib/utils/rayn_link_key_data.dart was generated from a real '
            'RAYN_LINK_SECRET. Run `make rayn-link-key-dev` before committing. '
            'If you are mid-release-build, this failure is correct — finish the '
            'build, then restore the dev key.',
      );
    });
  });

  group('one version, not four', () {
    // The version lives in pubspec.yaml, in ios/Runner.xcodeproj (twice per
    // build configuration) and in the MSIX config. Only `make release` ever
    // rewrote all of them together, and nobody runs it — it tags, pushes and
    // checks hiddify's own GitHub releases. So the copies rotted: the iOS
    // extension and the MSIX still carried upstream's 4.1.2 (40102) long after
    // the app shipped 1.3.x.
    //
    // That is not cosmetic on iOS. An app extension whose CFBundleVersion or
    // CFBundleShortVersionString disagrees with its containing app is rejected
    // by App Store Connect (ITMS-90473/90474), and nothing on the build host
    // says so until the upload.
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final version = RegExp(r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)$', multiLine: true).firstMatch(pubspec);

    test('pubspec declares a name+build version', () {
      expect(version, isNotNull, reason: 'pubspec.yaml has no `version: x.y.z+n` line');
    });

    test('the iOS extension tracks pubspec rather than a literal', () {
      // Accepts either arrangement: derived from Generated.xcconfig (preferred,
      // and what Base.xcconfig now makes possible for the extension target), or
      // a literal that happens to equal pubspec today. The second is allowed
      // because deriving depends on the extension seeing Generated.xcconfig,
      // which only a macOS build can prove — but a STALE literal still fails.
      final pbxproj = File('ios/Runner.xcodeproj/project.pbxproj').readAsStringSync();
      final name = version!.group(1)!;
      final build = version.group(2)!;

      // RunnerTests is deliberately excluded: it is never shipped, and its
      // configurations reference the Pods-RunnerTests xcconfigs, which do NOT
      // include Generated.xcconfig — deriving there would yield an empty
      // version. Excluded per build-configuration block rather than by cutting
      // the file at the first mention of RunnerTests, because its version
      // settings sort ahead of its PRODUCT_BUNDLE_IDENTIFIER.
      final shipped = _buildConfigurations(pbxproj).where((b) => !b.contains('RunnerTests'));

      for (final (setting, derived, literal) in [
        ('CURRENT_PROJECT_VERSION', r'$(FLUTTER_BUILD_NUMBER)', build),
        ('MARKETING_VERSION', r'$(FLUTTER_BUILD_NAME)', name),
      ]) {
        final values = shipped
            .expand((b) => RegExp('$setting = ([^;]+);').allMatches(b))
            .map((m) => m.group(1)!.replaceAll('"', ''))
            .toSet();
        final stale = values.where((v) => v != derived && v != literal).toList();
        expect(
          stale,
          isEmpty,
          reason:
              '$setting is $stale in a shipped iOS target, but pubspec says '
              '$name+$build. Set it to `$derived`, or to the literal if that '
              'build breaks. A mismatched extension version fails App Store '
              'Connect validation.',
        );
      }
    });

    test('the MSIX version matches pubspec', () {
      final msix = File('windows/packaging/msix/make_config.yaml').readAsStringSync();
      final declared = RegExp(r'^msix_version:\s*(\S+)$', multiLine: true).firstMatch(msix)?.group(1);
      expect(
        declared,
        '${version!.group(1)}.0',
        reason:
            "msix_version must be pubspec's version with a trailing .0. "
            'Note MSIX versions must increase monotonically per identity_name, '
            'so lowering this after a public release blocks upgrades.',
      );
    });
  });

  group('the shell owns the back press', () {
    // go_router keeps every shell branch mounted, and a PopScope inside a branch
    // stays registered after the user leaves it. One in the Settings branch, or
    // go_router's own guard while Settings has About open, swallowed back
    // presses meant for Home, so back could no longer close the app
    // (flutter/flutter#193098, upstream 511d2e34). Back at a branch root is
    // handled once, by ShellBackHandler around the shell.

    test('no PopScope inside the routing config', () {
      final source = _withoutLineComments(
        File('lib/core/router/go_router/routing_config_notifier.dart').readAsStringSync(),
        '//',
      );
      expect(
        source.contains('PopScope('),
        isFalse,
        reason:
            'A PopScope in a shell branch stays mounted after the user leaves it and swallows back '
            'presses meant for another branch. Handle back in ShellBackHandler instead.',
      );
    });

    test('RaynShell is wrapped in ShellBackHandler', () {
      final source = File('lib/core/router/adaptive_layout/rayn_shell.dart').readAsStringSync();
      expect(source.contains('ShellBackHandler('), isTrue, reason: 'RaynShell must own the back press.');
    });
  });

  group('an Android start waiting on a permission dialog always finishes', () {
    // MainActivity.startService answers the app's start call only after the
    // notification and VPN dialogs (upstream bb6d9785). It waits on
    // `pendingStart`, and a start that is never completed leaves every later
    // connect waiting on it. Each way a start can end must complete it.
    final activity = File('android/app/src/main/kotlin/com/raynlabs/app/MainActivity.kt').readAsStringSync();

    test('each refusal and failure finishes the start with false', () {
      // prepare() throwing, notification denied, VPN denied, starting the
      // service throwing, and onDestroy.
      expect(
        'finishStart(false)'.allMatches(activity).length,
        greaterThanOrEqualTo(5),
        reason: 'a path that ends a start without finishStart leaves later connects waiting forever',
      );
      expect(activity.contains('finishStart(true)'), isTrue, reason: 'a started service must finish the start');
    });

    test('onDestroy finishes a start still waiting on a dialog', () {
      final start = activity.indexOf('override fun onDestroy()');
      final onDestroy = start < 0 ? '' : activity.substring(start, activity.indexOf('super.onDestroy()', start));
      expect(onDestroy.contains('finishStart(false)'), isTrue);
    });

    test('the start call answers with the outcome, after the dialogs', () {
      final handler = File('android/app/src/main/kotlin/com/raynlabs/app/MethodHandler.kt').readAsStringSync();
      expect(handler.contains('success(mainActivity.startService())'), isTrue);
    });
  });

  group('replaced gRPC channels are shut down, never awaited', () {
    // setup runs again on every resume and opened new channels without closing
    // the old ones, each staying connected until its idle timeout (upstream
    // 422a7b2a); on iOS that is to the packet tunnel extension, with its tight
    // memory cap. grpc's shutdown waits for every stream still open on the
    // channel, so awaiting it would hold up setup: each call must be
    // fire-and-forget.
    for (final path in const [
      'lib/hiddifycore/core_interface/core_interface_mobile.dart',
      'lib/hiddifycore/core_interface/core_interface_desktop.dart',
    ]) {
      test(path, () {
        final source = File(path).readAsStringSync();
        final shutdowns = 'shutdown()'.allMatches(source).length;
        // Mobile replaces two channels, desktop one (its hello probe is gone).
        expect(
          shutdowns,
          greaterThanOrEqualTo(path.contains('mobile') ? 2 : 1),
          reason: 'replaced channels must be shut down',
        );
        expect(
          'shutdown().ignore()'.allMatches(source).length,
          shutdowns,
          reason: 'an awaited shutdown waits for every open stream and holds up setup',
        );
      });
    }
  });

  group('the Windows core channel is authenticated', () {
    // The desktop core used mode 3: plaintext, no authentication, so any program
    // on the machine could drive the elevated core (upstream 092b5ee7, desktop
    // half). It now uses mode 1, as mobile does: the certificate the core hands
    // over in-process, pinned, and a secret on every call.
    final source = _withoutLineComments(
      File('lib/hiddifycore/core_interface/core_interface_desktop.dart').readAsStringSync(),
      '//',
    );

    test('set up in the authenticated mode', () {
      expect(source.contains('SetupMode.GRPC_NORMAL.value'), isTrue);
      expect(source.contains('GRPC_NORMAL_INSECURE'), isFalse);
    });

    test('the channel pins the certificate and sends the secret', () {
      expect(source.contains('pin.credentials()'), isTrue);
      expect(source.contains('grpcSecretMetadataKey: secret'), isTrue);
      expect(source.contains('ChannelCredentials.insecure'), isFalse);
    });

    test('the secret comes from a CSPRNG', () {
      expect(source.contains('Random.secure()'), isTrue);
      expect(source.contains('Random()'), isFalse);
    });
  });

  group('http2 stays overridden to 3.1 or later', () {
    // http2 2.3.1 closes the whole gRPC connection when the core answers a
    // stream the app has just cancelled (dart-lang/http#1799), so every call on
    // it fails at once (upstream af389367). grpc still allows only http2 2.x, so
    // a dependency sweep that drops the override would bring it back silently.
    test('pubspec overrides it', () {
      expect(File('pubspec.yaml').readAsStringSync().contains('  http2: ^3.1.0'), isTrue);
    });

    test('the lock resolves 3.1 or later', () {
      final lock = File('pubspec.lock').readAsStringSync();
      final start = lock.indexOf('  http2:');
      expect(start, isNot(-1));
      final entry = lock.substring(start, lock.indexOf('source: hosted', start));
      final version = lock.substring(start).split('version: "')[1].split('"').first;
      expect(entry.contains('direct overridden'), isTrue);
      final parts = version.split('.').map(int.parse).toList();
      expect(parts[0] > 3 || (parts[0] == 3 && parts[1] >= 1), isTrue, reason: 'http2 resolved to $version');
    });
  });

  group("a new core session starts without the last one's ping", () {
    // The core service replays its last outbound list to each new active-groups
    // stream, and Riverpod keeps the previous outbound on a loading or error
    // state. Either way a reconnect read "Connected" with the last session's
    // ping before anything had been measured (upstream 85bb1128).
    // Line endings normalised: a Windows checkout has this file in CRLF.
    final core = File('lib/hiddifycore/rayn_core_service.dart').readAsStringSync().replaceAll('\r\n', '\n');

    for (final signature in const [
      'Future<Either<ConnectionFailure, Unit>> _start(',
      'TaskEither<String, Unit> stop()',
      'TaskEither<String, Unit> restart(',
    ]) {
      test('$signature empties the replayed outbound list', () {
        final start = core.indexOf(signature);
        expect(start, isNot(-1), reason: '$signature not found');
        final end = core.indexOf('\n  }\n', start);
        expect(_withoutLineComments(core.substring(start, end), '//'), contains('latest = const [];'));
      });
    }

    test('every reader of the active delay goes through activeProxyDelay', () {
      final direct = <String>[];
      for (final file in _dartFilesUnder('lib')) {
        if (file.path.endsWith('.g.dart')) continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].contains('activeProxyNotifierProvider') && lines[i].contains('urlTestDelay')) {
            direct.add('${file.path}:${i + 1}');
          }
        }
      }
      expect(direct, isEmpty, reason: "read the delay with activeProxyDelay, which drops a previous session's value");
    });
  });

  group('the shipped core options match the Go golden fixture', () {
    // hiddify-core/v2/config/golden_config_test.go pins the generated sing-box
    // config for the configuration this client actually sends. To do that it
    // hand-transcribes the values below into its `shipped()` helper, because
    // DefaultHiddifyOptions() on the Go side is NOT the shipped configuration —
    // it has the tun off, TUNStack "mixed", blocking off, DirectPort 12337 and a
    // bare 1.1.1.1 resolver.
    //
    // A hand transcription rots silently when only one side changes. This is the
    // other end of that loop: change a value here and this test fails, naming
    // the Go fixture that must change with it.
    //
    // This is a source-level pin, not a behavioural one — it reads the literals
    // out of the provider rather than building the provider, which would need a
    // full SharedPreferences harness for no extra signal. It catches the
    // realistic drift: someone edits the literal and forgets the Go side.
    final source = File('lib/features/settings/data/config_option_repository.dart').readAsStringSync();

    const pinned = <String, String>{
      'region': 'region: "cn"',
      'enableTun': 'enableTun: true',
      'setSystemProxy': 'setSystemProxy: false',
      'strictRoute': 'strictRoute: true',
      'tunImplementation': 'tunImplementation: TunImplementation.gvisor',
      'directPort': 'directPort: 0',
      'tproxyPort': 'tproxyPort: 12335',
      'redirectPort': 'redirectPort: 12336',
      'mixedPort': 'mixedPort: kMixedPort',
      'kMixedPort value': 'kMixedPort = 12334',
      'remoteDnsAddress': 'remoteDnsAddress: "https://1.1.1.1/dns-query"',
      'remoteDnsDomainStrategy': 'remoteDnsDomainStrategy: DomainStrategy.ipv4Only',
      'directDnsAddress': 'directDnsAddress: "https://dns.alidns.com/dns-query"',
      'directDnsDomainStrategy': 'directDnsDomainStrategy: DomainStrategy.ipv4Only',
      'enableFakeDns': 'enableFakeDns: false',
      'bypassLan': 'bypassLan: false',
      'allowConnectionFromLan': 'allowConnectionFromLan: false',
      'enableClashApi': 'enableClashApi: true',
      'clashApiPort': '_kClashApiPort = 16756',
    };

    pinned.forEach((name, literal) {
      test('$name is unchanged', () {
        expect(
          source.contains(literal),
          isTrue,
          reason:
              'Expected `$literal` in singboxConfigOptions. If this changed '
              'deliberately, update shipped() in '
              'hiddify-core/v2/config/golden_config_test.go and regenerate the '
              'goldens with -update in the same commit — otherwise the golden '
              'configs stop describing what ships.',
        );
      });
    });

    test('the test-only tunnel exclusion is gated on a diagnostics build', () {
      // RAYN_TEST_ROUTE_EXCLUDE punches a hole in the tunnel so a remote test
      // Mac keeps its screen-sharing session. A shipped build must never send
      // it, whatever the define says, so the gate lives in the provider and is
      // pinned here like the log file below.
      expect(
        source.contains(
          'testRouteExcludeAddress: Constants.diagnosticsBuild ? Constants.testRouteExcludeAddress : const []',
        ),
        isTrue,
        reason: 'testRouteExcludeAddress must be empty unless Constants.diagnosticsBuild.',
      );
    });

    test('log level is compiled down to warn in release builds', () {
      // Both halves are load-bearing. Hiding the picker alone would leave a
      // previously-stored `trace` flowing to the core forever, since the level is
      // a persisted preference and it is the level — not the debug flag — that
      // dictates whether the core logs every connection destination and every DNS
      // lookup. DESIGN-INVARIANTS.md#debug-log-level-debug-builds-only
      expect(
        source.contains('logLevel: kDebugMode ? ref.watch(logLevel) : LogLevel.warn'),
        isTrue,
        reason: 'Release builds must pin logLevel to warn.',
      );
      expect(
        source.contains('logFile: Constants.diagnosticsBuild ? "data/box.log" : ""'),
        isTrue,
        reason: 'Release builds must write no log file.',
      );

      // The line above only means anything while diagnosticsBuild is false by
      // default, so pin that too rather than trusting the name. It was
      // `kReleaseMode ? "" : "data/box.log"`; the gate widened to admit an
      // explicitly-requested diagnostics build, because on iOS every artifact
      // that can reach a device is a release — TestFlight and ad-hoc both reject
      // debug builds — so a kDebugMode-only gate meant a build that could export
      // logs while writing none. Widening it is only safe while the flag has to
      // be asked for.
      final constants = File('lib/core/model/constants.dart').readAsStringSync();
      expect(
        constants.contains('static const diagnosticsBuild = kDebugMode || bool.fromEnvironment("RAYN_DIAGNOSTICS");'),
        isTrue,
        reason:
            'diagnosticsBuild must stay opt-in: kDebugMode, or an explicit dart-define. '
            'Anything that can be true in an ordinary release build re-enables the log '
            'file, the core debug flag and box.log on every shipped install.',
      );
    });

    test('the screenshots gate stays opt-in', () {
      // Pinned for the same reason as diagnosticsBuild above: the name does not
      // tell you what can turn it on. This one gates an asserted latency AND the
      // placeholder paywall prices in `pinOffersForMarketing`, so a build where
      // it can be true by accident quotes a price no store agreed to.
      //
      // Note what is NOT in the expression: kDebugMode. diagnosticsBuild admits
      // it deliberately; this must not, because a fabricated offer is
      // indistinguishable from a real one on screen.
      final constants = File('lib/core/model/constants.dart').readAsStringSync();
      expect(
        constants.contains('bool.fromEnvironment("MARKETING_SCREENSHOTS") || marketingDelayMsOverride > 0;'),
        isTrue,
        reason:
            'marketingScreenshots must stay exactly two dart-defines wide: '
            'MARKETING_SCREENSHOTS, or naming a latency. Anything else can make a '
            'shipped build show a latency it never measured and a price nobody charges.',
      );
    });
  });

  group('only a refresh the user asked for reports its result', () {
    // The 15-minute cycle, a resume and every other background trigger toasted
    // "updated" or "failed" at moments nobody had asked for anything (upstream
    // d52027e6; owner decision 2026-11-14: no toasts for background refreshes).
    final notifier = File(
      'lib/features/profile/notifier/profiles_update_notifier.dart',
    ).readAsStringSync().replaceAll('\r\n', '\n');
    const gate = 'final toasts = announce ? ref.read(inAppNotificationControllerProvider) : null;';

    test('updateProfiles reaches the toasts only through the announce gate', () {
      final start = notifier.indexOf('Future<void> updateProfiles()');
      expect(start, isNot(-1), reason: 'updateProfiles not found');
      final end = notifier.indexOf('\n  }\n', start);
      final body = _withoutLineComments(notifier.substring(start, end), '//');
      expect(body, contains(gate));
      final shown = RegExp(r'show\w*Toast\(').allMatches(body).length;
      expect(shown, greaterThan(0), reason: 'the refresh results are still reported when asked for');
      expect(RegExp(r'toasts\?\.show\w*Toast\(').allMatches(body).length, shown);
    });

    test('no other part of the notifier reads the toast controller', () {
      final rest = _withoutLineComments(notifier, '//').replaceFirst(gate, '');
      expect(rest, isNot(contains('inAppNotificationControllerProvider')));
    });

    test("only the Account page's refresh button announces", () {
      final announcing = [
        for (final file in _dartFilesUnder('lib'))
          if (file.readAsStringSync().contains('trigger(announce: true)')) file.path.replaceAll(r'\', '/'),
      ];
      expect(announcing, ['lib/features/auth/widget/account_section.dart']);
    });
  });

  test('every share sheet is anchored', () {
    // Unanchored, iOS refuses the sheet wherever it is a popover (iPad, and
    // iPhone on recent iOS): the diagnostics export fell to the clipboard every
    // time (upstream c49d6edb). Each call is read up to its closing `;`.
    final unanchored = <String>[];
    for (final file in _dartFilesUnder('lib')) {
      final source = _withoutLineComments(file.readAsStringSync().replaceAll('\r\n', '\n'), '//');
      for (final call in RegExp(r'Share\.share\w*\(').allMatches(source)) {
        final statement = source.substring(call.start, source.indexOf(';', call.start));
        if (!statement.contains('sharePositionOrigin: shareOrigin()')) {
          unanchored.add('${file.path.replaceAll(r'\', '/')}: ${statement.split('\n').first}');
        }
      }
    }
    expect(unanchored, isEmpty);
  });

  group('the Android notification stays gone after a stop', () {
    // A stop during Starting (the notification's Stop button, the tile, another
    // VPN) was followed by the start's own "Started" and its polling, which put
    // the notification back on a stopped service, ongoing (upstream 247f1b5a).
    const dir = 'android/app/src/main/kotlin/com/raynlabs/app/bg';
    final notification = File('$dir/ServiceNotification.kt').readAsStringSync().replaceAll('\r\n', '\n');
    final box = File('$dir/BoxService.kt').readAsStringSync().replaceAll('\r\n', '\n');

    /// The body of the Kotlin method [signature], up to its closing brace.
    String method(String source, String signature) {
      final start = source.indexOf(signature);
      expect(start, isNonNegative, reason: '$signature not found');
      return source.substring(start, source.indexOf('\n    }\n', start));
    }

    test('close clears the flag and removes the notification by its id too', () {
      final close = method(notification, 'fun close()');
      expect(close, contains('active = false'));
      expect(close, contains('Application.notification.cancel(notificationId)'));
    });

    test('nothing posts it or polls for it while it is closed', () {
      expect(method(notification, 'fun show('), contains('if (!active) return'));
      expect(method(notification, 'fun updateStatus('), contains('if (!active) return'));
      expect(method(notification, 'suspend fun start()'), contains('if (!isUp()) return'));
      expect(method(notification, 'fun startListenSystemInfo()'), contains('if (!isUp()) return'));
    });

    test("the start's first show is the only one that opens it", () {
      expect(RegExp(r'notification\.show\([^)]*opens = true\)').allMatches(box).length, 1);
      final first = box.indexOf('notification.show(', box.indexOf('private suspend fun startService()'));
      expect(box.substring(first, box.indexOf('\n', first)), contains('opens = true'));
    });
  });

  group('an Android disconnect never blocks the main thread', () {
    // Mobile.close waits for local connections that are still being set up, and
    // Dart, which opens them, runs on the main thread. Called from there it
    // froze the app for 120 s, gRPC's default limit, on about half of all
    // disconnects on an emulator (1.6.7).
    final box = File(
      'android/app/src/main/kotlin/com/raynlabs/app/bg/BoxService.kt',
    ).readAsStringSync().replaceAll('\r\n', '\n');
    final stop = box.substring(
      box.indexOf('private fun stopService()'),
      box.indexOf('private suspend fun stopAndAlert('),
    );

    test('the core is closed on the IO dispatcher, before the switch to Main', () {
      expect('Mobile.close('.allMatches(box).length, 1);
      final io = stop.indexOf('GlobalScope.launch(Dispatchers.IO) {');
      final close = stop.indexOf('Mobile.close(4L)');
      final main = stop.indexOf('withContext(Dispatchers.Main) {');
      expect(io, isNonNegative);
      expect(close, greaterThan(io));
      expect(main, greaterThan(close));
    });

    test('a second stop during a stop does nothing', () {
      expect(stop, contains('if (status.value == Status.Stopped || status.value == Status.Stopping) return'));
    });

    test('the core gives a half-open connection seconds, not two minutes', () {
      final server = File('hiddify-core/v2/hcore/grpc_server.go');
      if (!server.existsSync()) return markTestSkipped('hiddify-core is not checked out');
      final go = server.readAsStringSync();
      expect(go, contains('var handshakeTimeout = 5 * time.Second'));
      // One per server StartGrpcServerByMode can create.
      expect('grpc.ConnectionTimeout(handshakeTimeout)'.allMatches(go).length, 3);
    });
  });

  group('one Flutter, pinned', () {
    // The Mac ran an older Flutter than the PC, and nothing said so: its
    // `flutter pub get` quietly moved the packages Flutter pins itself
    // (material_color_utilities 0.13.0 -> 0.11.1 among them) and every iPhone
    // build compiled against an SDK the tests never ran on. pubspec now pins
    // the version exactly, and pub refuses any other.
    final pubspec = File('pubspec.yaml').readAsStringSync().replaceAll('\r\n', '\n');
    final pinned = RegExp(
      r'^environment:\n(?:  .*\n)*?  flutter: (.*)$',
      multiLine: true,
    ).firstMatch(pubspec)?.group(1);

    test('pubspec pins an exact version, not a range', () {
      expect(pinned, isNotNull, reason: 'environment has no flutter constraint');
      expect(pinned, matches(RegExp(r'^\d+\.\d+\.\d+$')), reason: 'a range lets each machine resolve its own');
    });

    test("the Makefile's REQUIRED_VER reads that line and no comment above it", () {
      // REQUIRED_VER is `sed -n '/environment:/,/flutter:/ ...'`: the range ends
      // at the first line naming the key, so a comment that does is read instead.
      final section = pubspec.substring(pubspec.indexOf('environment:'));
      final firstMention = section.split('\n').firstWhere((line) => line.contains('flutter:'));
      expect(firstMention.trim(), 'flutter: $pinned');
    });

    for (final workflow in ['rayn-checks.yml', 'build.yml']) {
      test('$workflow builds with it', () {
        final yaml = File('.github/workflows/$workflow').readAsStringSync();
        expect(RegExp("FLUTTER_VERSION: '([^']*)'").firstMatch(yaml)?.group(1), pinned);
      });
    }

    test('BASELINE.md records it', () {
      final baseline = File('docs/upstream/BASELINE.md').readAsStringSync();
      expect(baseline, contains('| Flutter | $pinned stable'));
    });

    test('the lock was resolved under it', () {
      final lock = File('pubspec.lock').readAsStringSync().replaceAll('\r\n', '\n');
      expect(lock, contains('\n  flutter: "$pinned"\n'));
    });
  });

  group('the scoped code generators see every file that needs them', () {
    // build.yaml limits drift and dart_mappable to the files that use them.
    // Unscoped, drift analysed every library and warned 26 times, and
    // dart_mappable crashed on analyzer 7.6.0. A new file that uses either has
    // to be added there, or its part file is never generated.
    final buildYaml = File('build.yaml').readAsStringSync().replaceAll('\r\n', '\n');

    /// The generate_for paths of [builder] in build.yaml.
    List<String> scopedTo(String builder) {
      final lines = buildYaml.split('\n');
      final start = lines.indexOf('      $builder:');
      expect(start, isNonNegative, reason: '$builder is not configured in build.yaml');
      final block = <String>[];
      for (final line in lines.skip(start + 1)) {
        if (line.trim().isNotEmpty && !line.startsWith('        ') && !line.trimLeft().startsWith('#')) break;
        block.add(line);
      }
      return [
        for (final line in block)
          if (RegExp(r'^          - (\S+)$').firstMatch(line) case final m?) m.group(1)!,
      ];
    }

    List<String> filesUsing(RegExp annotation) => [
      for (final file in _dartFilesUnder('lib'))
        if (!file.path.endsWith('.g.dart') && annotation.hasMatch(file.readAsStringSync()))
          file.path.replaceAll(r'\', '/'),
    ];

    test('drift_dev covers every @DriftDatabase and @DriftAccessor', () {
      final users = filesUsing(RegExp(r'@Drift(Database|Accessor)\('));
      expect(users, isNotEmpty);
      expect(scopedTo('drift_dev'), containsAll(users));
    });

    test('dart_mappable_builder covers every @MappableClass and @MappableEnum', () {
      final users = filesUsing(RegExp(r'@Mappable(Class|Enum)\('));
      expect(users, isNotEmpty);
      expect(scopedTo('dart_mappable_builder'), containsAll(users));
    });
  });

  group('one Go, pinned', () {
    // The core in 1.6.6 was built with go1.25.6, eight releases and a string of
    // security fixes behind the last Go 1.25, 1.25.14. go.mod's `go` line is the
    // pin: every build machine sets GOTOOLCHAIN=local, so an older Go refuses
    // the module. CI and the recorded baseline must say the same version.
    // Skipped where the core submodule is not checked out (CI's Dart job).
    final goModFile = File('hiddify-core/go.mod');
    final skip = goModFile.existsSync() ? false : 'hiddify-core is not checked out';
    String? pinned() => RegExp(
      r'^go (\S+)$',
      multiLine: true,
    ).firstMatch(goModFile.readAsStringSync().replaceAll('\r\n', '\n'))?.group(1);

    test('go.mod pins a full Go 1.25 patch version', () {
      expect(
        pinned(),
        matches(RegExp(r'^1\.25\.\d+$')),
        reason: 'Go 1.26 SIGABRTs the Android .so; a minor move is the engine move',
      );
    }, skip: skip);

    test('rayn-checks.yml tests the core with it', () {
      final yaml = File('.github/workflows/rayn-checks.yml').readAsStringSync();
      expect(RegExp("GO_VERSION: '([^']*)'").firstMatch(yaml)?.group(1), pinned());
    }, skip: skip);

    test('BASELINE.md records it', () {
      final baseline = File('docs/upstream/BASELINE.md').readAsStringSync();
      expect(baseline, contains('| Go (WSL Ubuntu-24.04) | **${pinned()}**'));
    }, skip: skip);

    test("the core's own CI asks for exactly it", () {
      // `^1.25.6` meant anything below 2.0 to setup-go: Go 1.27. Its legacy
      // Windows 7 job asks for ~1.24 on purpose and is upstream's to keep.
      final yaml = File('hiddify-core/.github/workflows/build.yml').readAsStringSync();
      final asked = RegExp(r'go-version: (\S+)').allMatches(yaml).map((m) => m.group(1)!).toSet()..remove('~1.24.10');
      expect(asked, {"'${pinned()}'"});
    }, skip: skip);
  });

  group('a direct node is never evidence about the hub', () {
    // The middleware's `EXIT-[SPECIAL] …` exit dials its own server. Counted as
    // a hub exit it hid a dead hub from the fast path, sent the ladder's probe
    // to the wrong server, made itself look like a hub move, and pulled
    // Fastest users onto it. DESIGN-INVARIANTS.md#fastest-skips-direct-node
    final dart = File('lib/features/profile/model/direct_node.dart').readAsStringSync();
    String source(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');
    String body(String src, String signature) {
      final start = src.indexOf(signature);
      expect(start, isNonNegative, reason: '$signature not found');
      return src.substring(start, src.indexOf('\n  }\n', start));
    }

    test('the app and the core recognise it by the same literal', () {
      final go = File('hiddify-core/v2/config/direct_node.go');
      if (!go.existsSync()) {
        markTestSkipped('hiddify-core is not checked out');
        return;
      }
      final goPrefix = RegExp('DirectNodeTagPrefix = "([^"]+)"').firstMatch(go.readAsStringSync())?.group(1);
      final dartPrefix = RegExp("directNodeTagPrefix = '([^']+)'").firstMatch(dart)?.group(1);
      expect(goPrefix, isNotNull);
      expect(dartPrefix, goPrefix);
    });

    test('the fast path and the hub fingerprint leave it out', () {
      expect(source('lib/features/profile/model/url_test_snapshot.dart'), contains('!isDirectNodeTag(item.tag)'));
      expect(
        body(source('lib/features/profile/model/hub_reachability.dart'), 'String? hubDigest('),
        contains('isDirectNodeTag'),
      );
    });

    test('the probes through the location in use stand down while it is in use', () {
      final ladder = source('lib/features/profile/notifier/profiles_update_notifier.dart');
      final check = body(ladder, 'Future<void> _checkHubReachability(');
      expect(check.indexOf('_usesDirectNode'), allOf(isNonNegative, lessThan(check.indexOf('_tunnelCarriesTraffic('))));
      expect(body(ladder, 'Future<void> _failOverOnUrlTestFailure('), contains('if (_usesDirectNode) return;'));
      final back = body(ladder, 'Future<void> _restartOnPrimary(');
      expect(
        back.indexOf('_usesDirectNode'),
        allOf(isNonNegative, lessThan(back.indexOf('_tunnelCarriesTrafficAfterRestart('))),
      );
    });
  });

  group('the invite code is display data', () {
    // MW-REFERRAL-CODE-CLIENT-HANDOVER.md C1–C10. DESIGN-INVARIANTS.md#invite-code-display-only
    String source(String path) => File(path).readAsStringSync().replaceAll('\r\n', '\n');
    final repository = source('lib/features/profile/data/profile_repository.dart');

    test('it never enters populatedHeaders, which every config replaces', () {
      final parser = source('lib/features/profile/data/profile_parser.dart');
      final allowed = parser.substring(
        parser.indexOf('static const allowedProfileHeaders'),
        parser.indexOf('];', parser.indexOf('static const allowedProfileHeaders')),
      );
      expect(allowed, isNot(contains('referral')));
    });

    test('it is reported only after a fetched config is written', () {
      final start = repository.indexOf('TaskEither<ProfileFailure, Unit> _sealAndPersist(');
      final seal = repository.substring(
        start,
        repository.indexOf('Future<Either<ProfileFailure, Unit>> _noteReferral'),
      );
      expect(seal.indexOf('_noteReferral('), greaterThan(seal.indexOf('_profileDataSource.insert(parsed.entry)')));
    });

    test('the standby precache never reports it', () {
      // The implementation (an arrow body), not the interface's declaration.
      final start = repository.indexOf(
        'refreshStandbyConfig(RemoteProfileEntity profile, {CancelToken? cancelToken}) =>',
      );
      expect(start, isNonNegative);
      final body = repository.substring(start, repository.indexOf('\n\n', start));
      expect(body, contains('fetchStandbyConfig'));
      expect(body, isNot(contains('_noteReferral')));
      expect(body, isNot(contains('_sealAndPersist')));
    });

    test('no log line carries the code or the link', () {
      // An interpolated value whose name ends in code or link (`$code`,
      // `${pair.link}`); the words in a message are fine.
      final logLine = RegExp(r'loggy\.\w+\([^;]*\$\{?[\w.?!]*(code|link)\b', dotAll: true);
      for (final file in Directory('lib/features/referral').listSync(recursive: true).whereType<File>()) {
        if (file.path.endsWith('.g.dart')) continue;
        expect(logLine.hasMatch(file.readAsStringSync()), isFalse, reason: file.path);
      }
    });
  });

  test('the portable ZIP is repacked as a real zip', () {
    // Git Bash's tar is GNU tar, which ignores -a for .zip and wrote an
    // uncompressed tar under the .zip name (upstream 8aaeb368).
    final recipe = _makeRecipes(File('Makefile').readAsStringSync().replaceAll('\r\n', '\n'))['windows-zip-release'];
    expect(recipe, isNotNull);
    expect(recipe, contains('/c/Windows/System32/tar.exe -a -cf'));
    expect(RegExp(r'(^|[\s;])tar -a').hasMatch(recipe!), isFalse, reason: "a bare tar is Git Bash's GNU tar");
  });
}

/// Every `XCBuildConfiguration` body in a pbxproj, one string per block.
///
/// Blocks open with `<24-hex-id> /* Debug|Release|Profile */ = {` at two tabs
/// and close at the matching `};`. Build configuration *lists* carry a
/// different comment, so they are skipped by the same pattern.
List<String> _buildConfigurations(String pbxproj) {
  final blocks = <String>[];
  final lines = pbxproj.split('\n');
  final opens = RegExp(r'^\t\t[0-9A-F]{24} /\* (Debug|Release|Profile) \*/ = \{$');

  for (var i = 0; i < lines.length; i++) {
    if (!opens.hasMatch(lines[i])) continue;
    final buffer = StringBuffer();
    for (var j = i; j < lines.length; j++) {
      buffer.writeln(lines[j]);
      if (lines[j].trimRight() == '\t\t};') break;
    }
    blocks.add(buffer.toString());
  }
  return blocks;
}

List<File> _dartFilesUnder(String dir) =>
    Directory(dir).listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart')).toList();

/// [text] without the lines that start (after indentation) with [marker], so a
/// comment explaining a removed setting does not count as the setting.
String _withoutLineComments(String text, String marker) =>
    text.split('\n').where((line) => !line.trimLeft().startsWith(marker)).join('\n');

List<File> _filesNamed(String dir, String name) =>
    Directory(dir).listSync(recursive: true).whereType<File>().where((f) => f.uri.pathSegments.last == name).toList();

/// Splits a Makefile into `target -> recipe text`.
///
/// Crude but sufficient: a recipe is every line after `target:` that begins with
/// a tab, plus the prerequisite line itself, stopping at the first line that
/// starts in column zero.
Map<String, String> _makeRecipes(String makefile) {
  final recipes = <String, String>{};
  final lines = makefile.split('\n');

  for (var i = 0; i < lines.length; i++) {
    final match = RegExp('^([A-Za-z0-9_.-]+):(?!=)').firstMatch(lines[i]);
    if (match == null) continue;

    final buffer = StringBuffer(lines[i]);
    for (var j = i + 1; j < lines.length; j++) {
      final line = lines[j];
      if (line.isEmpty) continue;
      if (!line.startsWith('\t') && !line.startsWith(' ')) break;
      buffer.writeln(line);
    }
    recipes[match.group(1)!] = buffer.toString();
  }
  return recipes;
}
