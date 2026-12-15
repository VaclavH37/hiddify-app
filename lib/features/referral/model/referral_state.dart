import 'package:hiddify/features/referral/model/referral_pair.dart';
import 'package:meta/meta.dart';

/// What one persisted subscription config said about the invite code: the
/// profile it was written for, the account the middleware named
/// (`subscription-account-id`, when sent) and the pair, or null for none.
///
/// Only a config produces one. An account verdict (4010–4012), the covert 404,
/// a timeout, an offline poll and the standby precache produce nothing, so
/// they neither show nor hide the code (C4).
typedef ReferralObservation = ({String profileId, String? accountId, ReferralPair? pair});

/// What a config response's headers say, before the profile is known: the
/// account the middleware named and the pair, if any.
typedef ReferralSeen = ({String? accountId, ReferralPair? pair});

/// Where the profile repository reports each persisted config's
/// [ReferralObservation]. A function rather than the notifier itself: the
/// notifier follows the active profile, which comes from the repository, so
/// holding it at construction would be a dependency cycle.
typedef ReferralSink = Future<void> Function(ReferralObservation seen);

/// Reads [ReferralSeen] from a config response's headers. The response's own
/// headers only, never anything parsed out of the body.
ReferralSeen referralSeenIn(Map<String, dynamic> headers) {
  final rawAccount = headers['subscription-account-id'];
  final account = rawAccount is String ? rawAccount.trim().toLowerCase() : '';
  return (accountId: account.isEmpty ? null : account, pair: referralPairFromHeaders(headers));
}

/// Configs in a row without the pair before the invite screen is hidden (C3).
///
/// One miss is normal: the first fetch after a subscriber qualifies (the code
/// is created then and sent on the next), a slow backend, a backup middleware
/// that has not been updated yet.
const referralMissesToHide = 2;

/// The last invite code the middleware sent for a profile, kept so it can be
/// shown offline (C5), with the number of configs since that came without it.
@immutable
class ReferralState {
  const ReferralState({required this.profileId, required this.pair, this.accountId, this.misses = 0});

  final String profileId;
  final String? accountId;
  final ReferralPair pair;
  final int misses;

  Map<String, Object?> toJson() => {
    'profileId': profileId,
    if (accountId != null) 'accountId': accountId,
    'code': pair.code,
    'link': pair.link,
    'misses': misses,
  };

  /// Tolerant: anything unreadable is no state, never an exception, and a
  /// stored pair is checked again as if it had just arrived.
  static ReferralState? fromJson(Object? json) {
    if (json is! Map) return null;
    final profileId = json['profileId'];
    final misses = json['misses'];
    if (profileId is! String || profileId.isEmpty) return null;
    final pair = referralPairFromHeaders({
      ReferralPair.codeHeader: json['code'],
      ReferralPair.linkHeader: json['link'],
    });
    if (pair == null) return null;
    final accountId = json['accountId'];
    return ReferralState(
      profileId: profileId,
      accountId: accountId is String && accountId.isNotEmpty ? accountId : null,
      pair: pair,
      misses: misses is int && misses >= 0 && misses < referralMissesToHide ? misses : 0,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ReferralState &&
      other.profileId == profileId &&
      other.accountId == accountId &&
      other.pair == pair &&
      other.misses == misses;

  @override
  int get hashCode => Object.hash(profileId, accountId, pair, misses);

  @override
  String toString() => 'ReferralState(misses: $misses)';
}

/// The state after one more config.
///
/// - A different profile, or a different account on the same profile, starts
///   from nothing: a code is never shown for someone else's account.
/// - A pair stores the code, takes the link as received (C6: the link can
///   change, the code cannot) and clears the misses.
/// - No pair is one more miss; the [referralMissesToHide]th in a row hides it.
ReferralState? nextReferralState(ReferralState? stored, ReferralObservation seen) {
  var current = stored;
  if (current != null) {
    final otherProfile = current.profileId != seen.profileId;
    final otherAccount = current.accountId != null && seen.accountId != null && current.accountId != seen.accountId;
    if (otherProfile || otherAccount) current = null;
  }
  if (seen.pair case final pair?) {
    return ReferralState(profileId: seen.profileId, accountId: seen.accountId ?? current?.accountId, pair: pair);
  }
  if (current == null) return null;
  final misses = current.misses + 1;
  if (misses >= referralMissesToHide) return null;
  return ReferralState(profileId: current.profileId, accountId: current.accountId, pair: current.pair, misses: misses);
}
