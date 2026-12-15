import 'dart:async';

import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/db/db.dart';
import 'package:hiddify/core/http_client/http_client_provider.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/auth/account/model/account_state.dart';
import 'package:hiddify/features/auth/account/notifier/account_state_notifier.dart';
import 'package:hiddify/features/connection/clock/notifier/clock_skew_notifier.dart';
import 'package:hiddify/features/connection/local_routing/notifier/local_routing_notifier.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/notifications/data/notification_data_providers.dart';
import 'package:hiddify/features/notifications/model/app_notification.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/config_slot.dart';
import 'package:hiddify/features/profile/model/hub_reachability.dart';
import 'package:hiddify/features/profile/model/hub_tier.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hiddify/features/profile/model/url_test_snapshot.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/active/active_outbound_groups.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/rayn_core_service_provider.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:meta/meta.dart';
import 'package:neat_periodic_task/neat_periodic_task.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

part 'profiles_update_notifier.g.dart';

typedef ProfileUpdateStatus = ({String name, bool success});

/// SharedPreferences key: the instant before which an unforced refresh is
/// skipped, set by a retryable 4012 (the Worker's `retry_after`).
const accountRetryNotBeforeKey = 'account_retry_not_before';

/// How long a retryable 4012 holds the next poll: what the Worker asked for,
/// never less than the scheduler's own floor. `retry_after` may lengthen the
/// wait, never shorten it (the Worker's reply, §4.3).
Duration refreshHoldFor(Duration? retryAfter) =>
    retryAfter == null || retryAfter < ForegroundProfilesUpdateNotifier.interval
    ? ForegroundProfilesUpdateNotifier.interval
    : retryAfter;

/// The longest hold [refreshHoldFor] and [transientRecheckDelay] can set: the
/// Worker's `retry_after` is accepted up to a day (AccountEnvelope.maxRetryAfter).
const _longestRefreshHold = Duration(days: 1);

/// Whether an unforced refresh is still inside a hold.
///
/// A hold further away than any hold can be was stamped by a clock that has
/// since been set back (the "device time is wrong" banner asks for exactly
/// that). It is not a hold, and honouring it would stop refreshes until real
/// time caught up with the old clock.
bool refreshHeldBack(DateTime? notBefore, DateTime now) =>
    notBefore != null && now.isBefore(notBefore) && notBefore.difference(now) <= _longestRefreshHold;

/// Whether the scheduler ran recently enough to skip this cycle. A run stamped
/// in the future came from a clock that has since been set back: not recent.
bool refreshRanRecently(DateTime? previousRun, DateTime now, Duration interval) =>
    previousRun != null && !previousRun.isAfter(now) && now.difference(previousRun) < interval;

/// Whether a profile's own update interval has passed since its last refresh.
/// A last refresh in the future came from a clock that has since been set back:
/// due now, rather than once real time catches up with it.
bool profileRefreshDue(Duration? updateInterval, DateTime lastUpdate, DateTime now) =>
    updateInterval != null && (lastUpdate.isAfter(now) || updateInterval <= now.difference(lastUpdate));

/// A transient 4012's first re-check happens once, early: at what the Worker
/// asked for or 30 s, whichever is later (its final handover, §4.3). One early
/// request is within the rate limit; only the repeats are held to the floor.
const transientRecheckFloor = Duration(seconds: 30);

Duration transientRecheckDelay(Duration? retryAfter) =>
    retryAfter == null || retryAfter < transientRecheckFloor ? transientRecheckFloor : retryAfter;

/// SharedPreferences key: when the reachability ladder last asked the
/// middleware whether the account is still being served.
const accountVerdictProbeAtKey = 'account_verdict_probe_at';

/// The ladder asks at most once a minute (§2.1 of the Worker's final
/// handover); inside that window a dead tunnel is the hub failure it looks like.
const accountVerdictProbeInterval = Duration(seconds: 60);

/// A probe stamped in the future came from a clock that has since been set
/// back, and does not count as recent.
bool verdictProbeDue(DateTime? lastProbeAt, DateTime now) =>
    lastProbeAt == null || lastProbeAt.isAfter(now) || !now.isBefore(lastProbeAt.add(accountVerdictProbeInterval));

@Riverpod(keepAlive: true)
class ForegroundProfilesUpdateNotifier extends _$ForegroundProfilesUpdateNotifier with AppLogger {
  static const prefKey = "profiles_update_check";
  static const interval = Duration(minutes: 15);

  @override
  Stream<ProfileUpdateStatus?> build() {
    var cycleCount = 0;
    _scheduler = NeatPeriodicTaskScheduler(
      name: 'profiles update worker',
      interval: interval,
      timeout: const Duration(minutes: 5),
      task: () async {
        loggy.debug("cycle [${cycleCount++}]");
        await updateProfiles();
      },
    );

    ref.onDispose(() async {
      await _scheduler?.stop();
      _scheduler = null;
      _resetUrlTestWatch();
      _transientTimer?.cancel();
      _transientTimer = null;
    });

    // The fast path. The core URL-tests every exit with a 5 s timeout and
    // pushes the result over a stream the app is already consuming, so a
    // blocked hub is visible within seconds — the same signal that turns the
    // latency pill red. The refresh-cycle ladder below stays as the backstop:
    // it survives the app being backgrounded, where this stream is cancelled,
    // and it tests the middleware rather than one connection-test host.
    //
    // Through a provider that re-opens the stream for every core session. This
    // used to be one subscription taken here at app start, and the core's
    // stream ends with its session: on desktop, which starts disconnected, it
    // was dead five seconds after launch and the fast path never ran.
    //
    // Data only: while it re-opens, the provider reports loading with the
    // previous session's list still attached, which is not a result.
    ref.listen(activeOutboundGroupsProvider, (_, next) {
      if (next case AsyncData(:final value)) _onOutboundDelays(value);
    });

    // A watch, its verdict and its timers belong to one core session. The
    // stream's empty list says the same when a session ends, but it arrives on
    // the provider's next rebuild: after a timer due at that moment has
    // already fired, and possibly not at all for a quick stop-start such as a
    // failover's restart.
    ref.listen(serviceRunningProvider, (_, _) => _resetUrlTestWatch());

    // A session whose tunnel carried nothing, with the device clock unread:
    // read it the moment our servers are reachable again (see
    // [_readClockAfterDeadSession]).
    ref.listen(serviceRunningProvider, (_, running) {
      if (!running) _readClockAfterDeadSession();
    });

    // When the IP routing warning clears, the timeouts on record were caused
    // by it, and fresh results are still seconds away. An open window must not
    // carry them into a failover from a hub that never failed, reported to the
    // middleware as unreachable.
    ref.listen(localRoutingNotifierProvider, (previous, next) {
      if (previous != null && next == null) _resetUrlTestWatch();
    });

    // The same for the "device time is wrong" warning: once the clock is
    // right, the timeouts on record were the hubs refusing the old clock.
    ref.listen(clockSkewNotifierProvider, (previous, next) {
      if (previous != null && next == null) _resetUrlTestWatch();
    });

    // Only run the auto-update scheduler when the user has authenticated
    // (i.e. a profile exists). Pre-auth there's nothing to refresh.
    if (ref.watch(hasAnyProfileProvider).valueOrNull ?? false) {
      loggy.debug("authenticated, starting profile auto-update");
      _scheduler?.start();
    } else {
      loggy.debug("not authenticated, skipping profile auto-update");
    }
    return const Stream.empty();
  }

