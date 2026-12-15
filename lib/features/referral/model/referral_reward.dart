import 'dart:convert';

import 'package:meta/meta.dart';

/// One reward from `GET /api/public/account/referral` (referral handover
/// §8.2). Only what the claim screen needs: never who earned it, and no
/// dates. A friend's identity is never shown.
@immutable
class ReferralReward {
  const ReferralReward({
    required this.id,
    required this.days,
    required this.status,
    required this.appleClaimable,
    this.delivery,
  });

  final int id;
  final int days;

  /// `pending`, `banked`, `offered`, `granted`, or anything the backend adds.
  final String status;

  /// `apple_promo` once a claim has been made for it, or null.
  final String? delivery;

  final bool appleClaimable;

  /// Tolerant: a reward that cannot be read is left out, never an exception.
  static ReferralReward? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final days = json['days'];
    final status = json['status'];
    if (id is! int || status is! String) return null;
    final delivery = json['delivery'];
    return ReferralReward(
      id: id,
      days: days is int && days > 0 ? days : 30,
      status: status,
      delivery: delivery is String ? delivery : null,
      appleClaimable: json['apple_claimable'] == true,
    );
  }

  /// The `rewards` list of the referral response; nothing else in it is read.
  static List<ReferralReward> listFrom(Map<String, dynamic> response) {
    final raw = response['rewards'];
    if (raw is! List) return const [];
    return raw.map(fromJson).whereType<ReferralReward>().toList();
  }
}

/// What the claim screen shows for a reward (§8.5).
enum RewardStage {
  /// `pending` or `banked`, claimable: "Ready to claim" and Claim.
  ready,

  /// `offered`, claimable: claimed, purchase not finished. "Finish claiming"
  /// and Claim (claiming again re-signs).
  finish,

  /// `granted`: Apple has queued it. "Applies at your next renewal".
  granted,

  /// A Google Play reward: not relevant on iOS, not shown.
  hidden,

  /// Anything else: "Processing", no action.
  processing,
}

RewardStage stageOf(ReferralReward reward) => switch ((reward.status, reward.appleClaimable)) {
  ('pending' || 'banked', true) => RewardStage.ready,
  ('pending' || 'banked', false) => RewardStage.hidden,
  ('offered', true) => RewardStage.finish,
  ('granted', _) => RewardStage.granted,
  _ => RewardStage.processing,
};

/// Whether [reward] may show Claim now (§8.4): claimable, and no OTHER reward
/// already has a free month in flight with Apple (`apple_promo`, offered or
/// granted). One at a time; the next after it is used.
bool canClaim(ReferralReward reward, List<ReferralReward> all) {
  final stage = stageOf(reward);
  if (stage != RewardStage.ready && stage != RewardStage.finish) return false;
  return !all.any(
    (other) =>
        other.id != reward.id &&
        other.delivery == 'apple_promo' &&
        (other.status == 'offered' || other.status == 'granted'),
  );
}

/// The offer `POST …/rewards/{id}/claim` returns (§8.2, step 4), checked
/// before StoreKit sees it. Held in memory for one purchase and never logged:
/// the nonce is single use, and `toString` prints nothing from it.
@immutable
class SignedOffer {
  const SignedOffer({
    required this.rewardId,
    required this.productId,
    required this.offerId,
    required this.keyId,
    required this.nonce,
    required this.signature,
    required this.timestampMs,
    required this.appAccountToken,
  });

  final int rewardId;
  final String productId;
  final String offerId;
  final String keyId;
  final String nonce;
  final String signature;
  final int timestampMs;
  final String appAccountToken;

  /// Either case: the backend sends lowercase (§8.2), and StoreKit's UUID
  /// parser takes both, so refusing uppercase would only fail a good claim.
  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', caseSensitive: false);

  /// Null when anything StoreKit needs is missing or malformed: the signature
  /// must be base64, the nonce and account token UUIDs, the timestamp in
  /// milliseconds. Fields are used exactly as received.
  static SignedOffer? fromJson(Map<String, dynamic> json) {
    final rewardId = json['reward_id'];
    final productId = json['product_id'];
    final offerId = json['offer_id'];
    final keyId = json['key_id'];
    final nonce = json['nonce'];
    final signature = json['signature'];
    final timestamp = json['timestamp'];
    final token = json['app_account_token'];
    if (rewardId is! int ||
        productId is! String ||
        productId.isEmpty ||
        offerId is! String ||
        offerId.isEmpty ||
        keyId is! String ||
        keyId.isEmpty ||
        nonce is! String ||
        !_uuid.hasMatch(nonce) ||
        signature is! String ||
        signature.isEmpty ||
        timestamp is! int ||
        timestamp <= 0 ||
        token is! String ||
        !_uuid.hasMatch(token)) {
      return null;
    }
    try {
      base64.decode(signature);
    } on FormatException {
      return null;
    }
    return SignedOffer(
      rewardId: rewardId,
      productId: productId,
      offerId: offerId,
      keyId: keyId,
      nonce: nonce,
      signature: signature,
      timestampMs: timestamp,
      appAccountToken: token,
    );
  }

  @override
  String toString() => 'SignedOffer(reward $rewardId)';
}
