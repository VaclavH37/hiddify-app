import 'dart:async';

import 'package:hiddify/features/auth/payment/data/iap_service.dart';
import 'package:hiddify/features/referral/data/referral_api.dart';
import 'package:hiddify/features/referral/model/referral_reward.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:meta/meta.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'claim_notifier.g.dart';

enum ClaimPhase { loading, signIn, list, done }

/// What the claim screen says under the list, when it says anything.
enum ClaimMessage {
  inFlight,
  notAppStoreSubscriber,
  productNotOffered,
  unavailable,
  tooManyAttempts,
  unreachable,
  accountMismatch,
  processingPayment,
  failed,
}

@immutable
class ClaimState {
  const ClaimState({
    required this.phase,
    this.rewards = const [],
    this.busyRewardId,
    this.message,
    this.purchaseOutcome,
    this.activeNow = false,
  });

  final ClaimPhase phase;
  final List<ReferralReward> rewards;

  /// The reward being claimed or bought; every Claim is disabled meanwhile.
  final int? busyRewardId;

  final ClaimMessage? message;

  /// A purchase that ended in something other than success or a cancel,
  /// worded like every other purchase result.
  final IapPurchaseOutcome? purchaseOutcome;

  /// Done: the free month started now (the subscription had lapsed) rather
  /// than at the next renewal.
  final bool activeNow;

  ClaimState copyWith({
    ClaimPhase? phase,
    List<ReferralReward>? rewards,
    int? Function()? busyRewardId,
    ClaimMessage? Function()? message,
    IapPurchaseOutcome? Function()? purchaseOutcome,
    bool? activeNow,
  }) => ClaimState(
    phase: phase ?? this.phase,
    rewards: rewards ?? this.rewards,
    busyRewardId: busyRewardId == null ? this.busyRewardId : busyRewardId(),
    message: message == null ? this.message : message(),
    purchaseOutcome: purchaseOutcome == null ? this.purchaseOutcome : purchaseOutcome(),
    activeNow: activeNow ?? this.activeNow,
  );
}

/// "Claim a free month" on iOS (referral handover §8.2): sign in, load the
/// rewards, claim one for the subscription this Apple ID holds, buy it with
/// the signed offer, and let the ordinary purchase path verify and finish it.
///
/// One claim at a time, never retried on its own: a refused offer is
/// reported, not looped (§8.4). The signed offer lives only inside [claim].
@riverpod
class ClaimNotifier extends _$ClaimNotifier with AppLogger {
  StreamSubscription<IapPurchaseOutcome>? _purchase;
  bool _disposed = false;
  bool _wasActive = false;

  @override
  ClaimState build() {
    ref.onDispose(() {
      _disposed = true;
      unawaited(_purchase?.cancel());
    });
    scheduleMicrotask(load);
    return const ClaimState(phase: ClaimPhase.loading);
  }

  void _set(ClaimState next) {
    if (!_disposed) state = next;
  }

  /// Loads the rewards; also after a sign-in, and when a claim says the list
  /// moved on.
  Future<void> load() async {
    final api = ref.read(referralApiProvider);
    _set(state.copyWith(phase: ClaimPhase.loading, message: () => null, purchaseOutcome: () => null));
    final answer = await api.rewards();
    if (answer.problem == ClaimProblem.needsSignIn) {
      _set(state.copyWith(phase: ClaimPhase.signIn, busyRewardId: () => null));
      return;
    }
    _set(
      state.copyWith(
        phase: ClaimPhase.list,
        rewards: answer.rewards ?? const [],
        busyRewardId: () => null,
        message: () => answer.problem == null ? null : _messageFor(answer.problem!),
      ),
    );
  }

  Future<void> claim(ReferralReward reward) async {
    if (state.busyRewardId != null) return;
    final api = ref.read(referralApiProvider);
    final iap = ref.read(iapServiceProvider);
    _set(state.copyWith(busyRewardId: () => reward.id, message: () => null, purchaseOutcome: () => null));

    // The product this Apple ID subscribes, or last subscribed, to: a claim
    // for any other one becomes a plan change at renewal (§8.2, step 3).
    final subscription = await iap.currentSubscription();
    final productId = subscription?.productId;
    if (productId == null) {
      _settle(ClaimMessage.notAppStoreSubscriber);
      return;
    }
    _wasActive = subscription!.active;

    final answer = await api.claim(rewardId: reward.id, productId: productId);
    switch (answer.problem) {
      case ClaimProblem.needsSignIn:
        _set(state.copyWith(phase: ClaimPhase.signIn, busyRewardId: () => null));
        return;
      case ClaimProblem.refreshList:
        await load();
        return;
      case final problem?:
        _settle(_messageFor(problem));
        return;
      case null:
        break;
    }

    // Listening before StoreKit opens: the result can come back quickly.
    await _purchase?.cancel();
    _purchase = iap.outcomes.listen(_onPurchase);
    final launched = await iap.claimPurchase(answer.offer!);
    switch (launched) {
      case ClaimLaunch.opened:
        loggy.info("free-month purchase opened for reward ${reward.id} at ${DateTime.now().toUtc().toIso8601String()}");
      case ClaimLaunch.accountMismatch:
        await _stopListening();
        _settle(ClaimMessage.accountMismatch);
      case ClaimLaunch.failed || ClaimLaunch.unsupported:
        await _stopListening();
        _settle(ClaimMessage.failed);
    }
  }

  void _onPurchase(IapPurchaseOutcome outcome) {
    switch (outcome) {
      case IapPurchaseOutcome.activating:
        return; // verified; the import is landing.
      case IapPurchaseOutcome.pendingPayment:
        _set(state.copyWith(message: () => ClaimMessage.processingPayment));
        return;
      case IapPurchaseOutcome.imported || IapPurchaseOutcome.alreadySettled:
        unawaited(_stopListening());
        // §8.2 step 6: don't wait for the rewards list, it lags until Apple
        // tells the backend.
        _set(state.copyWith(phase: ClaimPhase.done, busyRewardId: () => null, activeNow: !_wasActive));
      case IapPurchaseOutcome.canceled:
        // Nothing to do: claiming again signs a fresh offer.
        unawaited(_stopListening());
        _set(state.copyWith(busyRewardId: () => null));
      default:
        unawaited(_stopListening());
        loggy.warning(
          "free-month purchase for reward ${state.busyRewardId} ended ${outcome.name} "
          "at ${DateTime.now().toUtc().toIso8601String()}",
        );
        _set(state.copyWith(busyRewardId: () => null, purchaseOutcome: () => outcome));
    }
  }

  Future<void> _stopListening() async {
    final purchase = _purchase;
    _purchase = null;
    await purchase?.cancel();
  }

  void _settle(ClaimMessage message) => _set(state.copyWith(busyRewardId: () => null, message: () => message));

  static ClaimMessage _messageFor(ClaimProblem problem) => switch (problem) {
    ClaimProblem.inFlight => ClaimMessage.inFlight,
    ClaimProblem.notAppStoreSubscriber => ClaimMessage.notAppStoreSubscriber,
    ClaimProblem.productNotOffered => ClaimMessage.productNotOffered,
    ClaimProblem.unavailable => ClaimMessage.unavailable,
    ClaimProblem.tooManyAttempts => ClaimMessage.tooManyAttempts,
    ClaimProblem.unreachable => ClaimMessage.unreachable,
    ClaimProblem.needsSignIn || ClaimProblem.refreshList || ClaimProblem.failed => ClaimMessage.failed,
  };
}
