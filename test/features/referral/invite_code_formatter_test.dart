import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/features/auth/register/widget/register_page.dart';
import 'package:hiddify/features/referral/widget/invite_code_entry.dart';
import 'package:hiddify/features/referral/widget/invite_code_formatter.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// What a pasted or typed [text] leaves in an invite code field.
String entered(String text) => inviteCodeFormatters
    .fold(TextEditingValue(text: text), (value, f) => f.formatEditUpdate(TextEditingValue.empty, value))
    .text;

void main() {
  group('an invite code field', () {
    test('leaves a code exactly as typed', () {
      for (final code in ['WANDER24', 'wander24', 'ABCD', 'RAYN-7KQ2XM', 'rayn 7kq2xm', 'A' * 20]) {
        expect(entered(code), code);
      }
    });

    test('keeps only the code of a link', () {
      for (final link in [
        // 34 characters: the length cap used to cut the code itself.
        'https://www.raynlabs.io/r/WANDER24',
        'www.raynlabs.io/r/WANDER24',
        'https://www.raynlabs.io/r/WANDER24/',
        'https://www.raynlabs.io/r/WANDER24?utm_source=blog',
        'https://www.raynlabs.io/r/WANDER24#top',
        // The domain is the backend's to change.
        'https://example.com/r/WANDER24',
      ]) {
        expect(entered(link), 'WANDER24', reason: link);
      }
      expect(entered('https://www.raynlabs.io/r/RAYN-7KQ2XM'), 'RAYN-7KQ2XM');
    });

    test('finds the code in a whole shared message', () {
      const message = '''
I use Rayn VPN. Sign up with my invite code RAYN-7KQ2XM
App Store: https://apps.apple.com/app/id1
Google Play: https://play.google.com/store/apps/details?id=x&referrer=rayn_ref%3DRAYN-7KQ2XM
Or: https://www.raynlabs.io/r/RAYN-7KQ2XM''';
      expect(entered(message), 'RAYN-7KQ2XM');
      // A single-line field takes the line breaks out before these rules run.
      expect(entered(message.replaceAll('\n', '')), 'RAYN-7KQ2XM');
    });

    test('puts the cursor after the code, so a link typed by hand carries on', () {
      final value = const InviteLinkFormatter().formatEditUpdate(
        TextEditingValue.empty,
        const TextEditingValue(text: 'www.raynlabs.io/r/W'),
      );
      expect(value.text, 'W');
      expect(value.selection, const TextSelection.collapsed(offset: 1));
    });

    test('still stops at 32 characters', () {
      expect(entered('A' * 40), 'A' * 32);
      expect(entered('https://www.raynlabs.io/r/${'A' * 40}'), 'A' * 32);
    });
  });

  // The rules above only help if both screens use them.
  for (final (name, page, field) in <(String, Widget, String)>[
    ('sign-up', const RegisterPage(), 'register-invite-code'),
    ('"Have an invite code?"', const Material(child: InviteCodeEntrySheet()), 'invite-code-entry'),
  ]) {
    testWidgets('$name keeps the code of a pasted link', (tester) async {
      tester.view.physicalSize = const Size(400, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final translations = AppLocale.en.buildSync();
      final container = ProviderContainer(overrides: [translationsProvider.overrideWith((ref) => translations)]);
      addTearDown(container.dispose);
      await container.read(translationsProvider.future);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: ThemeData(brightness: Brightness.light, extensions: const [RaynPalette.light]),
            home: page,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(ValueKey(field)), 'https://www.raynlabs.io/r/WANDER24');
      expect(tester.widget<TextField>(find.byKey(ValueKey(field))).controller!.text, 'WANDER24');
    });
  }
}
