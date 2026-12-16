import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/core/theme/rayn_spacing.dart';
import 'package:hiddify/core/theme/rayn_typography.dart';
import 'package:hiddify/core/utils/share_origin.dart';
import 'package:hiddify/core/widget/rayn_notice.dart';
import 'package:hiddify/core/widget/rayn_page_header.dart';
import 'package:hiddify/core/widget/rayn_page_scaffold.dart';
import 'package:hiddify/core/widget/rayn_surface.dart';
import 'package:hiddify/core/widget/sub_page_back_button.dart';
import 'package:hiddify/features/referral/model/invite_message.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';
import 'package:hiddify/features/referral/notifier/referral_notifier.dart';
import 'package:hiddify/features/referral/widget/free_months_section.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:share_plus/share_plus.dart';

/// Settings → Account → Invite friends: everything about inviting, on one
/// screen (owner, 2026-12-16).
///
/// - The invite code, with Copy and Share (referral handover §4.2). While an
///   account verdict is on file the account cannot share, so a line says
///   invites resume once the subscription is active.
/// - App Store build: the free months earned, with Claim (§8). They used to
///   have their own always-visible Settings row; now they live here, where
///   the backend's "ready to claim" email always pointed.
/// - Elsewhere: the website's account page, named as plain text, never
///   linked: it offers web payment, which no store build may link to. Play
///   rewards need no claim, and the backend asked apps not to list them.
///
/// No counts or friends anywhere. Reached only while [inviteEntryProvider]
/// says so; when it stops, the page leaves.
class InvitePage extends ConsumerWidget {
  const InvitePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final palette = context.rayn;
    final open = ref.watch(inviteEntryProvider);
    final pair = ref.watch(visibleReferralProvider);
    final appStore = ref.watch(appStoreBuildProvider);

    ref.listen(inviteEntryProvider, (_, next) {
      if (!next && context.mounted) context.go(context.namedLocation('settings'));
    });

    return RaynPageScaffold(
      body: ListView(
        padding: const EdgeInsets.fromLTRB(RaynSpacing.xl, 0, RaynSpacing.xl, RaynSpacing.xl),
        children: [
          RaynPageHeader(
            title: t.referral.title,
            padding: const EdgeInsets.only(top: RaynSpacing.xl, bottom: RaynSpacing.lg),
            leading: const SubPageBackButton(fallback: 'settings'),
          ),
          if (open) ...[
            Text(t.referral.howItWorks, style: RaynTypography.paragraph.copyWith(color: palette.textSecondary)),
            const Gap(RaynSpacing.lg),
            if (pair != null)
              ..._invite(ref, t, palette, pair)
            else
              RaynNotice(key: const ValueKey('invites-paused'), message: t.referral.invitesPaused),
            const Gap(RaynSpacing.xl),
            // Named, never linked. On iOS not even named: the account page
            // offers web payment, and the app already keeps prose pointing at
            // it off iOS (AuthUnreachableHelp, guideline 3.1.1). The reward
            // emails link there.
            if (appStore)
              const FreeMonthsSection()
            else
              Text(t.referral.accountPointer, style: RaynTypography.caption.copyWith(color: palette.textMuted)),
          ],
        ],
      ),
    );
  }

  List<Widget> _invite(WidgetRef ref, Translations t, RaynPalette palette, ReferralPair pair) {
    final desktop = PlatformUtils.isDesktop;
    return [
      RaynSurface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t.referral.codeLabel, style: RaynTypography.label.copyWith(color: palette.textSecondary)),
            const Gap(RaynSpacing.sm),
            // Left to right in every locale: in Arabic and Persian the dash
            // would otherwise move the halves of the code around.
            Directionality(
              textDirection: TextDirection.ltr,
              child: SelectableText(
                pair.code,
                key: const ValueKey('invite-code'),
                style: RaynTypography.display.copyWith(color: palette.textPrimary, letterSpacing: 1.5),
              ),
            ),
          ],
        ),
      ),
      const Gap(RaynSpacing.lg),
      FilledButton.icon(
        onPressed: () => desktop ? _copyMessage(ref, t, pair) : _share(ref, t, pair),
        icon: Icon(desktop ? Icons.copy_all_rounded : Icons.ios_share_rounded),
        label: Text(desktop ? t.referral.copyMessage : t.referral.share),
      ),
      const Gap(RaynSpacing.sm),
      OutlinedButton.icon(
        onPressed: () => _copyCode(ref, t, pair),
        icon: const Icon(Icons.content_copy_rounded),
        label: Text(t.referral.copyCode),
      ),
    ];
  }

  static String _message(Translations t, ReferralPair pair) => inviteMessage(
    opening: t.referral.message.opening(code: pair.code),
    or: t.referral.message.or,
    pair: pair,
  );

  Future<void> _copyCode(WidgetRef ref, Translations t, ReferralPair pair) async {
    final toasts = ref.read(inAppNotificationControllerProvider);
    await Clipboard.setData(ClipboardData(text: pair.code));
    toasts.showSuccessToast(t.referral.codeCopied);
  }

  Future<void> _copyMessage(WidgetRef ref, Translations t, ReferralPair pair) async {
    final toasts = ref.read(inAppNotificationControllerProvider);
    await Clipboard.setData(ClipboardData(text: _message(t, pair)));
    toasts.showSuccessToast(t.referral.messageCopied);
  }

  /// The system share sheet; the clipboard when it cannot open, so the tap is
  /// never a dead end (the diagnostics export had the same failure on iOS).
  Future<void> _share(WidgetRef ref, Translations t, ReferralPair pair) async {
    final toasts = ref.read(inAppNotificationControllerProvider);
    final message = _message(t, pair);
    try {
      await Share.share(message, sharePositionOrigin: shareOrigin());
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: message));
      toasts.showInfoToast(t.referral.messageCopied);
    }
  }
}
