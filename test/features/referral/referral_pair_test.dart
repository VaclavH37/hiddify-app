import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';

/// The middleware's checks (§2.3), re-applied before anything is shown (C2,
/// C12): both or neither, a well-formed code, and a plain https link that ends
/// in that code.
void main() {
  const code = 'RAYN-7KQ2XM';
  const link = 'https://www.raynlabs.io/r/RAYN-7KQ2XM';

  Map<String, dynamic> headers({Object? c = code, Object? l = link}) => {
    if (c != null) ReferralPair.codeHeader: c,
    if (l != null) ReferralPair.linkHeader: l,
  };

  test('both headers, valid: the pair', () {
    expect(referralPairFromHeaders(headers()), const ReferralPair(code: code, link: link));
  });

  test('the link is kept exactly as received', () {
    const moved = 'https://invite.example.org/a/b/RAYN-7KQ2XM';
    expect(referralPairFromHeaders(headers(l: moved))?.link, moved);
  });

  group('no pair', () {
    final cases = <String, Map<String, dynamic>>{
      'neither header': const {},
      'code only (a half pair)': headers(l: null),
      'link only (a half pair)': headers(c: null),
      'empty code': headers(c: ''),
      'lowercase code': headers(c: 'rayn-7kq2xm', l: 'https://www.raynlabs.io/r/rayn-7kq2xm'),
      'code with a 0': headers(c: 'RAYN-7KQ2X0', l: 'https://www.raynlabs.io/r/RAYN-7KQ2X0'),
      'code with an I': headers(c: 'RAYN-7KQ2XI', l: 'https://www.raynlabs.io/r/RAYN-7KQ2XI'),
      'code with an L': headers(c: 'RAYN-7KQ2XL', l: 'https://www.raynlabs.io/r/RAYN-7KQ2XL'),
      'code with an O': headers(c: 'RAYN-7KQ2XO', l: 'https://www.raynlabs.io/r/RAYN-7KQ2XO'),
      'code with a U': headers(c: 'RAYN-7KQ2XU', l: 'https://www.raynlabs.io/r/RAYN-7KQ2XU'),
      'code too short': headers(c: 'RAYN-7KQ2X', l: 'https://www.raynlabs.io/r/RAYN-7KQ2X'),
      'code too long': headers(c: 'RAYN-7KQ2XMM', l: 'https://www.raynlabs.io/r/RAYN-7KQ2XMM'),
      'wrong prefix': headers(c: 'RAIN-7KQ2XM', l: 'https://www.raynlabs.io/r/RAIN-7KQ2XM'),
      'http link': headers(l: 'http://www.raynlabs.io/r/RAYN-7KQ2XM'),
      'link with a query': headers(l: 'https://www.raynlabs.io/r/RAYN-7KQ2XM?x=1'),
      'link with a fragment': headers(l: 'https://www.raynlabs.io/r/RAYN-7KQ2XM#x'),
      'link with user info': headers(l: 'https://user@www.raynlabs.io/r/RAYN-7KQ2XM'),
      'link without a host': headers(l: 'https:///r/RAYN-7KQ2XM'),
      'link for another code': headers(l: 'https://www.raynlabs.io/r/RAYN-ABCDEF'),
      'link ending in more than the code': headers(l: 'https://www.raynlabs.io/r/XRAYN-7KQ2XM'),
      'link with a line break': headers(l: 'https://www.raynlabs.io/r/\nRAYN-7KQ2XM'),
      'link over 256 characters': headers(l: 'https://www.raynlabs.io/${'a' * 240}/RAYN-7KQ2XM'),
      'a repeated code header (a list)': headers(c: const [code, code]),
      'a repeated link header (a list)': headers(l: const [link, link]),
      'a non-string value': headers(c: 42),
    };
    for (final MapEntry(:key, :value) in cases.entries) {
      test(key, () => expect(referralPairFromHeaders(value), isNull));
    }
  });

  test('surrounding whitespace is not a different value', () {
    expect(referralPairFromHeaders(headers(c: ' $code ', l: ' $link ')), const ReferralPair(code: code, link: link));
  });

  test('printing a pair never prints the code or the link', () {
    final printed = '${const ReferralPair(code: code, link: link)}';
    expect(printed, isNot(contains(code)));
    expect(printed, isNot(contains('raynlabs')));
  });
}
