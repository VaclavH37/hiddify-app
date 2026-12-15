import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:hiddify/features/profile/model/config_slot.dart';
import 'package:hiddify/features/profile/model/direct_node.dart';
import 'package:hiddify/features/profile/model/hub_tier.dart';

/// What the core reports for an exit whose URL test failed.
///
/// sing-box stores a failed test as `TimeoutDelay = 65535`
/// (`common/monitoring/outbound_monitoring.go`), which reaches us as
/// `OutboundInfo.urlTestDelay`. The threshold is the same loose one the latency
/// pill uses, so the client and the UI agree on what "Timeout" means.
const hubUrlTestTimeout = 65000;

/// How long every exit must stay timed out before it counts as a verdict.
///
/// The core's own test has a 5 s timeout, so a blocked hub turns the whole
/// group red within about five seconds of connecting. Waiting one further
/// window costs ten seconds and buys the difference between "one sweep failed"
/// and "the hub is not carrying traffic" — against a detection path that
/// otherwise takes minutes, that is cheap.
const hubUrlTestWindow = Duration(seconds: 10);

/// Whether every exit in the group has timed out.
///
/// Takes raw delays rather than the proxy model so this stays a pure function
/// over ints, testable without protobufs.
///
/// An untested exit reports 0, which is below the threshold — so a group the
/// core has only partly swept is deliberately NOT a verdict. Every exit but a
/// direct node dials the same hub address, differing only in the route code
/// inside its UUID, so all of them failing is a statement about the hub rather
/// than about any exit.
bool allExitsTimedOut(Iterable<int> delays) {
  if (delays.isEmpty) return false;
  return delays.every((delay) => delay >= hubUrlTestTimeout);
}

/// Whether a sustained all-timeout has lasted long enough to act on.
///
/// A negative elapsed means the device clock moved backwards between the stamp
/// and now. That is not a measurement, so it is not a confirmation — the caller
/// re-stamps rather than either acting on it or wedging until real time catches
/// up.
bool urlTestFailureConfirmed(DateTime? firstSeenAt, DateTime now) {
  if (firstSeenAt == null) return false;
  final elapsed = now.difference(firstSeenAt);
  if (elapsed.isNegative) return false;
  return elapsed >= hubUrlTestWindow;
}

/// How long to wait for the results of the re-test [UrlTestWatch] asks for:
/// the core's 5 s test timeout, its 1 s publish debounce, and a margin. The core
/// tests up to 10 locations at once, so every result of a typical list is in by
/// then. None at all is silence, and silence is not a verdict.
const hubRetestGuard = Duration(seconds: 12);

/// One location as the fast path sees it: its URL-test delay, and when that
/// result was measured (null when the core has not tested it).
typedef ExitObservation = ({int delay, DateTime? testedAt});

/// The core's view of the locations at one moment, as the fast path reads it.
///
/// [selected] is what traffic uses now: the selector's chosen entry, whose
/// result is its chosen location's. It raises the alarm. [all] is every
/// location that dials the hub, each once. It decides: those all dial the same
/// hub, so all of them failing a fresh test is a statement about the hub, while
/// one of them answering proves the hub carries traffic. A direct node has its
/// own server, so it is in [selected] when in use and never in [all]
/// (`isDirectNodeTag`).
typedef UrlTestSnapshot = ({List<ExitObservation> selected, List<ExitObservation> all});

/// Whether a location answered: tested, and inside the timeout.
bool _answered(ExitObservation exit) => exit.delay > 0 && exit.delay < hubUrlTestTimeout;

/// What the caller does after feeding [UrlTestWatch] an event or a timer.
enum UrlTestWatchStep {
  /// Nothing new; any running timer stays.
  none,

  /// An open window closed (the location in use answered, or there is nothing
  /// to judge): cancel the timer.
  reset,

  /// The location in use just timed out: start the [hubUrlTestWindow] timer.
  armWindow,

  /// The window passed with the location in use still timed out: ask the core
  /// to re-test every location now, and start the [hubRetestGuard] timer.
  retest,

  /// Another location answered its re-test: the hub carries traffic, and only
  /// the location in use is failing. Not a hub failure; cancel the timer.
  hubAnswered,

  /// Every location's re-test timed out: the hub is not carrying traffic.
  confirm,
}

