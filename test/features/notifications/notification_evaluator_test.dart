import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/notifications/logic/notification_evaluator.dart';
import 'package:hiddify/features/notifications/model/app_notification.dart';
import 'package:hiddify/features/notifications/model/notification_dedup_state.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';

void main() {
  // Fixed clock so the evaluator is deterministic.
  final now = DateTime(2026, 6, 23, 12);

  // A subscription with no quota pressure and an expiry well outside the
  // 7-day window (100 days), so only the field under test moves things.
  SubscriptionInfo sub({int upload = 0, int download = 0, int total = 1000, DateTime? expire, DateTime? refillDate}) {
    return SubscriptionInfo(
      upload: upload,
      download: download,
      total: total,
      expire: expire ?? now.add(const Duration(days: 100)),
      refillDate: refillDate,
    );
  }

  Set<NotificationKind> kinds(EvaluationResult r) => r.toCreate.map((e) => e.kind).toSet();

  // The `quota thresholds` and `quota period reset` groups lived here. They
  // went with the notifications themselves: a "you have used 90% of your data"
  // notice is the clearest possible warning that throttling is imminent, which
  // is the one thing the subscriber is not meant to be able to work out.

  group('expiry reminder', () {
    test('8 days out fires nothing', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 8))),
        state: const NotificationDedupState(),
        now: now,
      );
      expect(r.toCreate, isEmpty);
    });

    test('7 days out fires an expiry reminder', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 7))),
        state: const NotificationDedupState(),
        now: now,
      );
      expect(kinds(r), {NotificationKind.expiryReminder});
      expect(r.toCreate.single.thresholdValue, 7);
    });

    test('a second evaluation the same day does not repeat', () {
      final expire = now.add(const Duration(days: 3));
      final r = evaluateNotifications(
        subInfo: sub(expire: expire),
        state: NotificationDedupState(expiryAnchorKey: expire.toIso8601String(), expiryLastFiredDay: '2026-06-23'),
        now: now,
      );
      expect(r.toCreate, isEmpty);
    });

    test('the next calendar day fires again while still in the window', () {
      final expire = now.add(const Duration(days: 3));
      final r = evaluateNotifications(
        subInfo: sub(expire: expire),
        state: NotificationDedupState(expiryAnchorKey: expire.toIso8601String(), expiryLastFiredDay: '2026-06-22'),
        now: now,
      );
      expect(kinds(r), {NotificationKind.expiryReminder});
    });

    test('extending beyond a week stops reminders and resets the marker', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 30))),
        state: NotificationDedupState(
          expiryAnchorKey: now.add(const Duration(days: 2)).toIso8601String(),
          expiryLastFiredDay: '2026-06-23',
        ),
        now: now,
      );
      expect(r.toCreate, isEmpty);
      expect(r.nextState.expiryLastFiredDay, isNull);
    });

    test('non-expiring subscriptions never fire', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 400))),
        state: const NotificationDedupState(),
        now: now,
      );
      expect(r.toCreate, isEmpty);
    });

    test('an already-expired subscription does not fire', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.subtract(const Duration(days: 2))),
        state: const NotificationDedupState(),
        now: now,
      );
      expect(r.toCreate, isEmpty);
    });

    test('a Google Play subscriber never gets the expiry reminder', () {
      // 5 days out — inside the 7-day window, but Play auto-renews.
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 5))),
        state: const NotificationDedupState(),
        now: now,
        paymentProvider: 'google_play',
      );
      expect(r.toCreate, isEmpty);
    });
  });

  group('store auto-renew flag', () {
    test('a cancelled store plan gets the expiry countdown, not the renewal heads-up', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 7))),
        state: const NotificationDedupState(),
        now: now,
        paymentProvider: 'app_store',
        autoRenew: false,
      );
      expect(kinds(r), {NotificationKind.expiryReminder});
      expect(r.toCreate.single.thresholdValue, 7);
    });

    test('a cancelled store plan is still counted down the day before it ends', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 1))),
        state: const NotificationDedupState(),
        now: now,
        paymentProvider: 'google_play',
        autoRenew: false,
      );
      expect(kinds(r), {NotificationKind.expiryReminder});
      expect(r.toCreate.single.thresholdValue, 1);
    });

    test('an absent flag is unknown and keeps the plan on the renewing path, which raises nothing', () {
      for (final autoRenew in [null, true]) {
        final r = evaluateNotifications(
          subInfo: sub(expire: now.add(const Duration(days: 1))),
          state: const NotificationDedupState(),
          now: now,
          paymentProvider: 'google_play',
          autoRenew: autoRenew,
        );
        expect(r.toCreate, isEmpty, reason: '$autoRenew');
      }
    });

    test('the flag changes nothing for web billing', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 7))),
        state: const NotificationDedupState(),
        now: now,
        paymentProvider: 'nowpayments',
        autoRenew: true,
      );
      expect(kinds(r), {NotificationKind.expiryReminder});
    });
  });

  group('store plan that renews itself', () {
    // There is no "renews tomorrow" notice (removed 2026-12-16): it reached the
    // subscriber at the one moment cancelling still saves money, and the stores
    // send their own renewal reminders. A renewing store plan raises nothing on
    // any day of its cycle.
    test('raises nothing on any day up to the renewal, on either store', () {
      for (final provider in ['google_play', 'app_store']) {
        for (var days = 0; days <= 8; days++) {
          final r = evaluateNotifications(
            subInfo: sub(expire: now.add(Duration(days: days))),
            state: const NotificationDedupState(),
            now: now,
            paymentProvider: provider,
          );
          expect(r.toCreate, isEmpty, reason: '$provider, $days day(s) out');
          expect(r.nextState, const NotificationDedupState(), reason: '$provider, $days day(s) out');
        }
      }
    });

    test('never creates the retired renewal notice', () {
      for (final autoRenew in [null, true, false]) {
        for (final provider in ['google_play', 'app_store', 'nowpayments', null]) {
          final r = evaluateNotifications(
            subInfo: sub(expire: now.add(const Duration(days: 1))),
            state: const NotificationDedupState(),
            now: now,
            paymentProvider: provider,
            autoRenew: autoRenew,
          );
          expect(kinds(r), isNot(contains(NotificationKind.renewalReminder)), reason: '$provider, $autoRenew');
        }
      }
    });

    test('a non-store provider at 1 day out still gets the expiry reminder', () {
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 1))),
        state: const NotificationDedupState(),
        now: now,
        paymentProvider: 'nowpayments',
      );
      expect(kinds(r), {NotificationKind.expiryReminder});
    });

    test('app_store suppresses the 7-day countdown', () {
      // The App Store manages renewal exactly as Play does, so `expire` is a
      // renewal date. Reading it as an expiry would tell a paying subscriber
      // their plan is about to lapse every single billing cycle.
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 5))),
        state: const NotificationDedupState(),
        now: now,
        paymentProvider: 'app_store',
      );
      expect(kinds(r), isEmpty);
    });

    test('an unknown provider degrades to the expiry countdown', () {
      // The middleware owns this vocabulary. A value this build has never seen
      // must not be treated as auto-renewing, or a lapsing plan goes unwarned.
      final r = evaluateNotifications(
        subInfo: sub(expire: now.add(const Duration(days: 5))),
        state: const NotificationDedupState(),
        now: now,
        paymentProvider: 'some_future_provider',
      );
      expect(kinds(r), {NotificationKind.expiryReminder});
    });
  });

  test('the evaluator is deterministic', () {
    final subInfo = sub(download: 950, expire: now.add(const Duration(days: 5)));
    const state = NotificationDedupState();
    final a = evaluateNotifications(subInfo: subInfo, state: state, now: now);
    final b = evaluateNotifications(subInfo: subInfo, state: state, now: now);
    expect(kinds(a), kinds(b));
    expect(a.nextState, b.nextState);
  });
}
