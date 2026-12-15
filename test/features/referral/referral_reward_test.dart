import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/auth/login/model/auth_api_exception.dart';
import 'package:hiddify/features/referral/data/referral_api.dart';
import 'package:hiddify/features/referral/model/referral_reward.dart';

/// Rewards, what each shows (§8.5), one at a time (§8.4), the signed offer
/// (§8.2) and the claim errors (§8.3).
void main() {
  ReferralReward reward(int id, String status, {bool claimable = true, String? delivery}) =>
      ReferralReward(id: id, days: 30, status: status, appleClaimable: claimable, delivery: delivery);

  group('the rewards list', () {
    test('reads only `rewards`, and skips what it cannot read', () {
      final rewards = ReferralReward.listFrom({
        'referred': true,
        'invites': 4,
        'rewards': [
          {'id': 41, 'days': 30, 'status': 'banked', 'delivery': null, 'apple_claimable': true},
          {'id': 'x', 'status': 'banked'},
          'nonsense',
          {'id': 42, 'status': 'granted', 'delivery': 'apple_promo', 'apple_claimable': false},
        ],
      });
      expect(rewards.map((r) => r.id), [41, 42]);
      expect(rewards.first.appleClaimable, isTrue);
      expect(rewards.last.delivery, 'apple_promo');
    });

    test('no list is an empty list', () {
      expect(ReferralReward.listFrom(const {}), isEmpty);
    });
  });

  group('stage (§8.5)', () {
    final table = {
      reward(1, 'pending'): RewardStage.ready,
      reward(2, 'banked'): RewardStage.ready,
      reward(3, 'offered'): RewardStage.finish,
      reward(4, 'granted', claimable: false): RewardStage.granted,
      reward(5, 'banked', claimable: false): RewardStage.hidden,
      reward(6, 'pending', claimable: false): RewardStage.hidden,
      reward(7, 'delivered', claimable: false): RewardStage.processing,
      reward(8, 'withdrawn'): RewardStage.processing,
    };
    for (final MapEntry(key: r, value: stage) in table.entries) {
      test('${r.status}${r.appleClaimable ? ', claimable' : ''} → ${stage.name}', () => expect(stageOf(r), stage));
    }
  });

  group('one free month in flight (§8.4)', () {
    test('a claimable reward can be claimed when nothing else is in flight', () {
      final ready = reward(1, 'banked');
      expect(canClaim(ready, [ready, reward(2, 'banked')]), isTrue);
    });

    test('another offered or granted apple_promo reward blocks it', () {
      final ready = reward(1, 'banked');
      expect(canClaim(ready, [ready, reward(2, 'offered', delivery: 'apple_promo')]), isFalse);
      expect(canClaim(ready, [ready, reward(3, 'granted', claimable: false, delivery: 'apple_promo')]), isFalse);
    });

    test('its own offer does not block it: finish claiming', () {
      final offered = reward(1, 'offered', delivery: 'apple_promo');
      expect(canClaim(offered, [offered]), isTrue);
    });

    test('nothing that is not ready or offered can be claimed', () {
      final granted = reward(1, 'granted', claimable: false);
      expect(canClaim(granted, [granted]), isFalse);
      final google = reward(2, 'banked', claimable: false);
      expect(canClaim(google, [google]), isFalse);
    });
  });

  group('the signed offer', () {
    Map<String, dynamic> offer([Map<String, dynamic> change = const {}]) => {
      'reward_id': 41,
      'days': 30,
      'product_id': 'rayn_premium_monthly',
      'offer_id': 'referral_free_month_monthly',
      'key_id': 'ABCDE12345',
      'nonce': 'f81d4fae-7dec-11d0-a765-00a0c91e6bf6',
      'timestamp': 1797067800123,
      'signature': 'MEUCIQDabc+/defA',
      'app_account_token': '3f9a12c1-0000-4000-8000-000000000004',
      'expires_at': '2026-12-16T10:30:00Z',
      ...change,
    };

    test('is taken exactly as received', () {
      final parsed = SignedOffer.fromJson(offer())!;
      expect(parsed.rewardId, 41);
      expect(parsed.productId, 'rayn_premium_monthly');
      expect(parsed.offerId, 'referral_free_month_monthly');
      expect(parsed.keyId, 'ABCDE12345');
      expect(parsed.nonce, 'f81d4fae-7dec-11d0-a765-00a0c91e6bf6');
      expect(parsed.timestampMs, 1797067800123);
      expect(parsed.signature, 'MEUCIQDabc+/defA');
      expect(parsed.appAccountToken, '3f9a12c1-0000-4000-8000-000000000004');
    });

    test('anything StoreKit cannot use is refused', () {
      for (final change in <Map<String, dynamic>>[
        {'offer_id': ''},
        {'offer_id': null},
        {'key_id': null},
        {'product_id': ''},
        {'nonce': 'not-a-uuid'},
        {'app_account_token': 'user-41'},
        {'signature': 'not base64 at all!'},
        {'signature': ''},
        {'timestamp': '1797067800123'},
        {'timestamp': 0},
        {'reward_id': '41'},
      ]) {
        expect(SignedOffer.fromJson(offer(change)), isNull, reason: '$change');
      }
    });

    test('printing it shows nothing that could be replayed', () {
      final printed = '${SignedOffer.fromJson(offer())}';
      expect(printed, isNot(contains('f81d4fae')));
      expect(printed, isNot(contains('MEUC')));
    });
  });

  group('claim errors (§8.3)', () {
    final table = <(int, String?), ClaimProblem>{
      (404, 'REWARD_NOT_FOUND'): ClaimProblem.refreshList,
      (409, 'REWARD_NOT_CLAIMABLE'): ClaimProblem.refreshList,
      (409, 'REWARD_IN_FLIGHT'): ClaimProblem.inFlight,
      (409, 'NOT_APP_STORE_SUBSCRIBER'): ClaimProblem.notAppStoreSubscriber,
      (400, 'PRODUCT_NOT_OFFERED'): ClaimProblem.productNotOffered,
      (503, 'APPLE_REWARDS_UNAVAILABLE'): ClaimProblem.unavailable,
      (502, null): ClaimProblem.unavailable,
      (429, null): ClaimProblem.tooManyAttempts,
      (401, 'REAUTH_REQUIRED'): ClaimProblem.needsSignIn,
      (400, null): ClaimProblem.failed,
    };
    for (final MapEntry(key: (status, code), value: problem) in table.entries) {
      test('$status ${code ?? ''} → ${problem.name}', () {
        expect(claimProblemFor(AuthApiException(status: status, code: code, message: 'x')), problem);
      });
    }

    test('an unreachable host is unreachable (13.3)', () {
      expect(claimProblemFor(AuthApiException.unreachable('no route')), ClaimProblem.unreachable);
    });
  });
}