/// The fast failover's decision: the location in use timed out, stayed that
/// way for [hubUrlTestWindow], and then a re-test of every location timed out
/// as well.
///
/// The window runs on a timer, not on the next event. Results only arrive
/// when something tests: the core's sweep is 20–40 minutes apart, and its
/// per-location re-check needs failing traffic (every 30 s at most), so an idle
/// user could otherwise wait for an event that never comes. Captured on
/// 2026-10-16: every result of a 3-minute dead session arrived in its first
/// second.
///
/// The verdict needs FRESH results, measured after the re-test was requested.
/// That keeps "one bad sweep" from counting as a blocked hub, and it makes a
/// stale list (the stream replays the previous session's last one when it is
/// opened) unable to confirm anything.
///
/// And it needs EVERY location. The alarm comes from the location in use, and
/// it used to be the whole verdict: the core's main stream carries only each
/// group's chosen entry, so one location failing behind a healthy hub read as
/// a dead hub. Live on 2026-10-18, Los Angeles timed out three times while the
/// hub served other locations, and the watch declared the primary hub blocked;
/// only a missing standby config stopped a needless failover and a false
/// "unreachable" report to the middleware.
///
/// One verdict per run of timeouts, whichever way it goes. After it, the watch
/// stays quiet until the location in use answers or the caller resets it for a
/// new core session.
///
/// Pure, so every rule is a plain test; the caller owns the timers.
class UrlTestWatch {
  DateTime? _since;
  DateTime? _retestAt;
  bool _timedOut = false;

  /// Fresh re-test results seen so far in this re-test, every one timed out.
  int _freshTimedOut = 0;

  /// A verdict was reached and the location in use is still timing out.
  ///
  /// More timeouts are that verdict again. Without this the watch re-opened
  /// its window on the core's next result, and when the verdict could not be
  /// acted on (no standby cached, the hour's backoff, the flap cap) it
  /// re-tested and re-decided every ~30 s for the rest of the session: seen
  /// live on 2026-10-17. The ladder still covers a hub that stays dead.
  bool _decided = false;

  /// An event from the core: the locations as they stand now.
  UrlTestWatchStep observe(UrlTestSnapshot snapshot, DateTime now) {
    if (!allExitsTimedOut(snapshot.selected.map((exit) => exit.delay))) {
      final open = _since != null || _retestAt != null;
      reset();
      return open ? UrlTestWatchStep.reset : UrlTestWatchStep.none;
    }
    if (_decided) return UrlTestWatchStep.none;
    _timedOut = true;
    final retestAt = _retestAt;
    if (retestAt != null) {
      // A list with no locations of its own can only be judged by what is in use.
      final judged = snapshot.all.isEmpty ? snapshot.selected : snapshot.all;
      final fresh = judged.where((exit) => exit.testedAt?.isAfter(retestAt) ?? false).toList();
      if (fresh.any(_answered)) {
        _decide();
        return UrlTestWatchStep.hubAnswered;
      }
      _freshTimedOut = fresh.length;
      // The rest are still being tested; the guard decides if they never report.
      if (fresh.length < judged.length) return UrlTestWatchStep.none;
      _decide();
      return UrlTestWatchStep.confirm;
    }
    final since = _since;
    // A first sighting, or a clock that moved backwards: see urlTestFailureConfirmed.
    if (since == null || now.isBefore(since)) {
      _since = now;
      return UrlTestWatchStep.armWindow;
    }
    return UrlTestWatchStep.none;
  }

  /// The [hubUrlTestWindow] timer fired.
  UrlTestWatchStep windowElapsed(DateTime now) {
    if (_since == null || _retestAt != null || !_timedOut) return UrlTestWatchStep.none;
    if (!urlTestFailureConfirmed(_since, now)) {
      // Early by the wall clock, or the clock moved: start the window again
      // rather than decide on a measurement that is not one.
      _since = now;
      return UrlTestWatchStep.armWindow;
    }
    _retestAt = now;
    _freshTimedOut = 0;
    return UrlTestWatchStep.retest;
  }

  /// The [hubRetestGuard] timer fired before every location reported.
  ///
  /// Fresh results that all timed out, with none answering, are the verdict:
  /// the locations still unreported dial the same hub. No fresh result at all
  /// is silence: another window, not a verdict.
  UrlTestWatchStep retestExpired(DateTime now) {
    if (_retestAt == null) return UrlTestWatchStep.none;
    if (_freshTimedOut > 0) {
      _decide();
      return UrlTestWatchStep.confirm;
    }
    _retestAt = null;
    _since = now;
    return UrlTestWatchStep.armWindow;
  }

  void _decide() {
    reset();
    _decided = true;
  }

  void reset() {
    _since = null;
    _retestAt = null;
    _timedOut = false;
    _freshTimedOut = 0;
    _decided = false;
  }
}

