import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/auth/account/notifier/account_state_notifier.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/referral/data/referral_store.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';
import 'package:hiddify/features/referral/model/referral_state.dart';
import 'package:hiddify/utils/custom_loggers.dart';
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

/// The code the invite screen and its Settings row show, or null for none.
///
/// Hidden while an account verdict is on file. An expired or unavailable
/// account cannot share, and the middleware sends no pair on a verdict, so the
/// stored one would otherwise stay up for as long as the account stays
/// lapsed. Display only: the stored state and its misses are left alone, so
/// the code is back on the first config after a renewal.
@riverpod
ReferralPair? visibleReferral(Ref ref) {
  if (ref.watch(accountStateNotifierProvider.select((account) => account.blocksConnect))) return null;
  return ref.watch(referralNotifierProvider)?.pair;
}