  NeatPeriodicTaskScheduler? _scheduler;
  bool _forceNextRun = false;
  bool _announceNextRun = false;

  /// The fast path's window over the core's URL-test results, and the one
  /// timer it runs at a time (the window, then the re-test's guard). In memory
  /// only: they describe a live core session and mean nothing across a restart.
  final _urlTestWatch = UrlTestWatch();
  Timer? _urlTestTimer;

  /// Guards `_failOverToStandby` against two callers at once. The refresh-cycle
  /// ladder and the URL-test watcher can now both reach it, and a failover is a
  /// core restart plus a slot write — running two concurrently would interleave
  /// the preference writes with the restart they describe.
  bool _failoverInFlight = false;

  /// Whether the last account answer was a transient 4012, and the one early
  /// re-check it earns. In memory only: after a relaunch the first transient
  /// counts as first again, which is one early request — within the limit.
  bool _transientSeen = false;
  Timer? _transientTimer;

  /// The groups in the last event from the core: what a re-test asks it to test.
  List<String> _groupTags = const [];

  /// Whether the location in use was a direct node in the core's last
  /// non-empty event (see [usesDirectNode]).
  ///
  /// Every hub check that probes through the location in use stands down while
  /// it is true: the probe would measure the direct node's own server, so a dead
  /// hub would be reported healthy and a dead direct node would fail over to a
  /// standby that still uses it. Kept across the empty list that ends a core
  /// session, so a failover's restart does not forget it before the core's
  /// first event.
  bool _usesDirectNode = false;

  /// Set when this session's tunnel stopped carrying traffic while the device
  /// clock was unread; cleared when a location answers or the reading is taken.
  bool _readClockWhenCoreStops = false;

  /// Reads the device clock after a session whose tunnel carried nothing.
  ///
  /// A wrong clock and a dead hub look the same from inside the tunnel, and the
  /// clock can only be read from our servers' answers. On iOS and desktop the
  /// app's own requests die with the tunnel, so while it is up nothing can be
  /// read. A failover reads it on the way back (the account probe goes out with
  /// the core down), but the failover is often not due: the offline backoff
  /// left by a previous attempt holds it off for an hour. Then the user sees
  /// "No response", disconnects, and nothing has told them why.
  ///
  /// So the first moment the core is down again, one refresh is forced. Its
  /// answer carries the middleware's `Date`, and a wrong clock raises the home
  /// page warning right after the disconnect. Only after a dead session and
  /// only without a recent reading, so a working session costs nothing.
  ///
  /// Skipped while a failover is restarting the core: that takes its own
  /// reading, and a refresh racing it would interleave with its writes.
  void _readClockAfterDeadSession() {
    if (!_readClockWhenCoreStops || _failoverInFlight) return;
    _readClockWhenCoreStops = false;
    if (!ref.read(clockSkewNotifierProvider.notifier).needsReading) return;
    loggy.info("the tunnel carried nothing and the device clock is unread; refreshing to read our servers' time");
    // After the current Riverpod flush: this runs inside a listener, and the
    // refresh reads providers (the "no sync reads in listeners" rule).
    scheduleMicrotask(() => unawaited(trigger()));
  }

  /// Reacts to the core's URL-test results.
  ///
  /// The location in use timing out raises the alarm; a fresh re-test of every
  /// location decides it. Every location but a direct node dials the same hub
  /// (the snapshot leaves direct nodes out of the re-test), so all of them
  /// timing out says the hub is not carrying traffic, and one answering says it
  /// is. It does NOT say the hub is to blame — an offline device looks
  /// identical — which is why this ends in the same `_failOverToStandby` whose
  /// post-switch probe reverts when the standby hub is equally dead. The window
  /// and the re-test are [UrlTestWatch]'s rules.
  void _onOutboundDelays(List<OutboundGroup> groups) {
    _groupTags = [for (final group in groups) group.tag];
    if (groups.isNotEmpty) _usesDirectNode = usesDirectNode(groups);
    _applyUrlTestStep(_urlTestWatch.observe(urlTestSnapshotOf(groups), DateTime.now()));
  }

  void _applyUrlTestStep(UrlTestWatchStep step) {
    switch (step) {
      case UrlTestWatchStep.none:
        return;
      case UrlTestWatchStep.reset:
        loggy.info("a location answered its URL test; closing the fast-path window");
        _readClockWhenCoreStops = false;
        _cancelUrlTestTimer();
      case UrlTestWatchStep.armWindow:
        loggy.info(
          "the location in use timed out its URL test; "
          "re-testing every location in ${hubUrlTestWindow.inSeconds}s before deciding",
        );
        _armUrlTestTimer(hubUrlTestWindow, () => _urlTestWatch.windowElapsed(DateTime.now()));
      case UrlTestWatchStep.retest:
        loggy.info("still timed out after ${hubUrlTestWindow.inSeconds}s; re-testing every location");
        _armUrlTestTimer(hubRetestGuard, () => _urlTestWatch.retestExpired(DateTime.now()));
        unawaited(_retestEveryLocation());
        if (ref.read(clockSkewNotifierProvider.notifier).needsReading) _readClockWhenCoreStops = true;
      case UrlTestWatchStep.hubAnswered:
        _readClockWhenCoreStops = false;
        _cancelUrlTestTimer();
        loggy.info(
          "another location answered its re-test, so the hub carries traffic and only the location in use "
          "is failing; not failing over",
        );
      case UrlTestWatchStep.confirm:
        _cancelUrlTestTimer();
        loggy.info("fast path: verdict reached; no more re-tests until a location answers or the tunnel reconnects");
        unawaited(_failOverOnUrlTestFailure());
    }
  }