/// How long to wait before the confirming probe.
///
/// Long enough that a transient stall has passed, short enough that the user is
/// still in the app looking at a tunnel that is not working.
const hubConfirmDelay = Duration(seconds: 30);

/// How long to wait before the second probe after a core restart.
///
/// A freshly started core picks a location before its first URL-test round is
/// in, and when that location fails its test the group moves on and closes
/// what was running through it, the probe included. Live on 2026-10-19
/// (Android): the standby core started on Los Angeles, moved to Seattle about a
/// second later, and the probe's DNS lookup died with "use of closed network
/// connection"; only the HTTP client's own retry saved it. The core's test
/// times out after 5 s, so by then its first round is in.
const hubPostRestartRetryDelay = Duration(seconds: 5);

/// The probe that follows a core restart: one more attempt,
/// [hubPostRestartRetryDelay] after a failed one.
///
/// Only for those probes. They decide where the client goes next, and a false
/// "dead" after the switch to standby sends it back to the blocked hub with the
/// offline backoff set. The ladder's own probe already has a confirming probe
/// [hubConfirmDelay] later.
///
/// [onRetry] runs before the wait, for the log.
Future<bool> probeAfterRestart(
  Future<bool> Function() probe, {
  void Function()? onRetry,
  Future<void> Function(Duration) wait = _wait,
}) async {
  if (await probe()) return true;
  onRetry?.call();
  await wait(hubPostRestartRetryDelay);
  return probe();
}

Future<void> _wait(Duration duration) => Future<void>.delayed(duration);

/// How long a forced standby leg lasts before the client retries the primary.
///
/// Once on standby the client is not dialling the primary hub any more, so
/// neither side can observe whether the block has cleared. A lease is the only
/// mechanism available, and 12 h is the trade between churn while a block
/// persists and time spent on the inferior link after it lifts.
///
/// It is a ceiling, not a schedule. Both faster paths — the primary's address
/// changing (see [hubDigest]) and a user-initiated connect — return sooner, and
/// in practice one of them usually fires first.
const hubStandbyLease = Duration(hours: 12);

/// Minimum time on standby before a user-initiated connect retries the primary.
///
/// Without it, a user toggling the VPN because it is not working gets a broken
/// primary attempt on every single toggle. With it the first toggle retries the
/// primary — the point of the feature, since the block may have cleared — and
/// any toggle in the next quarter hour goes straight to the link that works.
const hubRetryPrimaryFloor = Duration(minutes: 15);

/// Slot flips permitted inside [hubFlapWindow].
///
/// The backstop for a primary hub that is intermittently reachable: enough of
/// the probe window to pass for the ladder to fail over, enough to fail the
/// confirming probe and revert, repeatedly. Each flip restarts the core and
/// drops every live connection, so an oscillation is far worse for the user
/// than simply staying put on either hub.
///
/// Four is deliberately loose. It has to leave room for the legitimate
/// sequence — fail over, confirm, revert because the device was offline — to
/// happen more than once a day without tripping.
const hubFlapCap = 4;

/// The window [hubFlapCap] is counted over.
const hubFlapWindow = Duration(hours: 24);

/// How long to wait after a failover that REVERTED before attempting another.
///
/// A revert means neither hub carried traffic, i.e. the device was offline
/// rather than the primary being blocked. Offline persists for minutes or
/// hours, so without this every refresh cycle would repeat the whole sequence —
/// two probes, a restart onto standby, a probe, a restart back — to re-learn a
/// fact that has not changed. Two core restarts per cycle, each dropping every
/// live connection, is a heavy price for a device that cannot reach anything.
///
/// A failover that SUCCEEDS never sets this: the client is on standby and the
/// return path runs from then on instead.
const hubOfflineBackoff = Duration(hours: 1);

/// When a failover last reverted for want of any working hub.
const hubOfflineBackoffKey = 'hub_offline_backoff_at';

/// Whether enough time has passed since a reverted failover to probe again.
bool failoverAttemptDue(DateTime? lastRevertAt, DateTime now) {
  if (lastRevertAt == null) return true;
  final elapsed = now.difference(lastRevertAt);
  return elapsed.isNegative || elapsed >= hubOfflineBackoff;
}

/// When the current forced standby leg began. Absent means we are not on a
/// forced standby leg — which is not the same as being on the primary hub, as
/// the middleware can serve standby outbounds for quota reasons entirely
/// independently (see [ConfigSlot]).
const hubStandbySinceKey = 'hub_standby_since';

/// Fingerprint of the primary config in force when we failed away from it, so
/// a later refresh can notice the hub moved. See [hubDigest].
const hubPrimaryDigestKey = 'hub_primary_digest';

