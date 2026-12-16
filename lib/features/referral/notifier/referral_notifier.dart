import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/auth/account/notifier/account_state_notifier.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/referral/data/referral_store.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';
import 'package:hiddify/features/referral/model/referral_state.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'referral_notifier.g.dart';

@Riverpod(keepAlive: true)
ReferralStore referralStore(Ref ref) => ReferralStore(ref.watch(sharedPreferencesProvider).requireValue);

/// The invite code for the active profile, kept across configs by the rules in
/// [nextReferralState].
///
/// Fed by the profile repository after each config it persists, through
/// [observeConfig], and by nothing else. Follows the active profile: another
/// profile, or none (logout), shows nothing, because the stored code belongs to
/// the profile it was received for.
@Riverpod(keepAlive: true)
class ReferralNotifier extends _$ReferralNotifier with AppLogger {
  ReferralStore get _store => ref.read(referralStoreProvider);

  @override
  ReferralState? build() {
    ref.listen(activeProfileProvider, (_, next) {
      // Only a settled value means anything; a loading stream is not a logout.
      if (next is! AsyncData<ProfileEntity?>) return;
      final stored = _stateFor(next.value);
      if (stored != state) state = stored;
    });
    return _stateFor(ref.read(activeProfileProvider).valueOrNull);
  }

  ReferralState? _stateFor(ProfileEntity? profile) => profile == null ? null : _store.readFor(profile.id);

  /// One config was persisted. Its pair, or its lack of one, moves the state on.
  Future<void> observeConfig(ReferralObservation seen) async {
    final store = _store;
    final activeId = ref.read(activeProfileProvider).valueOrNull?.id;
    final previous = store.read();
    final next = nextReferralState(previous, seen);
    if (next == previous) return;
    final wasShown = previous != null && previous.profileId == seen.profileId;
    if (wasShown != (next != null)) {
      // Presence only: never the code or the link (C10).
      loggy.info(next != null ? "invite code available" : "invite code no longer sent; hiding it");
    }
    await store.write(next);
    // Before the first import lands, the active profile is not this one yet;
    // the listener above reads the store when it is.
    if (activeId == seen.profileId) state = next;
  }

  /// Forgets the code: logout and account deletion.
  Future<void> clear() async {
    await _store.clear();
    state = null;
  }
}

/// Whether this is the App Store build. There, free months are claimed in the
/// app (referral handover §8) and the website's account page is never named
/// (guideline 3.1.1). A provider so tests can say "iOS".
@Riverpod(keepAlive: true)
bool appStoreBuild(Ref ref) => PlatformUtils.isIOS;

/// The code the invite screen offers to share, or null for none.
///
/// Null while an account verdict is on file. An expired or unavailable
/// account cannot share, and the middleware sends no pair on a verdict, so the
/// stored one would otherwise stay up for as long as the account stays
/// lapsed. Display only: the stored state and its misses are left alone, so
/// the code is back on the first config after a renewal.
@riverpod
ReferralPair? visibleReferral(Ref ref) {
  if (ref.watch(accountStateNotifierProvider.select((account) => account.blocksConnect))) return null;
  return ref.watch(referralNotifierProvider)?.pair;
}

/// Whether Settings → Account shows "Invite friends", and whether the invite
/// screen may stay open.
///
/// Only for an account with an invite code on file: someone who never had
/// one can have invited nobody, so has neither a code to share nor a free
/// month to claim. On the App Store build also while a verdict blocks the
/// account: the screen is where free months are claimed, and a referrer whose
/// plan lapsed may still have one (handover §8.1). The stored code survives
/// a lapse, because verdicts are not misses (C4). Elsewhere a lapsed account
/// has nothing to do there: Play rewards need no claim.
///
/// This replaces the always-visible "Claim a free month" row (owner,
/// 2026-12-16). The renewal screen keeps a link to the claim for a lapsed
/// referrer the app holds no code for (after a sign-out or a reinstall).
@riverpod
bool inviteEntry(Ref ref) {
  if (ref.watch(referralNotifierProvider) == null) return false;
  if (ref.watch(appStoreBuildProvider)) return true;
  return !ref.watch(accountStateNotifierProvider.select((account) => account.blocksConnect));
}
