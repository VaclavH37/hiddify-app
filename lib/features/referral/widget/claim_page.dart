import 'package:flutter/material.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/core/theme/rayn_spacing.dart';
import 'package:hiddify/core/theme/rayn_typography.dart';
import 'package:hiddify/core/widget/rayn_notice.dart';
import 'package:hiddify/core/widget/rayn_page_header.dart';
import 'package:hiddify/core/widget/rayn_page_scaffold.dart';
import 'package:hiddify/core/widget/rayn_surface.dart';
import 'package:hiddify/core/widget/sub_page_back_button.dart';
import 'package:hiddify/features/auth/login/widget/reauth_panel.dart';
import 'package:hiddify/features/auth/payment/widget/iap_outcome_message.dart';
import 'package:hiddify/features/profile/model/hub_tier.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/referral/model/referral_reward.dart';
import 'package:hiddify/features/referral/notifier/claim_notifier.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Settings → Account → Claim a free month (iOS): the free months earned by
/// inviting friends, each with Claim while it can be claimed.
///
/// Never shows who was invited, and no dates: only how many days each reward
/// is and where it stands (referral handover §8.5, §11).
class ClaimPage extends ConsumerWidget {
  const ClaimPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final palette = context.rayn;
    final state = ref.watch(claimNotifierProvider);
    final notifier = ref.read(claimNotifierProvider.notifier);
    final profile = ref.watch(activeProfileProvider).valueOrNull;

    return RaynPageScaffold(
      body: ListView(
        padding: const EdgeInsets.fromLTRB(RaynSpacing.xl, 0, RaynSpacing.xl, RaynSpacing.xl),
        children: [
          RaynPageHeader(
            title: t.referral.claim.title,
            padding: const EdgeInsets.only(top: RaynSpacing.xl, bottom: RaynSpacing.lg),
            leading: const SubPageBackButton(fallback: 'settings'),
          ),
          ...switch (state.phase) {
            ClaimPhase.loading => [
              const Padding(
                padding: EdgeInsets.all(RaynSpacing.xl),
                child: Center(child: CircularProgressIndicator()),
              ),
            ],
            // The account this device subscribes with, so a claim can never
            // be made (and a purchase bound) for another one.
            ClaimPhase.signIn => [
              ReauthPanel(
                t: t,
                needsSignIn: t.referral.claim.needsSignIn,
                expectedAccountId: subscriptionHeader(profile, 'subscription-account-id'),
                onAuthed: (_) => notifier.load(),
              ),
            ],
            ClaimPhase.list => _list(t, palette, state, notifier),
            ClaimPhase.done => [
              RaynNotice(
                icon: Icons.check_circle_outline_rounded,
                message: state.activeNow ? t.referral.claim.activeNow : t.referral.claim.appliesAtRenewal,
              ),
              const Gap(RaynSpacing.lg),
              FilledButton(
                onPressed: () => context.canPop() ? context.pop() : context.go(context.namedLocation('settings')),
                child: Text(t.auth.planTransition.close),
              ),
            ],
          },
        ],
      ),
    );
  }

  List<Widget> _list(Translations t, RaynPalette palette, ClaimState state, ClaimNotifier notifier) {
    final shown = state.rewards.where((reward) => stageOf(reward) != RewardStage.hidden).toList();
    final busy = state.busyRewardId != null;
    final problem = switch ((state.message, state.purchaseOutcome)) {
      (final message?, _) => claimMessageText(t, message),
      (null, final outcome?) => iapOutcomeMessage(t, outcome),
      _ => null,
    };
    return [
      if (problem != null) ...[RaynNotice(tone: RaynNoticeTone.warning, message: problem), const Gap(RaynSpacing.lg)],
      if (shown.isEmpty)
        Text(t.referral.claim.none, style: RaynTypography.paragraph.copyWith(color: palette.textSecondary))
      else
        for (final reward in shown) ...[
          RaynSurface(
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.referral.claim.rewardDays(days: reward.days),
                        style: RaynTypography.body.copyWith(color: palette.textPrimary),
                      ),
                      const Gap(RaynSpacing.xs),
                      Text(
                        _stageText(t, stageOf(reward)),
                        style: RaynTypography.caption.copyWith(color: palette.textSecondary),
                      ),
                    ],
                  ),
                ),
                if (canClaim(reward, state.rewards))
                  FilledButton(
                    onPressed: busy ? null : () => notifier.claim(reward),
                    child: state.busyRewardId == reward.id
                        ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                        : Text(t.referral.claim.claim),
                  ),
              ],
            ),
          ),
          const Gap(RaynSpacing.md),
        ],
    ];
  }

  static String _stageText(Translations t, RewardStage stage) => switch (stage) {
    RewardStage.ready => t.referral.claim.ready,
    RewardStage.finish => t.referral.claim.finish,
    RewardStage.granted => t.referral.claim.granted,
    RewardStage.processing || RewardStage.hidden => t.referral.claim.processing,
  };
}

/// §8.3's wording for each claim problem.
@visibleForTesting
String claimMessageText(Translations t, ClaimMessage message) => switch (message) {
  ClaimMessage.inFlight => t.referral.claim.inFlight,
  ClaimMessage.notAppStoreSubscriber => t.referral.claim.notAppStore,
  ClaimMessage.productNotOffered => t.referral.claim.productNotOffered,
  ClaimMessage.unavailable => t.referral.claim.unavailable,
  ClaimMessage.tooManyAttempts => t.referral.claim.tooMany,
  ClaimMessage.unreachable => t.referral.claim.unreachable,
  ClaimMessage.accountMismatch => t.referral.claim.accountMismatch,
  ClaimMessage.processingPayment => t.auth.payment.processing,
  ClaimMessage.failed => t.referral.claim.failed,
};
