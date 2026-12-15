import 'package:hiddify/features/auth/login/data/auth_api_client.dart';
import 'package:hiddify/features/auth/login/data/session_token_store.dart';
import 'package:hiddify/features/auth/login/model/auth_api_exception.dart';
import 'package:hiddify/features/referral/model/referral_reward.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'referral_api.g.dart';

@Riverpod(keepAlive: true)
ReferralApi referralApi(Ref ref) =>
    ReferralApi(client: ref.watch(authApiClientProvider), sessions: ref.watch(sessionTokenStoreProvider));

/// What entering a friend's code after signing up came to
/// (referral handover §6.2). Branches on the status and the machine `code`,
/// never on the message.
enum AttachOutcome {
  /// 200: the friend is rewarded once this account subscribes.
  applied,

  /// 400 `INVALID_REFERRAL_CODE`.
  invalidCode,

  /// 400 `OWN_REFERRAL_CODE`.
  ownCode,

  /// 409 `REFERRAL_NOT_ELIGIBLE`. The backend never says why, on purpose.
  notEligible,

  /// 429: ten attempts an hour.
  tooManyAttempts,

  /// 404: the programme is switched off. The option is hidden.
  programmeOff,

  /// No session, or it lapsed (401).
  needsSignIn,

  /// The account host could not be reached.
  unreachable,

  /// Anything else.
  failed,
}

/// Why the claim screen cannot go on (referral handover §8.3).
enum ClaimProblem {
  /// No session, or it lapsed (401, including REAUTH_REQUIRED).
  needsSignIn,

  /// The account host could not be reached (handover 13.3).
  unreachable,

  /// The reward moved on (404 REWARD_NOT_FOUND, 409 REWARD_NOT_CLAIMABLE):
  /// load the list again.
  refreshList,

  /// 409 REWARD_IN_FLIGHT: another free month is claimed and not used yet.
  inFlight,

  /// 409 NOT_APP_STORE_SUBSCRIBER, or no App Store subscription on this
  /// Apple ID to claim for.
  notAppStoreSubscriber,

  /// 400 PRODUCT_NOT_OFFERED: a store set-up gap for that product.
  productNotOffered,

  /// 503 APPLE_REWARDS_UNAVAILABLE, or another 5xx.
  unavailable,

  /// 429: ten claims an hour.
  tooManyAttempts,

  /// A 200 whose offer StoreKit could not use, or anything else.
  failed,
}

/// `GET /api/public/account/referral`: the rewards, or why not.
typedef RewardsAnswer = ({List<ReferralReward>? rewards, ClaimProblem? problem});

/// `POST …/rewards/{id}/claim`: the signed offer, or why not.
typedef ClaimAnswer = ({SignedOffer? offer, ClaimProblem? problem});

/// The signed-in referral calls on the account API (`api.raynlabs.io`),
/// DIRECT like every other account call.
///
/// The codes a user types are sent as typed (trimmed) and never logged: the
/// backend accepts any case, with or without `RAYN-`, with spaces or dashes,
/// and there is deliberately nothing here that could tell whether a code
/// exists.
class ReferralApi with InfraLogger {
  ReferralApi({required AuthApiClient client, required SessionTokenStore sessions})
    : _client = client,
      _sessions = sessions;

  final AuthApiClient _client;
  final SessionTokenStore _sessions;

  /// The longest code the backend accepts.
  static const maxCodeLength = 32;

  /// `POST /api/public/account/referral/attach`: a friend's code for an
  /// account that signed up without one.
  Future<AttachOutcome> attach(String code) async {
    final bearer = await _sessions.read();
    if (bearer == null || bearer.isEmpty) return AttachOutcome.needsSignIn;
    try {
      await _client.post('/api/public/account/referral/attach', {'code': code.trim()}, bearer: bearer);
      return AttachOutcome.applied;
    } on AuthApiException catch (e) {
      final outcome = attachOutcomeFor(e);
      loggy.info("invite code entry answered ${e.status} (${outcome.name})");
      return outcome;
    }
  }

  /// The rewards to show on the claim screen; only `rewards` is read. A 404
  /// means the programme is off, which reads the same as none.
  Future<RewardsAnswer> rewards() async {
    final bearer = await _sessions.read();
    if (bearer == null || bearer.isEmpty) return (rewards: null, problem: ClaimProblem.needsSignIn);
    try {
      final response = await _client.get('/api/public/account/referral', bearer: bearer);
      return (rewards: ReferralReward.listFrom(response), problem: null);
    } on AuthApiException catch (e) {
      if (e.status == 404 && !e.isUnreachable) return (rewards: const <ReferralReward>[], problem: null);
      final problem = claimProblemFor(e);
      loggy.info("referral rewards answered ${e.status} (${problem.name})");
      return (rewards: null, problem: problem);
    }
  }

  /// Claims [rewardId] for [productId] and returns the signed offer, checked.
  /// The offer is never logged; the reward id is, because that and the time
  /// are what the backend asks for when StoreKit refuses one.
  Future<ClaimAnswer> claim({required int rewardId, required String productId}) async {
    final bearer = await _sessions.read();
    if (bearer == null || bearer.isEmpty) return (offer: null, problem: ClaimProblem.needsSignIn);
    try {
      final response = await _client.post('/api/public/account/referral/rewards/$rewardId/claim', {
        'product_id': productId,
      }, bearer: bearer);
      final offer = SignedOffer.fromJson(response);
      if (offer == null) {
        loggy.warning("claim for reward $rewardId answered with an offer StoreKit could not use");
        return (offer: null, problem: ClaimProblem.failed);
      }
      return (offer: offer, problem: null);
    } on AuthApiException catch (e) {
      final problem = claimProblemFor(e);
      loggy.info("claim for reward $rewardId answered ${e.status} (${problem.name})");
      if (problem == ClaimProblem.productNotOffered) {
        loggy.warning("the backend offers no referral free month for product $productId");
      }
      return (offer: null, problem: problem);
    }
  }
}

/// §8.3's table.
ClaimProblem claimProblemFor(AuthApiException e) {
  if (e.isUnreachable) return ClaimProblem.unreachable;
  return switch ((e.status, e.code)) {
    (401, _) => ClaimProblem.needsSignIn,
    (404, _) => ClaimProblem.refreshList,
    (409, 'REWARD_NOT_CLAIMABLE') => ClaimProblem.refreshList,
    (409, 'REWARD_IN_FLIGHT') => ClaimProblem.inFlight,
    (409, 'NOT_APP_STORE_SUBSCRIBER') => ClaimProblem.notAppStoreSubscriber,
    (400, 'PRODUCT_NOT_OFFERED') => ClaimProblem.productNotOffered,
    (429, _) => ClaimProblem.tooManyAttempts,
    (final status, _) when status >= 500 => ClaimProblem.unavailable,
    _ => ClaimProblem.failed,
  };
}

/// §6.2's table.
AttachOutcome attachOutcomeFor(AuthApiException e) {
  if (e.isUnreachable) return AttachOutcome.unreachable;
  return switch ((e.status, e.code)) {
    (400, 'INVALID_REFERRAL_CODE') => AttachOutcome.invalidCode,
    (400, 'OWN_REFERRAL_CODE') => AttachOutcome.ownCode,
    (409, 'REFERRAL_NOT_ELIGIBLE') => AttachOutcome.notEligible,
    (429, _) => AttachOutcome.tooManyAttempts,
    (404, _) => AttachOutcome.programmeOff,
    (401, _) => AttachOutcome.needsSignIn,
    _ => AttachOutcome.failed,
  };
}
