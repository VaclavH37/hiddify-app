import 'package:hiddify/features/auth/model/payment_provider.dart';
import 'package:hiddify/features/notifications/model/app_notification.dart';
import 'package:hiddify/features/notifications/model/notification_dedup_state.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';

/// A notification the evaluator wants created; the data layer supplies the
/// `id` and `createdAt`.
typedef PendingNotification = ({NotificationKind kind, int thresholdValue});

typedef EvaluationResult = ({List<PendingNotification> toCreate, NotificationDedupState nextState});

/// Pure, deterministic core of the notification system. Given the current
/// [subInfo], the persisted dedup [state], and the wall-clock [now], it returns
/// the notifications to create and the next dedup state to persist.
///
/// Intentionally free of Drift / Riverpod / ambient `DateTime.now()` so it is
/// fully unit-testable: it recomputes ratio and days-remaining from [now]
/// rather than using `SubscriptionInfo`'s clock-based getters.
EvaluationResult evaluateNotifications({
  required SubscriptionInfo subInfo,
  required NotificationDedupState state,
  required DateTime now,
  // MW `subscription-payment-provider` header (e.g. "google_play"). Null for
  // token-import users / non-Play plans → the standard expiry-reminder path.
  String? paymentProvider,
  // MW `subscription-auto-renew` config header. `false` = a store plan the
  // user has cancelled: it will lapse, so it gets the countdown. Null = unknown
  // (the header is sent only when known) and keeps the store plan on the
  // renewing path, which raises nothing.
  bool? autoRenew,
}) {
  final toCreate = <PendingNotification>[];
  var next = state;

  // There was a traffic-quota block here firing at 80 / 90 / 100% of the
  // monthly allowance, deduped per period. It was removed with the rest of the
  // usage UI: those notices told a subscriber exactly when they were about to
  // be moved to the slower hub, which is the one thing this design does not
  // want them to know. Consumption is still parsed and stored; nothing reads it.

  // ---- Subscription expiry ----
  //
  // A store plan that renews itself raises nothing: its `expire` is a renewal
  // date, not an end date. There used to be a "renews tomorrow, no action
  // needed" notice the day before each renewal. It was removed (owner,
  // 2026-12-16): it reached the subscriber at the one moment cancelling still
  // saves money, asked nothing of anyone who stays, and the stores send their
  // own renewal reminders. When the auto-renew flag is unknown it was also
  // wrong for a plan already cancelled.
  final daysRemaining = subInfo.expire.difference(now).inDays;
  // `> 365` also covers the parser's "infinite" expiry sentinel.
  final nonExpiring = daysRemaining > 365;
  if (!nonExpiring && !renewsItself(provider: paymentProvider, autoRenew: autoRenew)) {
    // Will lapse (web billing, a trial, or a cancelled store plan): remind
    // within 7 days of expiry, once per calendar day. Subscription extended or
    // changed → reset the per-day marker so the next approach reminds again.
    final anchorKey = subInfo.expire.toIso8601String();
    if (next.expiryAnchorKey != anchorKey) {
      next = next.copyWith(expiryAnchorKey: anchorKey, expiryLastFiredDay: null);
    }
    if (daysRemaining >= 0 && daysRemaining <= 7) {
      final today = _dayKey(now);
      if (next.expiryLastFiredDay != today) {
        toCreate.add((kind: NotificationKind.expiryReminder, thresholdValue: daysRemaining));
        next = next.copyWith(expiryLastFiredDay: today);
      }
    }
  }

  return (toCreate: toCreate, nextState: next);
}

/// Local calendar-day key (yyyy-MM-dd) used for the once-per-day expiry guard.
String _dayKey(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
