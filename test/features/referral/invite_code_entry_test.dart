import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/features/auth/login/data/auth_api_client.dart';
import 'package:hiddify/features/auth/login/data/session_token_store.dart';
import 'package:hiddify/features/auth/login/model/auth_api_exception.dart';
import 'package:hiddify/features/referral/data/referral_api.dart';
import 'package:hiddify/features/referral/widget/invite_code_entry.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:toastification/toastification.dart';

/// "Have an invite code?" (referral handover §6.2).
void main() {
  group('the answers', () {
    final table = <(int, String?), AttachOutcome>{
      (400, 'INVALID_REFERRAL_CODE'): AttachOutcome.invalidCode,
      (400, 'OWN_REFERRAL_CODE'): AttachOutcome.ownCode,
      (409, 'REFERRAL_NOT_ELIGIBLE'): AttachOutcome.notEligible,
      (429, null): AttachOutcome.tooManyAttempts,
      (404, null): AttachOutcome.programmeOff,
      (401, null): AttachOutcome.needsSignIn,
      (400, null): AttachOutcome.failed,
      (500, null): AttachOutcome.failed,
    };
    for (final MapEntry(key: (status, code), value: outcome) in table.entries) {
      test('$status ${code ?? ''} → ${outcome.name}', () {
        expect(attachOutcomeFor(AuthApiException(status: status, code: code, message: 'x')), outcome);
      });
    }

    test('an unreachable host is unreachable', () {
      expect(attachOutcomeFor(AuthApiException.unreachable('no route')), AttachOutcome.unreachable);
    });
  });

  group('the request', () {
    test('posts the trimmed code with the session', () async {
      final client = _Client();
      final outcome = await ReferralApi(client: client, sessions: _Store('tok')).attach('  RAYN-7KQ2XM ');
      expect(outcome, AttachOutcome.applied);
      final (path, body, bearer) = client.calls.single;
      expect(path, '/api/public/account/referral/attach');
      expect(body, {'code': 'RAYN-7KQ2XM'});
      expect(bearer, 'tok');
    });

    test('no session: nothing is sent', () async {
      final client = _Client();
      expect(
        await ReferralApi(client: client, sessions: _Store(null)).attach('RAYN-7KQ2XM'),
        AttachOutcome.needsSignIn,
      );
      expect(client.calls, isEmpty);
    });
  });

  group('the sheet', () {
    Future<ProviderContainer> pump(WidgetTester tester, _Client client) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final container = ProviderContainer(
        overrides: [
          translationsProvider.overrideWith((ref) => AppLocale.en.buildSync()),
          referralApiProvider.overrideWithValue(ReferralApi(client: client, sessions: _Store('tok'))),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ToastificationWrapper(
            child: MaterialApp(
              theme: ThemeData(brightness: Brightness.light, extensions: const [RaynPalette.light]),
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => ref.watch(translationsProvider).hasValue
                      ? const InviteCodeEntryButton()
                      : const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return container;
    }

    Future<void> enter(WidgetTester tester, String code) async {
      await tester.tap(find.text('Have an invite code?'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('invite-code-entry')), code);
      await tester.tap(find.widgetWithText(FilledButton, 'Apply'));
      await tester.pumpAndSettle();
    }

    testWidgets('a refused code keeps the sheet open with the reason', (tester) async {
      await pump(
        tester,
        _Client(
          error: const AuthApiException(status: 400, code: 'OWN_REFERRAL_CODE', message: 'x'),
        ),
      );
      await enter(tester, 'RAYN-7KQ2XM');
      expect(find.text("You can't use your own code."), findsOneWidget);
      expect(find.text('Have an invite code?'), findsOneWidget);
    });

    testWidgets('an applied code closes it and the option goes away', (tester) async {
      final container = await pump(tester, _Client());
      await enter(tester, 'RAYN-7KQ2XM');
      expect(container.read(inviteCodeEntryHiddenProvider), isTrue);
      expect(find.text('Have an invite code?'), findsNothing);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('the programme being off (404) hides the option', (tester) async {
      final container = await pump(tester, _Client(error: const AuthApiException(status: 404, message: 'x')));
      await enter(tester, 'RAYN-7KQ2XM');
      expect(container.read(inviteCodeEntryHiddenProvider), isTrue);
      expect(find.text('Have an invite code?'), findsNothing);
      await tester.pump(const Duration(seconds: 10));
    });
  });
}

class _Client extends AuthApiClient {
  _Client({this.error}) : super(baseUrl: 'https://test.invalid', userAgent: 'test');

  final AuthApiException? error;
  final List<(String, Map<String, dynamic>, String?)> calls = [];

  @override
  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> body, {String? bearer}) async {
    calls.add((path, body, bearer));
    if (error != null) throw error!;
    return const {'status': 'applied'};
  }
}

class _Store extends SessionTokenStore {
  _Store(this._token) : super(const FlutterSecureStorage());

  final String? _token;

  @override
  Future<String?> read() async => _token;
}