/// The quota tier in force when [hubPrimaryDigestKey] was taken.
///
/// Without it the fingerprint cannot tell a hub rotation from a quota move —
/// see [primaryHubMoved].
const hubPrimaryTierKey = 'hub_primary_tier';

/// ISO-8601 instants of recent slot flips, for the flap cap.
const hubFlipsKey = 'hub_slot_flips';

/// Request header carrying a reachability report to the middleware.
///
/// Lowercase to match the response-header convention, and because the
/// middleware's allow-list matching is case-sensitive.
const hubSignalHeader = 'x-rayn-hub-signal';

/// Request headers carrying the reachability failure RATE.
///
/// The edge markers below say a block started or ended; these say how much of
/// what the client observed was bad, which is what makes one cohort's trouble
/// comparable with another's.
const hubChecksHeader = 'x-rayn-hub-checks';
const hubFailuresHeader = 'x-rayn-hub-failures';

/// The undelivered observation window.
///
/// Counters rather than a verdict per request, and that is the whole point: on
/// iOS and desktop a blocked hub fails the refresh itself, so observations
/// accumulate with no way to report them until a failover restores a working
/// tunnel. A per-request verdict would simply be lost. These survive and go out
/// as a backlog.
const hubChecksKey = 'hub_checks';
const hubFailuresKey = 'hub_failures';

/// Ceiling on either counter.
///
/// Deliberately lossy at the top: a saturated window under-reports rather than
/// overflowing into nonsense. At roughly one check per refresh interval this is
/// about ten days of undelivered observation, so it binds only for a device
/// that has been unable to reach the middleware for that long — by which point
/// the exact figure has stopped mattering.
const hubCounterCap = 255;

/// One observation window, as sent.
typedef HubCounters = ({int checks, int failures});

/// Saturating increment.
///
/// A negative stored value means a corrupt preference, not a real count, so it
/// restarts from zero rather than being trusted or propagated.
int bumpCounter(int current, {int by = 1}) {
  final base = current < 0 ? 0 : current;
  final next = base + by;
  return next > hubCounterCap ? hubCounterCap : next;
}

/// What remains of a counter after a delivery of [sent].
///
/// Subtracts rather than zeroing, because a check can land between the request
/// being built and the response arriving — zeroing would discard an observation
/// that was never reported. Floors at zero, so a `sent` larger than the current
/// value (a counter saturated and since settled, or a corrupt preference)
/// cannot drive it negative.
int settleCounter(int current, int sent) {
  final remaining = (current < 0 ? 0 : current) - (sent < 0 ? 0 : sent);
  return remaining < 0 ? 0 : remaining;
}

/// What the client is telling the middleware about the primary hub.
///
/// Purely informational since failover became local. The client has already
/// switched hubs by the time it sends one of these; the middleware aggregates
/// them per cohort so that "many subscribers on cohort A cannot reach the
/// primary" becomes an ops alert. Nothing the middleware does with a signal
/// changes what this client does next.
enum HubSignal {
  /// The primary hub stopped carrying traffic and the standby hub does. Sent
  /// over the standby tunnel, after the switch has already happened.
  unreachable('unreachable'),

  /// The client is back on the primary hub and it is carrying traffic. The only
  /// way the middleware ever learns a block has lifted.
  recovered('recovered');

  const HubSignal(this.wireValue);

  final String wireValue;
}

/// Whether a confirmed detection may actually move this client to standby.
///
/// Detection and permission are separate on purpose. The probe result says the
/// hub is dead; this says whether failing over would help. All must hold, and
/// when this refuses the right outcome is to stay put and log — a client with
/// no usable standby config is better off on a dead primary it can still
/// refresh from than restarted onto nothing.
///
/// [servedTier] is the tier the MIDDLEWARE last served, which is not the same
/// question as [slot]. `slot` says whether *we* have forced the standby config;
/// `servedTier` says whether the config the middleware put in the primary slot
/// already dials the standby hub because this subscriber is over their quota
/// allowance. In that state the active config and the precached one dial the
/// SAME hub, so a failover would restart the core onto an identical
/// destination — two restarts and a flap-cap entry for a swap that changes
/// nothing.
bool failoverAllowed({
  required ConfigSlot slot,
  required HubTier servedTier,
  required bool hasStandbyCache,
  required int recentFlipCount,
}) {
  if (slot != ConfigSlot.primary) return false;
  if (servedTier != HubTier.primary) return false;
  if (!hasStandbyCache) return false;
  return recentFlipCount < hubFlapCap;
}

