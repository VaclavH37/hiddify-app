import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/features/auth/register/widget/register_page.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// The line under the invite code field has to be readable in full: it is the
/// only thing that says who the field is for. A helper gets one line unless
/// told otherwise, and the test font is wider than the real one, so this is the
/// hard case.
void main() {
  for (final locale in AppLocale.values) {
    testWidgets('${locale.languageTag}: the invite code hint is not cut off on a narrow phone', (tester) async {
      tester.view.physicalSize = const Size(360, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      // Every language but English is a deferred library.
      final t = (await tester.runAsync(() => locale.build()))!;
      final container = ProviderContainer(overrides: [translationsProvider.overrideWith((ref) => t)]);
      addTearDown(container.dispose);
      await container.read(translationsProvider.future);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: ThemeData(brightness: Brightness.light, extensions: const [RaynPalette.light]),
            home: const RegisterPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final hint = find.descendant(
        of: find.byKey(const ValueKey('register-invite-code')),
        matching: find.text(t.auth.register.inviteCodeHint),
      );
      expect(hint, findsOneWidget);
      final drawn = tester.renderObject<RenderParagraph>(find.descendant(of: hint, matching: find.byType(RichText)));
      expect(drawn.didExceedMaxLines, isFalse);
    });
  }
}
