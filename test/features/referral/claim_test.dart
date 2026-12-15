import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/auth/login/data/auth_api_client.dart';
import 'package:hiddify/features/auth/login/data/session_token_store.dart';
import 'package:hiddify/features/auth/payment/data/iap_service.dart';
import 'package:hiddify/features/auth/payment/data/rayn_billing.g.dart';
import 'package:hiddify/features/referral/data/referral_api.dart';
import 'package:hiddify/features/referral/model/referral_reward.dart';
import 'package:hiddify/features/referral/notifier/claim_notifier.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Claiming a free month on iOS (referral handover §8.2): the purchase is
/// bound to the signed-in account or not made at all, and the claim screen
/// follows the purchase to its end.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const account = '3f9a12c1-0000-4000-8000-000000000004';
  SignedOffer offerFor(String token) => SignedOffer.fromJson({
    'reward_id': 41,
    'product_id': 'rayn_premium_monthly',
    'offer_id': 'referral_free_month_monthly',
    'key_id': 'ABCDE12345',
    'nonce': 'f81d4fae-7dec-11d0-a765-00a0c91e6bf6',
    'timestamp': 1797067800123,
    'signature': 'MEUCIQDabc+/defA',
    'app_account_token': token,
  })!;

  group('IapService.claimPurchase', () {
    late _Billing billing;

    IapService service({String? userId = account, IapStore store = IapStore.appStore}) {
      billing = _Billing();
      final container = ProviderContainer(
        overrides: [
          sessionTokenStoreProvider.overrideWithValue(_Store('tok', userId)),
          iapServiceProvider.overrideWith((ref) => IapService(ref, store: store, billing: billing, supported: true)),
        ],
      );
      addTearDown(container.dispose);
      return container.read(iapServiceProvider);
    }

    test("the signed-in account's offer goes to StoreKit exactly as received", () async {
      expect(await service().claimPurchase(offerFor(account)), ClaimLaunch.opened);
      final sent = billing.promotional.single;
      expect(sent.productId, 'rayn_premium_monthly');
      expect(sent.offerId, 'referral_free_month_monthly');
      expect(sent.keyId, 'ABCDE12345');
      expect(sent.nonce, 'f81d4fae-7dec-11d0-a765-00a0c91e6bf6');
      expect(sent.signature, 'MEUCIQDabc+/defA');
      expect(sent.timestampMs, 1797067800123);
      expect(sent.appAccountToken, account);
    });

    test('the account id is compared without regard to case', () async {
      expect(await service(userId: account.toUpperCase()).claimPurchase(offerFor(account)), ClaimLaunch.opened);
    });

    test("another account's offer is refused before StoreKit sees it", () async {
      final iap = service();
      expect(await iap.claimPurchase(offerFor('00000000-0000-4000-8000-000000000001')), ClaimLaunch.accountMismatch);
      expect(billing.promotional, isEmpty);
    });

    test('no stored account id: refused', () async {
      final iap = service(userId: null);
      expect(await iap.claimPurchase(offerFor(account)), ClaimLaunch.accountMismatch);
      expect(billing.promotional, isEmpty);
    });

    test('not an App Store build: nothing to claim with', () async {
      final iap = service(store: IapStore.googlePlay);
      expect(await iap.claimPurchase(offerFor(account)), ClaimLaunch.unsupported);
      expect(await iap.currentSubscription(), isNull);
    });
  });

  group('the claim screen', () {
    const ready = ReferralReward(id: 41, days: 30, status: 'banked', appleClaimable: true);

    Future<(ProviderContainer, _Api, _Iap)> start({
      RewardsAnswer? rewards,
      ClaimAnswer? claim,
      RaynSubscriptionStatus? subscription,
      ClaimLaunch launch = ClaimLaunch.opened,
    }) async {
      final api = _Api(
        rewardsAnswer: rewards ?? (rewards: [ready], problem: null),
        claimAnswer: claim ?? (offer: offerFor(account), problem: null),
      );
      late _Iap iap;
      final container = ProviderContainer(
        overrides: [
          referralApiProvider.overrideWithValue(api),
          iapServiceProvider.overrideWith(
            (ref) => iap = _Iap(
              ref,
              subscription ?? RaynSubscriptionStatus(productId: 'rayn_premium_quarter', active: true),
              launch,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(claimNotifierProvider, (_, _) {});
      container.read(iapServiceProvider);
      await pumpEventQueue();
      return (container, api, iap);
    }

    test('loads the rewards', () async {
      final (container, _, _) = await start();
      final state = container.read(claimNotifierProvider);
      expect(state.phase, ClaimPhase.list);
      expect(state.rewards.single.id, 41);
    });

    test('no session: sign in first', () async {
      final (container, _, _) = await start(rewards: (rewards: null, problem: ClaimProblem.needsSignIn));
      expect(container.read(claimNotifierProvider).phase, ClaimPhase.signIn);
    });

    test('claims for the product this Apple ID subscribes to, then buys', () async {
      final (container, api, iap) = await start();
      await container.read(claimNotifierProvider.notifier).claim(ready);
      expect(api.claims.single, (41, 'rayn_premium_quarter'));
      expect(iap.launched.single.rewardId, 41);
      expect(container.read(claimNotifierProvider).busyRewardId, 41);
    });

    test('an active subscriber: the month applies at the next renewal', () async {
      final (container, _, iap) = await start();
      await container.read(claimNotifierProvider.notifier).claim(ready);
      iap.emit(IapPurchaseOutcome.activating);
      iap.emit(IapPurchaseOutcome.imported);
      await pumpEventQueue();
      final state = container.read(claimNotifierProvider);
      expect(state.phase, ClaimPhase.done);
      expect(state.activeNow, isFalse);
    });

    test('a lapsed subscriber: the month is active now', () async {
      final (container, _, iap) = await start(
        subscription: RaynSubscriptionStatus(productId: 'rayn_premium_monthly', active: false),
      );
      await container.read(claimNotifierProvider.notifier).claim(ready);
      iap.emit(IapPurchaseOutcome.imported);
      await pumpEventQueue();
      expect(container.read(claimNotifierProvider).activeNow, isTrue);
    });

    test("cancelling Apple's sheet goes back to the list, quietly", () async {
      final (container, _, iap) = await start();
      await container.read(claimNotifierProvider.notifier).claim(ready);
      iap.emit(IapPurchaseOutcome.canceled);
      await pumpEventQueue();
      final state = container.read(claimNotifierProvider);
      expect(state.phase, ClaimPhase.list);
      expect(state.busyRewardId, isNull);
      expect(state.message, isNull);
    });

    test('no App Store subscription on this Apple ID: nothing is claimed', () async {
      final (container, api, _) = await start(subscription: RaynSubscriptionStatus(active: false));
      await container.read(claimNotifierProvider.notifier).claim(ready);
      expect(api.claims, isEmpty);
      expect(container.read(claimNotifierProvider).message, ClaimMessage.notAppStoreSubscriber);
    });

    test('a free month already in flight says so', () async {
      final (container, _, iap) = await start(claim: (offer: null, problem: ClaimProblem.inFlight));
      await container.read(claimNotifierProvider.notifier).claim(ready);
      expect(container.read(claimNotifierProvider).message, ClaimMessage.inFlight);
      expect(iap.launched, isEmpty);
    });

    test('a reward that moved on reloads the list', () async {
      final (container, api, _) = await start(claim: (offer: null, problem: ClaimProblem.refreshList));
      await container.read(claimNotifierProvider.notifier).claim(ready);
      expect(api.rewardLoads, 2);
    });

    test('an offer for another account is never bought', () async {
      final (container, _, _) = await start(launch: ClaimLaunch.accountMismatch);
      await container.read(claimNotifierProvider.notifier).claim(ready);
      expect(container.read(claimNotifierProvider).message, ClaimMessage.accountMismatch);
    });
  });
}

class _Billing implements RaynBilling {
  final List<RaynPromotionalOffer> promotional = [];

  @override
  // ignore: non_constant_identifier_names
  final BinaryMessenger? pigeonVar_binaryMessenger = null;

  @override
  // ignore: non_constant_identifier_names
  final String pigeonVar_messageChannelSuffix = '';

  @override
  Future<LaunchResult> launchPromotionalPurchase(RaynPromotionalOffer offer) async {
    promotional.add(offer);
    return LaunchResult(responseCode: 0);
  }

  @override
  Future<RaynSubscriptionStatus> currentSubscription(String productId) async => RaynSubscriptionStatus(active: false);

  @override
  Future<void> finishSubscription(String originalId) async {}

  @override
  Future<BillingConnState> connect() async => BillingConnState.connected;

  @override
  Future<List<RaynOffer>> queryOffers(String productId) async => const [];

  @override
  Future<LaunchResult> launchPurchase(String offerToken, String obfuscatedAccountId) async =>
      LaunchResult(responseCode: 0);

  @override
  Future<List<RaynPurchase>> queryActivePurchases(bool includeSettled) async => const [];

  @override
  Future<void> endConnection() async {}
}

class _Store extends SessionTokenStore {
  _Store(this._token, this._userId) : super(const FlutterSecureStorage());

  final String? _token;
  final String? _userId;

  @override
  Future<String?> read() async => _token;

  @override
  Future<String?> readUserId() async => _userId;
}

class _Api extends ReferralApi {
  _Api({required this.rewardsAnswer, required this.claimAnswer})
    : super(
        client: AuthApiClient(baseUrl: 'https://test.invalid', userAgent: 'test'),
        sessions: _Store('tok', null),
      );

  final RewardsAnswer rewardsAnswer;
  final ClaimAnswer claimAnswer;
  int rewardLoads = 0;
  final List<(int, String)> claims = [];

  @override
  Future<RewardsAnswer> rewards() async {
    rewardLoads++;
    return rewardsAnswer;
  }

  @override
  Future<ClaimAnswer> claim({required int rewardId, required String productId}) async {
    claims.add((rewardId, productId));
    return claimAnswer;
  }
}

class _Iap extends IapService {
  _Iap(super.ref, this.subscription, this.launch) : super(supported: false);

  final RaynSubscriptionStatus subscription;
  final ClaimLaunch launch;
  final List<SignedOffer> launched = [];
  final _events = StreamController<IapPurchaseOutcome>.broadcast();

  void emit(IapPurchaseOutcome outcome) => _events.add(outcome);

  @override
  Stream<IapPurchaseOutcome> get outcomes => _events.stream;

  @override
  Future<RaynSubscriptionStatus?> currentSubscription() async => subscription;

  @override
  Future<ClaimLaunch> claimPurchase(SignedOffer offer) async {
    launched.add(offer);
    return launch;
  }
}
