import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/features/auth/login/widget/reauth_panel.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';
import 'package:hiddify/features/referral/model/referral_reward.dart';
import 'package:hiddify/features/referral/notifier/claim_notifier.dart';
import 'package:hiddify/features/referral/notifier/referral_notifier.dart';
import 'package:hiddify/features/referral/widget/invite_page.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:toastification/toastification.dart';

/// The invite screen. The test host is a desktop platform, so Share is the
/// "Copy invite message" variant.
void main() {
  const pair = ReferralPair(code: 'RAYN-7KQ2XM', link: 'https://www.raynlabs.io/r/RAYN-7KQ2XM');

  String? clipboard;
  setUp(() {
    clipboard = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String?;
        return null;
      },
    );
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );

  const signInPrompt = "Sign in to claim the free months you've earned by inviting friends.";

  /// [entry] is whether Settings offers the screen at all; [shown] the code
  /// that can be shared now (null while the account is blocked); [appStore]
  /// the iOS build, where free months are claimed on this screen.
  Future<void> pump(
    WidgetTester tester, {
    ReferralPair? shown = pair,
    bool entry = true,
    bool appStore = false,
    ClaimState claim = const ClaimState(phase: ClaimPhase.signIn),
    AppLocale locale = AppLocale.en,
  }) async {
    tester.view.physicalSize = const Size(400, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Languages other than English are deferred libraries: loaded for real,
    // outside the fake async zone.
    final translations = locale == AppLocale.en ? locale.buildSync() : (await tester.runAsync(locale.build))!;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          translationsProvider.overrideWith((ref) => translations),
          inviteEntryProvider.overrideWith((ref) => entry),
          visibleReferralProvider.overrideWith((ref) => shown),
          appStoreBuildProvider.overrideWithValue(appStore),
          claimNotifierProvider.overrideWith(() => _Claim(claim)),
          activeProfileProvider.overrideWith(_NoProfile.new),
        ],
        child: ToastificationWrapper(
          child: MaterialApp(
            theme: ThemeData(brightness: Brightness.light, extensions: const [RaynPalette.light]),
            home: Consumer(
              builder: (context, ref, _) =>
                  ref.watch(translationsProvider).hasValue ? const InvitePage() : const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('shows the code, how it works and where the rewards are, with nothing counted', (tester) async {
    await pump(tester);
    expect(find.text('RAYN-7KQ2XM'), findsOneWidget);
    expect(find.text('Invite friends to Rayn VPN. When a friend subscribes, you get a free month.'), findsOneWidget);
    expect(find.text('See your invites and rewards at raynlabs.io/account.'), findsOneWidget);
  });

  testWidgets('the account page is named, never linked', (tester) async {
    await pump(tester);
    final pointer = find.text('See your invites and rewards at raynlabs.io/account.');
    expect(find.ancestor(of: pointer, matching: find.byType(InkWell)), findsNothing);
    expect(find.ancestor(of: pointer, matching: find.byType(GestureDetector)), findsNothing);
  });

  testWidgets('Copy code copies the code alone', (tester) async {
    await pump(tester);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Copy code'));
    await tester.pump();
    expect(clipboard, 'RAYN-7KQ2XM');
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('on desktop, Share is Copy invite message: the whole message', (tester) async {
    await pump(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Copy invite message'));
    await tester.pump();
    expect(clipboard, startsWith('I use Rayn VPN. Sign up with my invite code RAYN-7KQ2XM\n'));
    expect(clipboard, endsWith('Or: https://www.raynlabs.io/r/RAYN-7KQ2XM'));
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('in Arabic the code still reads left to right', (tester) async {
    await pump(tester, locale: AppLocale.ar);
    final code = tester.widget<SelectableText>(find.byKey(const ValueKey('invite-code')));
    expect(code.data, 'RAYN-7KQ2XM');
    expect(Directionality.of(tester.element(find.byKey(const ValueKey('invite-code')))), TextDirection.ltr);
  });

  testWidgets('with no code on file there is nothing to show', (tester) async {
    await pump(tester, shown: null, entry: false);
    expect(find.byKey(const ValueKey('invite-code')), findsNothing);
    expect(find.text('Copy code'), findsNothing);
    expect(find.text('Your free months'), findsNothing);
  });

  testWidgets('outside the App Store build there are no free months to claim here', (tester) async {
    await pump(tester);
    expect(find.text('Your free months'), findsNothing);
    expect(find.text('Claim a free month'), findsNothing);
  });

  group('App Store build', () {
    testWidgets('free months take the place of the website line', (tester) async {
      await pump(tester, appStore: true);
      expect(find.text('RAYN-7KQ2XM'), findsOneWidget);
      expect(find.text('Your free months'), findsOneWidget);
      expect(find.text('See your invites and rewards at raynlabs.io/account.'), findsNothing);
    });

    testWidgets('with no session it asks first, and opens the sign-in form only when tapped', (tester) async {
      await pump(tester, appStore: true);
      expect(find.text(signInPrompt), findsOneWidget);
      expect(find.byType(ReauthPanel), findsNothing);
      await tester.tap(find.byKey(const ValueKey('free-months-sign-in')));
      await tester.pump();
      expect(find.byType(ReauthPanel), findsOneWidget);
    });

    testWidgets('lists each free month with Claim while it can be claimed', (tester) async {
      await pump(
        tester,
        appStore: true,
        claim: const ClaimState(
          phase: ClaimPhase.list,
          rewards: [
            ReferralReward(id: 41, days: 30, status: 'banked', appleClaimable: true),
            ReferralReward(id: 42, days: 30, status: 'granted', delivery: 'apple_promo', appleClaimable: false),
          ],
        ),
      );
      expect(find.text('30 free days'), findsNWidgets(2));
      expect(find.text('Applies at your next renewal'), findsOneWidget);
      expect(find.text('Ready to claim'), findsOneWidget);
      // One free month at a time (§8.4): the granted one is still to be used.
      expect(find.widgetWithText(FilledButton, 'Claim'), findsNothing);
    });

    testWidgets('a single ready free month can be claimed', (tester) async {
      await pump(
        tester,
        appStore: true,
        claim: const ClaimState(
          phase: ClaimPhase.list,
          rewards: [ReferralReward(id: 41, days: 30, status: 'banked', appleClaimable: true)],
        ),
      );
      expect(find.widgetWithText(FilledButton, 'Claim'), findsOneWidget);
    });

    testWidgets('nothing earned yet says so', (tester) async {
      await pump(tester, appStore: true, claim: const ClaimState(phase: ClaimPhase.list));
      expect(find.text('You have no free months to claim right now.'), findsOneWidget);
    });

    testWidgets('a lapsed referrer can still claim, but has no code to share', (tester) async {
      await pump(tester, appStore: true, shown: null);
      expect(find.byKey(const ValueKey('invite-code')), findsNothing);
      expect(find.text('Copy code'), findsNothing);
      expect(find.text('You can invite friends again once your subscription is active.'), findsOneWidget);
      expect(find.text('Your free months'), findsOneWidget);
      expect(find.text(signInPrompt), findsOneWidget);
    });
  });
}

/// The claim notifier at a fixed state, never reaching the backend.
class _Claim extends ClaimNotifier {
  _Claim(this.initial);

  final ClaimState initial;

  @override
  ClaimState build() => initial;

  @override
  Future<void> load() async {}
}

class _NoProfile extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(null);
}