  void _armUrlTestTimer(Duration after, UrlTestWatchStep Function() onFire) {
    _urlTestTimer?.cancel();
    _urlTestTimer = Timer(after, () {
      _urlTestTimer = null;
      _applyUrlTestStep(onFire());
    });
  }

  void _cancelUrlTestTimer() {
    _urlTestTimer?.cancel();
    _urlTestTimer = null;
  }

  void _resetUrlTestWatch() {
    _urlTestWatch.reset();
    _cancelUrlTestTimer();
  }

  /// Asks the core to test every location now.
  ///
  /// Testing a group tests each of its members (the core's monitor recurses
  /// into nested groups), and the selector lists every location. "" would test
  /// only the active one, which is all this used to ask for. The results arrive
  /// as ordinary events, stamped with when they were measured, which is what
  /// lets the watch tell them from the stale timeouts that opened the window.
  Future<void> _retestEveryLocation() async {
    final repository = ref.read(proxyRepositoryProvider);
    for (final tag in _groupTags.isEmpty ? const [""] : _groupTags) {
      final result = await repository.urlTest(tag).run();
      result.match((failure) => loggy.info("could not ask the core to re-test [$tag]", failure), (_) {});
    }
  }

  /// The fast path's preconditions, which are the ladder's own.
  ///
  /// Deliberately does NOT record a check. `checks` is documented to the
  /// middleware as one verdict per refresh interval, and its magnitude is used
  /// there as a proxy for how long the client was observing; feeding a second,
  /// far faster measurement source into the same counter would quietly break
  /// that. The `unreachable` edge marker still goes out, from inside
  /// `_failOverToStandby`.
  Future<void> _failOverOnUrlTestFailure() async {
    if (_failoverInFlight) return;
    if (ref.read(connectionNotifierProvider).valueOrNull is! Connected) return;
    // A verdict on file explains every exit timing out; the hub is not what
    // failed (§2.1 of the Worker's final handover).
    if (ref.read(accountStateNotifierProvider).blocksConnect) return;
    // Every location timing out while the user is on a direct node is the
    // device, or both servers at once; a standby leg would still use the same
    // direct node, so switching hubs cannot help.
    if (_usesDirectNode) return;

    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    if (configSlotOf(prefs.getString(activeConfigSlotKey)) != ConfigSlot.primary) return;
    if (!failoverAttemptDue(DateTime.tryParse(prefs.getString(hubOfflineBackoffKey) ?? ""), DateTime.now())) {
      return;
    }

    final profile = await ref.read(activeProfileProvider.future);
    if (profile is! RemoteProfileEntity) return;
    if (await _currentTier(profile.id) != HubTier.primary) return;
    if (_localRoutingExplains("every location timed out its URL test") ||
        _clockExplains("every location timed out its URL test")) {
      return;
    }

    loggy.warning(
      "the location in use timed out, and so did every location's re-test ${hubUrlTestWindow.inSeconds}s later; "
      "treating the primary hub as blocked",
    );
    await _failOverToStandby(profile);
  }

  /// Whether IP routing on the egress adapter explains the dead tunnel just
  /// observed (Windows; always false elsewhere).
  ///
  /// When it does, the hub did not fail: Windows is routing the core's own
  /// connections back into the tunnel. Failing over would restart the core
  /// onto a standby hub that fails the same way, spend the flap budget, and
  /// report the primary to the middleware as blocked; recording a failed check
  /// would feed the same wrong verdict into its hub-health counts. The user
  /// gets the home-page warning instead.
  ///
  /// Called after the caller's last await, so the answer describes now.
  bool _localRoutingExplains(String observation) {
    if (!ref.read(localRoutingNotifierProvider.notifier).explainsDeadTunnel()) return false;
    loggy.warning("$observation, but IP routing is on for the egress adapter; not treating it as a hub failure");
    return true;
  }

  /// Whether a wrong device clock explains the dead tunnel just observed.
  ///
  /// Every hub refuses a REALITY handshake stamped more than 60 s from its own
  /// clock, so a phone that is two minutes fast looks exactly like a blocked
  /// hub, on the standby hub too. The same reasons as [_localRoutingExplains]
  /// apply: no failover, no failed check, no report; the home page tells the
  /// user to fix the clock instead. Only recent evidence counts (see
  /// [ClockSkewNotifier.explainsDeadTunnel]), so an old reading cannot hide a
  /// real outage.
  ///
  /// Called after the caller's last await, so the answer describes now.
  bool _clockExplains(String observation) {
    if (!ref.read(clockSkewNotifierProvider.notifier).explainsDeadTunnel()) return false;
    loggy.warning("$observation, but the device clock is wrong; not treating it as a hub failure");
    return true;
  }

  /// Refreshes now. Only a refresh with [announce] reports its result in a
  /// toast, and only the Account page's refresh button asks for one. Every
  /// other trigger (a resume while the clock warning is up, the expiry
  /// watchdog, a renewal, a plan change, a clock reading after a dead session)
  /// and the 15-minute cycle stay silent: they toasted "updated" or "failed"
  /// at moments nobody had asked for anything.
  Future<void> trigger({bool announce = false}) async {
    loggy.debug("triggering update${announce ? " (announced)" : ""}");
    _forceNextRun = true;
    if (announce) _announceNextRun = true;
    try {
      await _scheduler?.trigger();
    } finally {
      // The scheduler ignores a trigger while a refresh is running; the request
      // to announce is not left for a later cycle to act on.
      if (announce) _announceNextRun = false;
    }
  }

