import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/core/theme/rayn_spacing.dart';
import 'package:hiddify/core/theme/rayn_typography.dart';
import 'package:hiddify/features/referral/data/referral_api.dart';
import 'package:hiddify/features/referral/widget/invite_code_formatter.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'invite_code_entry.g.dart';

/// Whether "Have an invite code?" is gone for the rest of the session: once a
/// code was applied, and once the backend says the programme is off (404).
@Riverpod(keepAlive: true)
class InviteCodeEntryHidden extends _$InviteCodeEntryHidden {
  @override
  bool build() => false;

  void hide() => state = true;
}

/// "Have an invite code?" on the payment screen: for someone who signed up
/// without a friend's code, before they subscribe (referral handover §6.2).
/// The sign-up field is the main path; this is the fallback.
class InviteCodeEntryButton extends ConsumerWidget {
  const InviteCodeEntryButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(inviteCodeEntryHiddenProvider)) return const SizedBox.shrink();
    final t = ref.watch(translationsProvider).requireValue;
    return TextButton(
      onPressed: () => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => const InviteCodeEntrySheet(),
      ),
      child: Text(t.referral.entry.link),
    );
  }
}

/// The code field and its answer. Every answer is the backend's, worded as
/// §6.2 suggests except for "applied": the code may be a partner's, so it names
/// no friend. Nothing here checks a code or hints at whether one exists.
class InviteCodeEntrySheet extends HookConsumerWidget {
  const InviteCodeEntrySheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final palette = context.rayn;
    final controller = useTextEditingController();
    final submitting = useState(false);
    final message = useState<String?>(null);

    Future<void> submit() async {
      final code = controller.text.trim();
      if (code.isEmpty || submitting.value) return;
      // Everything this needs, read before the await.
      final api = ref.read(referralApiProvider);
      final toasts = ref.read(inAppNotificationControllerProvider);
      final hidden = ref.read(inviteCodeEntryHiddenProvider.notifier);
      final navigator = Navigator.of(context);

      submitting.value = true;
      message.value = null;
      final outcome = await api.attach(code);
      submitting.value = false;

      switch (outcome) {
        case AttachOutcome.applied:
          hidden.hide();
          navigator.pop();
          toasts.showSuccessToast(t.referral.entry.applied);
        case AttachOutcome.programmeOff:
          hidden.hide();
          navigator.pop();
          toasts.showInfoToast(t.referral.entry.unavailable);
        default:
          message.value = attachOutcomeMessage(t, outcome);
      }
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(
        RaynSpacing.xl,
        0,
        RaynSpacing.xl,
        RaynSpacing.xl + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(t.referral.entry.title, style: RaynTypography.title.copyWith(color: palette.textPrimary)),
          const Gap(RaynSpacing.sm),
          Text(t.referral.entry.hint, style: RaynTypography.paragraph.copyWith(color: palette.textSecondary)),
          const Gap(RaynSpacing.lg),
          TextField(
            key: const ValueKey('invite-code-entry'),
            controller: controller,
            enabled: !submitting.value,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            textCapitalization: TextCapitalization.characters,
            inputFormatters: inviteCodeFormatters,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => submit(),
            decoration: InputDecoration(
              labelText: t.referral.entry.fieldLabel,
              prefixIcon: const Icon(Icons.card_giftcard_rounded),
            ),
          ),
          if (message.value != null) ...[
            const Gap(RaynSpacing.sm),
            Text(message.value!, style: RaynTypography.paragraph.copyWith(color: palette.danger)),
          ],
          const Gap(RaynSpacing.lg),
          FilledButton(
            onPressed: submitting.value ? null : submit,
            child: submitting.value
                ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                : Text(t.referral.entry.apply),
          ),
        ],
      ),
    );
  }
}

/// The line under the field for an answer that keeps the sheet open.
@visibleForTesting
String attachOutcomeMessage(Translations t, AttachOutcome outcome) => switch (outcome) {
  AttachOutcome.invalidCode => t.referral.entry.invalid,
  AttachOutcome.ownCode => t.referral.entry.own,
  AttachOutcome.notEligible => t.referral.entry.notEligible,
  AttachOutcome.tooManyAttempts => t.referral.entry.tooMany,
  AttachOutcome.needsSignIn => t.referral.entry.signIn,
  AttachOutcome.unreachable => t.referral.entry.unreachable,
  AttachOutcome.applied => t.referral.entry.applied,
  AttachOutcome.programmeOff => t.referral.entry.unavailable,
  AttachOutcome.failed => t.referral.entry.failed,
};
