import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';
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

  Future<void> pump(WidgetTester tester, {ReferralPair? shown = pair, AppLocale locale = AppLocale.en}) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Languages other than English are deferred libraries: loaded for real,
    // outside the fake async zone.
    final translations = locale == AppLocale.en ? locale.buildSync() : (await tester.runAsync(locale.build))!;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          translationsProvider.overrideWith((ref) => translations),
          visibleReferralProvider.overrideWith((ref) => shown),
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

  testWidgets('with no code there is nothing to show', (tester) async {
    await pump(tester, shown: null);
    expect(find.byKey(const ValueKey('invite-code')), findsNothing);
    expect(find.text('Copy code'), findsNothing);
  });
}