  @visibleForTesting
  Future<void> updateProfiles() async {
    var force = false;
    if (_forceNextRun) {
      force = true;
      _forceNextRun = false;
    }
    final announce = _announceNextRun;
    _announceNextRun = false;
    // Null unless the user asked for this refresh: see [trigger].
    final toasts = announce ? ref.read(inAppNotificationControllerProvider) : null;

    try {
      final previousRun = DateTime.tryParse(ref.read(sharedPreferencesProvider).requireValue.getString(prefKey) ?? "");

      if (!force && refreshRanRecently(previousRun, DateTime.now(), interval)) {
        loggy.debug("too soon! previous run: [$previousRun]");
        return;
      }
      loggy.debug("${force ? "[FORCED] " : ""}running, previous run: [$previousRun]");

      final remoteProfiles = await ref
          .read(profileRepositoryProvider)
          .requireValue
          .watchAll()
          .map(
            (event) => event.getOrElse((f) {
              loggy.error("error getting profiles");
              throw f;
            }).whereType<RemoteProfileEntity>(),
          )
          .first;

      final prefs = ref.read(sharedPreferencesProvider).requireValue;
      await for (final profile in Stream.fromIterable(remoteProfiles)) {
        final updateInterval = profile.options?.updateInterval;
        // A retryable 4012 asked for a longer wait; a forced refresh (the
        // user's "Check again", the expiry watchdog) is still honoured.
        final heldBack =
            !force &&
            refreshHeldBack(DateTime.tryParse(prefs.getString(accountRetryNotBeforeKey) ?? ""), DateTime.now());
        if (heldBack) {
          loggy.debug(
            "holding back profile [${profile.id}] refresh until [${prefs.getString(accountRetryNotBeforeKey)}]",
          );
        } else if (force || profileRefreshDue(updateInterval, profile.lastUpdate, DateTime.now())) {
          final t = ref.read(translationsProvider).requireValue;
          final result = await _refreshCarryingCounters(profile.url);
          await result.fold(
            (l) async {
              if (l case ProfileAccountUnavailableFailure(:final retryAfter) when l.isTransientVerdict) {
                await _applyTransient(profile, retryAfter);
                state = AsyncData((name: profile.name, success: false));
              } else if (l is ProfileSubscriptionExpiredFailure || l is ProfileAccountUnavailableFailure) {
                await _applyVerdict(profile, l);
                state = AsyncData((name: profile.name, success: false));
              } else {
                loggy.debug("error updating profile [${profile.id}]", l);
                // While the IP routing or device time warning is up it already
                // explains why nothing reaches the network, this refresh included.
                if (ref.read(localRoutingNotifierProvider) == null && ref.read(clockSkewNotifierProvider) == null) {
                  toasts?.showErrorToast(t.pages.profiles.msg.update.failureNamed(name: profile.name));
                }
                state = AsyncData((name: profile.name, success: false));
                // A refresh that failed WHILE CONNECTED is not noise — it is the
                // primary symptom of a blocked hub on iOS and desktop, where the
                // app's own traffic is captured by the tun and therefore dies
                // with the tunnel. Running the ladder only on success would have
                // confined this whole feature to Android, which is the one
                // platform that never needed it.
                //
                // Last, so the UI settles before a sequence that takes a minute.
                await _checkHubReachability(profile);
              }
            },
            (_) async {
              loggy.debug("profile [${profile.id}] updated successfully");
              // Before the reachability check, which can block for the length of
              // its confirmation delay: a failover is worth nothing without a
              // cache to fail over to.
              await _refreshStandbyCacheIfDue(profile);
              // A good config returned — the account is serving again. Cleared
              // BEFORE the ladder runs, so the ladder sees an account it may
              // act on.
              await _applyConfig(profile);
              await _checkHubReachability(profile);
              toasts?.showSuccessToast(t.pages.profiles.msg.update.success);
              state = AsyncData((name: profile.name, success: true));
            },
          );
        } else {
          loggy.debug(
            "skipping profile [${profile.id}] update. last successful update: [${profile.lastUpdate}] - interval: [${profile.options?.updateInterval}]",
          );
        }
      }
    } finally {
      await ref.read(sharedPreferencesProvider).requireValue.setString(prefKey, DateTime.now().toIso8601String());
    }
  }

  /// Keeps the precached standby config fresh.
  ///
  /// Runs only after a SUCCESSFUL primary refresh, and that is what makes the
  /// cadence self-limiting: a device that cannot reach the middleware never
  /// spends requests discovering it again, and a device that can costs one
  /// extra request a day.
  ///
  /// Failures are logged and swallowed. The standby config is an optimisation
  /// the client keeps for itself; the subscription it belongs to just refreshed
  /// successfully, so there is nothing here for the user to act on and a toast
  /// would only report an internal detail they cannot influence.
  Future<void> _refreshStandbyCacheIfDue(RemoteProfileEntity profile) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    final due = standbyRefreshDue(
      DateTime.tryParse(prefs.getString(standbyCachedAtKey) ?? ""),
      DateTime.tryParse(prefs.getString(standbyAttemptedAtKey) ?? ""),
      DateTime.now(),
    );
    if (!due) return;