/// Whether a forced standby leg has run its course.
///
/// A null [standbySince] means the leg has no recorded start — a preference
/// cleared underneath us, or a build that predates this key. Treated as expired
/// so the client returns to the primary and re-derives its state from a fresh
/// observation, rather than sitting on standby forever with nothing to time out.
bool standbyLeaseExpired(DateTime? standbySince, DateTime now) {
  if (standbySince == null) return true;
  final elapsed = now.difference(standbySince);
  return elapsed.isNegative || elapsed >= hubStandbyLease;
}

/// Whether a user-initiated connect should retry the primary hub.
///
/// Null [standbySince] means we are not on a forced standby leg, so there is
/// nothing to retry.
bool retryPrimaryDue(DateTime? standbySince, DateTime now) {
  if (standbySince == null) return false;
  final elapsed = now.difference(standbySince);
  return elapsed.isNegative || elapsed >= hubRetryPrimaryFloor;
}

/// The slot flips still inside [hubFlapWindow].
///
/// Unparseable entries are dropped rather than treated as recent: the list is
/// only ever written by this client, so a bad entry means corruption, and
/// counting corruption toward a cap that suppresses failover would disable the
/// feature silently.
///
/// So are FUTURE entries. A device clock that jumps forward stamps flips ahead
/// of real time, and those would otherwise sit in the window suppressing
/// failover until the clock caught up — potentially for years.
List<DateTime> recentFlips(List<String>? raw, DateTime now) =>
    (raw ?? const []).map(DateTime.tryParse).whereType<DateTime>().where((at) {
      final age = now.difference(at);
      return !age.isNegative && age < hubFlapWindow;
    }).toList();

/// A stable fingerprint of the hub addresses a config dials.
///
/// The distinct outbound `server` values, sorted, hashed. Each part earns its
/// place:
///
/// * **Distinct and sorted**, because outbound order and count vary between
///   responses for reasons that have nothing to do with the hub — the
///   middleware re-tags and re-groups exits continuously — while the address
///   set changes only when the hub actually moves.
/// * **Hashed**, because this is written to a preference file and quoted in
///   logs. The hub address is the single most sensitive value in the config and
///   it must not leak through the mechanism that watches it.
/// * **Without a direct node** ([isDirectNodeTag]). Its server is not the hub's,
///   and it is the same in both tiers, so counting it made adding, removing or
///   re-addressing that one node read as "the primary hub moved", and stopped
///   the standby guard from proving the standby avoids the primary hub.
///
/// Returns null when the config cannot be read as one, which callers must treat
/// as "no opinion" rather than as "changed" — a parse failure is not evidence
/// the hub moved.
String? hubDigest(String configJson) {
  try {
    final decoded = jsonDecode(configJson);
    if (decoded is! Map) return null;
    final outbounds = decoded['outbounds'];
    if (outbounds is! List) return null;
    final servers =
        outbounds
            .whereType<Map>()
            .where((outbound) => !isDirectNodeTag(outbound['tag']?.toString() ?? ''))
            .map((outbound) => outbound['server'])
            .whereType<String>()
            .where((server) => server.trim().isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    if (servers.isEmpty) return null;
    return sha256.convert(utf8.encode(servers.join('\n'))).toString().substring(0, 16);
  } catch (_) {
    return null;
  }
}

/// Whether the primary hub has moved since we failed away from it.
///
/// The operator rotates a hub's address when it is blocked, so a changed
/// address is the block being answered — and the fastest signal the client gets
/// that the primary is worth retrying.
///
/// **The tier check is what makes the address change mean anything.** Quota
/// tiering moves a subscriber's ORDINARY response onto the standby hub when
/// their allowance runs out, which changes the same address for a reason that
/// has nothing to do with reachability. Without this guard, a subscriber who is
/// on a reachability failover and then exhausts their allowance would be read
/// as "the block was answered", returned to a primary hub that is still
/// blocked, and — because the return path probes and reports — would emit a
/// false `recovered`, corrupting the only signal the middleware has for a
/// lifted block. Each such flip also spends one of [hubFlapCap].
///
/// Requires both digests: absent either way is no opinion, never "changed". A
/// tier that changed is likewise no opinion — the address moved for our own
/// reasons, and the next observation at a stable tier will answer the question
/// properly.
bool primaryHubMoved({
  required String? storedDigest,
  required String? currentDigest,
  required HubTier storedTier,
  required HubTier currentTier,
}) {
  if (storedDigest == null || currentDigest == null) return false;
  if (storedTier != currentTier) return false;
  return storedDigest != currentDigest;
}
