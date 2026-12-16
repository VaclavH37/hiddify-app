import 'package:flutter/material.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/theme/rayn_spacing.dart';
import 'package:hiddify/core/widget/rayn_page_header.dart';
import 'package:hiddify/core/widget/rayn_page_scaffold.dart';
import 'package:hiddify/core/widget/sub_page_back_button.dart';
import 'package:hiddify/features/referral/notifier/claim_notifier.dart';
import 'package:hiddify/features/referral/widget/free_months_section.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// "Claim a free month" (iOS), reached from the renewal screen only.
///
/// Free months normally live on the invite screen, which Settings shows to
/// any account with an invite code on file, lapsed or not. This page is the
/// way in for a lapsed referrer the app holds no code for: after a sign-out,
/// which clears it, or a reinstall, a lapsed account is never sent one again
/// (referral handover §8.1). Claiming is how they come back.
class ClaimPage extends ConsumerWidget {
  const ClaimPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final done = ref.watch(claimNotifierProvider.select((state) => state.phase == ClaimPhase.done));

    return RaynPageScaffold(
      body: ListView(
        padding: const EdgeInsets.fromLTRB(RaynSpacing.xl, 0, RaynSpacing.xl, RaynSpacing.xl),
        children: [
          RaynPageHeader(
            title: t.referral.claim.title,
            padding: const EdgeInsets.only(top: RaynSpacing.xl, bottom: RaynSpacing.lg),
            leading: const SubPageBackButton(fallback: 'settings'),
          ),
          // Claiming is the only reason to be here, so the sign-in form is
          // open from the start.
          const FreeMonthsSection(heading: false, signInOpen: true),
          if (done) ...[
            const Gap(RaynSpacing.lg),
            FilledButton(
              onPressed: () => context.canPop() ? context.pop() : context.go(context.namedLocation('settings')),
              child: Text(t.auth.planTransition.close),
            ),
          ],
        ],
      ),
    );
  }
}