    loggy.debug("standby config cache is due; fetching");
    await _fetchStandby(profile);
  }

  /// Caches the standby config for the profile a sign-in just imported.
  ///
  /// [_refreshStandbyCacheIfDue] runs only after a scheduled refresh, and the
  /// import counts as the last one, so the first fetch was an update interval
  /// away: an hour in which a blocked primary could not fail over ("standby
  /// cached: false", seen live on 2026-10-17). Its stamps can also describe the
  /// profile that was signed out, whose cache went with it, and those could
  /// hold the first fetch off for up to a day.
  ///
  /// So this ignores both and fetches once. The import that just succeeded is
  /// the successful primary refresh the scheduled path waits for, and a sign-in
  /// is rare and user-initiated: one extra request per sign-in. A failure is
  /// retried by the scheduled path, an hour after this attempt.
  Future<void> cacheStandbyAfterSignIn() async {
    // A fresh query, not activeProfileProvider: the import's row was written
    // moments ago and that provider's stream may not have delivered it yet.
    final active = await ref.read(profileRepositoryProvider).requireValue.watchActiveProfile().first;
    final profile = active.getOrElse((_) => null);
    if (profile is! RemoteProfileEntity) return;

    // Whatever this stamp says, the cache it dates left with the previous
    // profile. Left in place, it would also hold off the scheduled retry.
    await ref.read(sharedPreferencesProvider).requireValue.remove(standbyCachedAtKey);
    loggy.info("caching the standby config after sign-in");
    await _fetchStandby(profile);
  }

  /// One standby fetch: records the attempt, then the cache if it worked.
  ///
  /// Failures are logged and swallowed, for the reason [_refreshStandbyCacheIfDue]
  /// gives.
  Future<void> _fetchStandby(RemoteProfileEntity profile) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    // Stamped BEFORE the attempt, so a fetch that hangs or throws still backs
    // off. Recording it afterwards would leave a crash loop retrying forever.
    await prefs.setString(standbyAttemptedAtKey, DateTime.now().toIso8601String());

    final result = await ref.read(profileRepositoryProvider).requireValue.refreshStandbyConfig(profile).run();
    final failure = result.fold<ProfileFailure?>((l) => l, (_) => null);
    if (failure != null) {
      loggy.info("standby config refresh failed (${failure.runtimeType}); keeping any previous cache");
      return;
    }
    await prefs.setString(standbyCachedAtKey, DateTime.now().toIso8601String());
    // Info, not debug: whether a failover has anywhere to go is support data.
    loggy.info("standby config cached");
  }

  /// The reachability ladder: detect a dead primary hub, fail over to the
  /// precached standby config, and come back when there is reason to.
  ///
  /// Runs after EVERY refresh attempt, successful or not, while connected.
  ///
  /// Both outcomes are informative and neither is conclusive on its own. A
  /// refresh that succeeded may still have been rescued by a direct fallback
  /// around a dead tunnel; a refresh that failed may mean a blocked hub or a
  /// device with no connectivity at all. The ladder does not try to tell those
  /// apart from the refresh result — it probes, and then switches to find out.
  ///
  /// The switch itself is the discriminator, and that is what makes this work
  /// on every platform. An earlier design proved "the hub is dead, not the
  /// device" by fetching once through the tunnel and once around it; but the
  /// app's traffic only escapes the tun on Android, so on iOS and desktop both
  /// legs died together and nothing was ever detected. Here the client just
  /// switches hubs and looks again: if traffic flows, the hub was the problem;
  /// if it does not, the device was offline and we revert. Same discrimination,
  /// obtained by doing the thing we wanted to do anyway.
  Future<void> _checkHubReachability(RemoteProfileEntity profile) async {
    if (ref.read(connectionNotifierProvider).valueOrNull is! Connected) return;
    // A verdict on file explains every failure below; nothing here is about
    // the hub (§2.1 of the Worker's final handover).
    if (ref.read(accountStateNotifierProvider).blocksConnect) return;
    final prefs = ref.read(sharedPreferencesProvider).requireValue;

    if (configSlotOf(prefs.getString(activeConfigSlotKey)) == ConfigSlot.standby) {
      await _considerReturnToPrimary(profile);
      return;
    }

    // Nothing to observe, and nowhere to go. When a subscriber crosses their
    // rolling allowance the middleware serves the standby hub in the ORDINARY
    // response, so the config in the primary slot already dials it. Probing
    // here would measure the standby hub while counting the result as a primary
    // observation, and a failover would swap that hub for the identical one in
    // the standby slot.
    //
    // Read fresh from the row: the profile this cycle started with predates the
    // refresh that may have just changed the tier.
    if (await _currentTier(profile.id) != HubTier.primary) {
      loggy.debug("middleware is serving the standby tier; no primary hub to observe this cycle");
      return;
    }

    // Checked BEFORE probing, not just before switching: an offline device
    // would otherwise still burn the two probes and the confirmation delay on
    // every cycle to reach the same conclusion.
    if (!failoverAttemptDue(DateTime.tryParse(prefs.getString(hubOfflineBackoffKey) ?? ""), DateTime.now())) {
      loggy.debug("within the post-revert backoff; not probing");
      return;
    }

    // The probe goes through the location in use, and a direct node has its
    // own server: the answer would be about that server, not the hub. No probe,
    // no check recorded, no failover.
    if (_usesDirectNode) {
      loggy.debug("the location in use is a direct node; its probe says nothing about the hub");
      return;
    }

    if (await _tunnelCarriesTraffic(profile.url)) {
      await _recordCheck(failed: false);
      // Whatever was wrong has cleared; a later failure should get a fresh
      // attempt rather than inherit an old backoff.
      await prefs.remove(hubOfflineBackoffKey);
      return;
    }

    // One probe is a single sample, and a congested link can time a healthy
    // hub's request out. Confirm before restarting anyone's tunnel.
    loggy.info("tunnelled probe failed; confirming in ${hubConfirmDelay.inSeconds}s");
    await Future<void>.delayed(hubConfirmDelay);

    // The connection is re-checked ACROSS the delay, not just at entry. Thirty
    // seconds is long enough for a user to give up on a tunnel that is visibly
    // doing nothing and toggle it — and with the core stopped the confirming
    // probe fails instantly with connection-refused, which reads exactly like a
    // dead hub. That is a false detection built out of the user's own remedy.
    if (ref.read(connectionNotifierProvider).valueOrNull is! Connected) {
      loggy.info("connection changed during the confirmation delay; abandoning this detection");
      return;
    }

    if (await _tunnelCarriesTraffic(profile.url)) {
      // ONE check, not two. The pair of probes reached a single verdict, and it
      // was "carrying" — counting the failed first probe would make a flaky
      // request look like a hub problem, which is what the confirmation exists
      // to distinguish.
      await _recordCheck(failed: false);
      loggy.info("confirming probe succeeded; not failing over");
      return;
    }

    if (_localRoutingExplains("the confirming probe failed") || _clockExplains("the confirming probe failed")) return;
    await _recordCheck(failed: true);
    await _failOverToStandby(profile);
  }

  /// Moves this client onto the precached standby config and checks whether
  /// that fixed anything.
  Future<void> _failOverToStandby(RemoteProfileEntity profile) async {
    if (_failoverInFlight) return;
    _failoverInFlight = true;
    try {
      // Held from the stop to the report. An iOS app suspended part-way left a
      // tunnel with no core behind it (2026-10-19), and a probe cut off by the
      // suspension would read as a dead standby and revert to the blocked hub.
      await ref.read(raynCoreServiceProvider).withBackgroundTime(() => _failOverToStandbyLocked(profile));
    } finally {
      _failoverInFlight = false;
    }
  }

  Future<void> _failOverToStandbyLocked(RemoteProfileEntity profile) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    final repository = ref.read(profileRepositoryProvider).requireValue;
    final now = DateTime.now();
    final flips = recentFlips(prefs.getStringList(hubFlipsKey), now);

    final hasCache = (await repository.readConfig(profile.id, slot: ConfigSlot.standby).run()).isRight();
    // Re-read both rather than assuming: the confirmation delay above is 30s of
    // wall clock, during which a user connect may have moved the slot and a
    // refresh may have moved the tier.
    final slot = configSlotOf(prefs.getString(activeConfigSlotKey));
    final servedTier = await _currentTier(profile.id);
    if (!failoverAllowed(
      slot: slot,
      servedTier: servedTier,
      hasStandbyCache: hasCache,
      recentFlipCount: flips.length,
    )) {
      // Staying put is the right answer here. A client with no usable standby
      // config is better off on a dead primary it can still refresh from than
      // restarted onto nothing, and one that has already flapped its way
      // through the cap is telling us the switching is the problem.
      loggy.warning(
        "primary hub is not carrying traffic but failover is not available "
        "(slot: ${slot.name}, served tier: ${servedTier.name}, standby cached: $hasCache, "
        "flips in window: ${flips.length})",
      );
      return;
    }

    // Remember which primary we are leaving, so a later refresh can notice the
    // operator moved it — the fastest signal that the block was answered.
    final primaryConfig = (await repository.readConfig(profile.id).run()).toNullable();
    final digest = primaryConfig == null ? null : hubDigest(primaryConfig);

    loggy.warning("primary hub is not carrying traffic; switching to the standby hub");
    await prefs.setString(activeConfigSlotKey, ConfigSlot.standby.name);
    await prefs.setString(hubStandbySinceKey, now.toIso8601String());
    if (digest != null) {
      await prefs.setString(hubPrimaryDigestKey, digest);
      await prefs.setString(hubPrimaryTierKey, (await _currentTier(profile.id)).name);
    } else {
      // No fingerprint means the early-return path has nothing to compare, so
      // this leg will run to its full lease. Worth a line when someone asks why.
      await prefs.remove(hubPrimaryDigestKey);
      await prefs.remove(hubPrimaryTierKey);
      loggy.info("could not fingerprint the primary config; this standby leg will run to its lease");
    }

    if (!await ref.read(connectionNotifierProvider.notifier).restartForSlot(profile)) {
      loggy.error("could not restart onto the standby hub; reverting");
      await _returnToPrimary(profile, restart: false);
      return;
    }

    // Recorded HERE, not before the restart. The flap cap exists to bound how
    // often the core is torn down and every live connection dropped, so it must
    // count switches that happened — not intentions. `restartForSlot` refuses
    // while disconnected, which is exactly the case a user toggling mid-
    // detection produces, and charging them for it would let four such toggles
    // suppress genuine failover for a day while the log claimed four flips the
    // client never made.
    await prefs.setStringList(hubFlipsKey, [...flips.map((at) => at.toIso8601String()), now.toIso8601String()]);

    if (await _tunnelCarriesTrafficAfterRestart(profile.url)) {
      loggy.warning("the standby hub carries traffic; the primary hub was the problem");
      await _report(profile, HubSignal.unreachable);
      return;
    }

    // Neither hub works, so the fault was never the hub: an offline device, or
    // an account the backend has just disabled on every node — from inside
    // the tunnel the two are the same. Go back rather than leave someone
    // parked on the inferior link for a lease they did not earn, back off
    // before spending two more core restarts on the same answer, and — in the
    // gap the revert opens while the core is down, the one moment the app's
    // own request escapes the tun on every platform — ask the middleware
    // which of the two it was.
    loggy.info("the standby hub does not carry traffic either; reverting");
    await prefs.setString(hubOfflineBackoffKey, DateTime.now().toIso8601String());
    await _returnToPrimary(profile, probeAccount: true);
  }

  /// While on a forced standby leg, decides whether to go back.
  ///
  /// Two triggers, cheapest first. The digest check is the one that usually
  /// fires: the operator rotates a blocked hub's address, the standby tunnel
  /// carries the refresh that delivers the new one, and the client returns
  /// immediately instead of waiting out a lease for a hub that has already
  /// moved. The lease is the fallback for a block being ridden out in place.
  Future<void> _considerReturnToPrimary(RemoteProfileEntity profile) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    final stored = prefs.getString(hubPrimaryDigestKey);
    final currentConfig = (await ref.read(profileRepositoryProvider).requireValue.readConfig(profile.id).run())
        .toNullable();
    final current = currentConfig == null ? null : hubDigest(currentConfig);

    if (primaryHubMoved(
      storedDigest: stored,
      currentDigest: current,
      storedTier: hubTierOf(prefs.getString(hubPrimaryTierKey)),
      currentTier: await _currentTier(profile.id),
    )) {
      loggy.info("the primary hub's address changed while we were on standby; returning to it");
      await _returnToPrimary(profile);
      return;
    }

    if (standbyLeaseExpired(DateTime.tryParse(prefs.getString(hubStandbySinceKey) ?? ""), DateTime.now())) {
      loggy.info("standby lease expired; returning to the primary hub to retest it");
      await _returnToPrimary(profile);
    }
  }

  /// Clears the forced standby leg and puts the core back on the primary config.
  ///
  /// [restart] is false only when the core is already down, in which case there
  /// is nothing to restart and the next connect will read the cleared slot.
  ///
  /// [probeAccount] asks the middleware about the account while the core is
  /// down (see [_accountVerdictExplainsFailure]). A verdict leaves the core
  /// down — the connect guard holds and the renewal screen is up — instead of
  /// restarting onto a hub that will not serve; a config, or a host failure,
  /// restarts the primary as before.
  Future<void> _returnToPrimary(RemoteProfileEntity profile, {bool restart = true, bool probeAccount = false}) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    await prefs.remove(activeConfigSlotKey);
    await prefs.remove(hubStandbySinceKey);
    await prefs.remove(hubPrimaryDigestKey);
    await prefs.remove(hubPrimaryTierKey);
    if (!restart) return;
    // Held across the restart and its probe, for the same reason as the switch
    // to standby (see _failOverToStandby).
    await ref.read(raynCoreServiceProvider).withBackgroundTime(() => _restartOnPrimary(profile, probeAccount));
  }

  Future<void> _restartOnPrimary(RemoteProfileEntity profile, bool probeAccount) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    final connection = ref.read(connectionNotifierProvider.notifier);
    if (!await connection.stopForSlot()) return;
    if (probeAccount && await _accountVerdictExplainsFailure(profile)) {
      loggy.info("the account is not being served; leaving the core down");
      // The backoff was for an offline device, and this was not one.
      await prefs.remove(hubOfflineBackoffKey);
      return;
    }
    if (!await connection.startForSlot(profile)) return;
    // Back on the primary, but the probe would go through a direct node and
    // say nothing about the hub, so there is no verdict to record or report.
    if (_usesDirectNode) {
      loggy.info("back on the primary hub; the location in use is a direct node, so not probing it");
      return;
    }
    // A verdict about the primary hub like any other, and one of the few this
    // client gets while a block persists: every other check is suppressed on a
    // standby leg.
    final carrying = await _tunnelCarriesTrafficAfterRestart(profile.url);
    // The account probe just above went out with the core down, so on every
    // platform its answer carried a fresh `Date` for the clock check.
    if (!carrying &&
        (_localRoutingExplains("the primary hub carries nothing after returning to it") ||
            _clockExplains("the primary hub carries nothing after returning to it"))) {
      return;
    }
    await _recordCheck(failed: !carrying);
    // Only worth telling the middleware once we know the primary works again.
    if (carrying) await _report(profile, HubSignal.recovered);
  }

  /// Tells the middleware what we observed, over the tunnel that works.
  ///
  /// Informational only — the switch has already happened. It is aggregated per
  /// cohort so that many reports from one cohort become an ops alert, so a
  /// single client failing to deliver one costs nothing and must never be
  /// allowed to affect what this client does next.
  Future<void> _report(RemoteProfileEntity profile, HubSignal signal) async {
    final result = await _refreshCarryingCounters(profile.url, signal: signal);
    if (result.isLeft()) loggy.info("could not deliver the [${signal.wireValue}] report; it will be re-sent");
  }

  /// The quota tier as of RIGHT NOW, read from the row rather than from the
  /// profile this cycle started with.
  ///
  /// That distinction is load-bearing. The `profile` threaded through this
  /// notifier is the snapshot taken before `upsertRemote` ran, so its headers
  /// are one refresh behind — while the config file the fingerprint is taken
  /// from has just been rewritten. Comparing a stale tier against a fresh
  /// digest would report "tier unchanged" on precisely the cycle a quota move
  /// changed the address, which is the one cycle the guard in
  /// [primaryHubMoved] exists to catch.
  Future<HubTier> _currentTier(String profileId) async {
    final fresh = (await ref.read(profileRepositoryProvider).requireValue.getById(profileId).run()).toNullable();
    return hubTierOf(subscriptionHeader(fresh, 'subscription-hub-tier'));
  }

  /// Records one verdict about the primary hub.
  ///
  /// Counts VERDICTS, not HTTP probes. A confirmed detection makes two probes
  /// and reaches one conclusion; counting probes would halve the failure rate
  /// of a fully blocked client and make the number impossible to reason about
  /// without knowing the ladder's internals.
  ///
  /// Deliberately not called for the probe taken immediately after switching to
  /// standby: that one tests the OTHER hub, and belongs in neither the
  /// numerator nor the denominator.
  Future<void> _recordCheck({required bool failed}) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    await prefs.setInt(hubChecksKey, bumpCounter(prefs.getInt(hubChecksKey) ?? 0));
    if (failed) {
      await prefs.setInt(hubFailuresKey, bumpCounter(prefs.getInt(hubFailuresKey) ?? 0));
    }
  }

  /// A subscription refresh that also delivers the observation window.
  ///
  /// Snapshot, send, and subtract only what was sent — and only on success.
  ///
  /// Both halves of that matter. Subtracting rather than zeroing preserves a
  /// check that landed while the request was in flight. Clearing only on
  /// success is the entire reason these are counters: on iOS and desktop a
  /// blocked hub fails the refresh itself, so the window stays open across
  /// however many cycles it takes for a failover to restore a working tunnel,
  /// and the backlog then goes out in one report.
  Future<Either<ProfileFailure, Unit>> _refreshCarryingCounters(String url, {HubSignal? signal}) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    final sent = (checks: prefs.getInt(hubChecksKey) ?? 0, failures: prefs.getInt(hubFailuresKey) ?? 0);

    final result = await ref
        .read(profileRepositoryProvider)
        .requireValue
        .upsertRemote(url, signal: signal, counters: sent)
        .run();

    if (result.isRight() && sent.checks > 0) {
      await prefs.setInt(hubChecksKey, settleCounter(prefs.getInt(hubChecksKey) ?? 0, sent.checks));
      await prefs.setInt(hubFailuresKey, settleCounter(prefs.getInt(hubFailuresKey) ?? 0, sent.failures));
    }
    return result;
  }

  /// One tunnelled fetch: does the hub carry traffic?
  ///
  /// Single-leg by design. `proxyOnly` pins it to the core, so a failure is a
  /// statement about the tunnel and nothing else — the ordinary `both` mode
  /// would silently fall through to a direct connection and report success for
  /// a completely dead hub.
  ///
  /// Every exit in a profile but a direct node is VLESS to the SAME hub
  /// address (callers stand down while a direct node is in use), differentiated
  /// only by the route code in its UUID, so one fetch is a fair test of the hub
  /// rather than of any single exit.
  Future<bool> _tunnelCarriesTraffic(String url) async {
    try {
      await ref
          .read(httpClientProvider)
          .getText(url, proxyOnly: true, userAgent: ref.read(appInfoProvider).requireValue.subscriptionUserAgent);
      return true;
    } catch (err) {
      loggy.debug("tunnelled probe failed (${err.runtimeType})");
      return false;
    }
  }

  /// [_tunnelCarriesTraffic] for the probe right after a core restart, which
  /// gets one more attempt (see [probeAfterRestart]).
  Future<bool> _tunnelCarriesTrafficAfterRestart(String url) => probeAfterRestart(
    () => _tunnelCarriesTraffic(url),
    onRetry: () =>
        loggy.info("the probe after the restart failed; trying once more in ${hubPostRestartRetryDelay.inSeconds}s"),
  );

  /// Bookkeeping for an account verdict, shared by the poll and the
  /// reachability probe: record it (the home page, the connect guard and the
  /// renewal screen read it), notify (deduped) and keep the last config. The
  /// backend disables the tunnel server-side, so the client does not
  /// disconnect. Polling continues: a renewal turns the next poll into a
  /// config, or a `new-url` for a lapsed token.
  Future<void> _applyVerdict(RemoteProfileEntity profile, ProfileFailure failure) async {
    loggy.info("profile [${profile.id}] account verdict: ${failure.runtimeType}");
    _endTransient();
    await ref.read(accountStateNotifierProvider.notifier).recordFailure(failure);
    await _raiseAccountVerdict(
      failure is ProfileSubscriptionExpiredFailure
          ? NotificationKind.subscriptionExpired
          : NotificationKind.accountUnavailable,
    );
  }

  /// A temporary account state (the Worker's `retry_after`): it clears without
  /// the user paying. No verdict, nothing shown — the stored config keeps
  /// serving — and the reachability ladder stays out of it. One early re-check
  /// at `max(retry_after, 30 s)`; if that comes back unchanged, later polls are
  /// held to `max(retry_after, 15 min)` (§4.3 of the Worker's final handover).
  Future<void> _applyTransient(RemoteProfileEntity profile, Duration? retryAfter) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    final first = !_transientSeen;
    _transientSeen = true;
    final wait = first ? transientRecheckDelay(retryAfter) : refreshHoldFor(retryAfter);
    loggy.info(
      "profile [${profile.id}] temporary account state; ${first ? "re-checking once" : "next refresh"} in ${wait.inSeconds} s",
    );
    await prefs.setString(accountRetryNotBeforeKey, DateTime.now().add(wait).toIso8601String());
    _transientTimer?.cancel();
    _transientTimer = null;
    if (first) {
      _transientTimer = Timer(wait, () {
        _transientTimer = null;
        unawaited(trigger());
      });
    }
  }

  void _endTransient() {
    _transientSeen = false;
    _transientTimer?.cancel();
    _transientTimer = null;
  }

  /// A config was persisted: whatever verdict was on file, the account is
  /// serving again. A standby leg that began while the account was not served
  /// was never about the hub, so it is not carried over: the primary is
  /// re-tested instead of ridden out to its lease (§2.1 of the Worker's final
  /// handover).
  Future<void> _applyConfig(RemoteProfileEntity profile) async {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    final previous = ref.read(accountStateNotifierProvider);
    _endTransient();
    await ref.read(accountStateNotifierProvider.notifier).recordActive();
    await _clearAccountVerdicts();
    await prefs.remove(accountRetryNotBeforeKey);

    final blockedSince = switch (previous) {
      AccountExpired(:final detectedAt) => detectedAt,
      AccountUnavailable(:final detectedAt) => detectedAt,
      AccountActive() => null,
    };
    if (blockedSince == null) return;
    final standbySince = DateTime.tryParse(prefs.getString(hubStandbySinceKey) ?? "");
    if (configSlotOf(prefs.getString(activeConfigSlotKey)) == ConfigSlot.standby &&
        standbySince != null &&
        !standbySince.toUtc().isBefore(blockedSince.toUtc())) {
      loggy.info("the standby leg began while the account was not served; re-testing the primary hub");
      await _returnToPrimary(profile);
    }
  }

  /// §2.1 of the Worker's final handover. From inside the tunnel a disabled
  /// account is indistinguishable from a blocked hub: no exit carries traffic,
  /// on either hub. So before a dead tunnel is written off as the device being
  /// offline, the middleware is asked once — at most once a minute — whether
  /// the account is still being served. A verdict explains the failure: it is
  /// recorded like any other, the reachability counters gathered meanwhile are
  /// discarded (they were never about the hub), and the caller neither
  /// restarts onto a hub that will not serve nor reports one. A config means
  /// the hub, or the device, really was the problem, and the ladder carries on;
  /// so does a host failure.
  ///
  /// Called with the core stopped: on iOS and desktop the app's own request
  /// dies with the tunnel, and the revert is the one moment every platform can
  /// reach the middleware.
  Future<bool> _accountVerdictExplainsFailure(RemoteProfileEntity profile) async {
    if (ref.read(accountStateNotifierProvider).blocksConnect) return true;
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    final now = DateTime.now();
    if (!verdictProbeDue(DateTime.tryParse(prefs.getString(accountVerdictProbeAtKey) ?? ""), now)) {
      loggy.debug("asked the middleware about the account within the last minute; treating this as a hub failure");
      return false;
    }
    await prefs.setString(accountVerdictProbeAtKey, now.toIso8601String());
    loggy.info("no hub carries traffic; asking the middleware whether the account is still being served");
    final result = await _refreshCarryingCounters(profile.url);
    return result.fold<Future<bool>>(
      (l) async {
        if (l case ProfileAccountUnavailableFailure(:final retryAfter) when l.isTransientVerdict) {
          // Not a hub problem either: nothing to switch for.
          await _applyTransient(profile, retryAfter);
          return true;
        }
        if (l is ProfileSubscriptionExpiredFailure || l is ProfileAccountUnavailableFailure) {
          await _applyVerdict(profile, l);
          await prefs.remove(hubChecksKey);
          await prefs.remove(hubFailuresKey);
          return true;
        }
        return false;
      },
      (_) async {
        await _applyConfig(profile);
        return false;
      },
    );
  }

  static const _verdictKinds = [NotificationKind.subscriptionExpired, NotificationKind.accountUnavailable];

  /// One persistent notification per account verdict, deduped so repeated
  /// polls while blocked don't spam the inbox, and swapped when the verdict
  /// changes kind (an expired account that is then suspended, or the reverse)
  /// so the inbox never shows both.
  Future<void> _raiseAccountVerdict(NotificationKind kind) async {
    final dao = ref.read(notificationDataSourceProvider);
    for (final other in _verdictKinds) {
      if (other != kind) await dao.deleteByKind(other);
    }
    if (await dao.hasAnyOfKind(kind)) return;
    await dao.insert(AppNotificationsCompanion.insert(id: const Uuid().v4(), kind: kind, createdAt: DateTime.now()));
  }

  Future<void> _clearAccountVerdicts() async {
    final dao = ref.read(notificationDataSourceProvider);
    for (final kind in _verdictKinds) {
      await dao.deleteByKind(kind);
    }
  }
}
