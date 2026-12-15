import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/features/referral/model/invite_message.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';

/// The shared text (referral handover §5; MW C8, C9).
/// Every other language keeps the `${code}` placeholder in its opening line:
/// test/core/localization/translations_complete_test.dart checks placeholders.
void main() {
  const pair = ReferralPair(code: 'RAYN-7KQ2XM', link: 'https://www.raynlabs.io/r/RAYN-7KQ2XM');
  final t = AppLocale.en.buildSync();

  String message([ReferralPair p = pair]) => inviteMessage(
    opening: t.referral.message.opening(code: p.code),
    or: t.referral.message.or,
    pair: p,
  );

  test('the handover text, line for line', () {
    expect(message().split('\n'), [
      'I use Rayn VPN. Sign up with my invite code RAYN-7KQ2XM',
      'App Store: https://apps.apple.com/app/id6798532578',
      'Google Play: https://play.google.com/store/apps/details?id=com.raynlabs.app&referrer=rayn_ref%3DRAYN-7KQ2XM',
      'Or: https://www.raynlabs.io/r/RAYN-7KQ2XM',
    ]);
  });

  test('it leads with the code', () {
    expect(message().split('\n').first, contains(pair.code));
  });

  test('the web link is used as received, never built from the code', () {
    const moved = ReferralPair(code: 'RAYN-7KQ2XM', link: 'https://invite.example.org/x/RAYN-7KQ2XM');
    expect(message(moved).split('\n').last, 'Or: https://invite.example.org/x/RAYN-7KQ2XM');
  });

  test("the Play referrer is the URL-encoded rayn_ref=<code>", () {
    final url = Uri.parse(playStoreInviteUrl('RAYN-ABCDEF'));
    expect(url.queryParameters['id'], 'com.raynlabs.app');
    expect(url.queryParameters['referrer'], 'rayn_ref=RAYN-ABCDEF');
    expect(Uri.splitQueryString(url.queryParameters['referrer']!), {'rayn_ref': 'RAYN-ABCDEF'});
  });
}
