import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';
import 'package:hiddify/features/referral/model/referral_state.dart';

/// The hiding rule (C3–C6) and the middleware's test cases (§6, #2–#7).
void main() {
  const pair = ReferralPair(code: 'RAYN-7KQ2XM', link: 'https://www.raynlabs.io/r/RAYN-7KQ2XM');
  const account = '74550193-125b-48ca-9715-f25bb4c8490f';

  ReferralObservation config({ReferralPair? pair, String profile = 'p1', String? accountId = account}) =>
      (profileId: profile, accountId: accountId, pair: pair);

  ReferralState? run(List<ReferralObservation> configs, {ReferralState? from}) => configs.fold(from, nextReferralState);

  test('#2: the first config after paying has no pair, so nothing is shown', () {
    expect(run([config()]), isNull);
  });

  test('#3: the next one has it, so it is shown', () {
    final state = run([config(), config(pair: pair)]);
    expect(state?.pair, pair);
    expect(state?.misses, 0);
  });

  test('#4: one config without it keeps it', () {
    final state = run([config(pair: pair), config()]);
    expect(state?.pair, pair);
    expect(state?.misses, 1);
  });

  test('#5: a second config in a row without it hides it', () {
    expect(run([config(pair: pair), config(), config()]), isNull);
  });

  test('a pair between two misses starts the count again', () {
    final state = run([config(pair: pair), config(), config(pair: pair), config()]);
    expect(state?.misses, 1);
  });

  test('the link is always the latest one received (C6)', () {
    const moved = ReferralPair(code: 'RAYN-7KQ2XM', link: 'https://invite.example.org/RAYN-7KQ2XM');
    expect(run([config(pair: pair), config(pair: moved)])?.pair.link, moved.link);
  });

  test("another account's config never shows this account's code", () {
    final state = run([config(pair: pair), config(accountId: '00000000-0000-4000-8000-000000000001')]);
    expect(state, isNull);
  });

  test('another profile starts from nothing', () {
    expect(run([config(pair: pair), config(profile: 'p2')]), isNull);
  });

  test('a config that names no account is still this account', () {
    final state = run([config(pair: pair), config(accountId: null)]);
    expect(state?.misses, 1);
    expect(state?.accountId, account);
  });

  group('stored form', () {
    test('round-trips', () {
      final state = run([config(pair: pair), config()])!;
      expect(ReferralState.fromJson(state.toJson()), state);
    });

    test('anything unreadable is no state', () {
      for (final raw in <Object?>[
        null,
        'text',
        const <String, Object?>{},
        {'profileId': 'p1', 'code': 'RAYN-7KQ2XM'},
        {'profileId': 'p1', 'code': 'bad', 'link': 'https://www.raynlabs.io/r/bad'},
        {'profileId': '', 'code': pair.code, 'link': pair.link},
      ]) {
        expect(ReferralState.fromJson(raw), isNull, reason: '$raw');
      }
    });

    test('a corrupt miss count reads as none', () {
      final state = ReferralState.fromJson({'profileId': 'p1', 'code': pair.code, 'link': pair.link, 'misses': 9});
      expect(state?.misses, 0);
    });

    test('printing it never prints the code', () {
      expect('${run([config(pair: pair)])}', isNot(contains(pair.code)));
    });
  });

  group('referralSeenIn', () {
    test('reads the pair and the account id, lowercased', () {
      final seen = referralSeenIn({
        ReferralPair.codeHeader: pair.code,
        ReferralPair.linkHeader: pair.link,
        'subscription-account-id': ' 74550193-125B-48CA-9715-F25BB4C8490F ',
      });
      expect(seen.pair, pair);
      expect(seen.accountId, account);
    });

    test('no headers: no pair and no account', () {
      final seen = referralSeenIn(const {});
      expect(seen.pair, isNull);
      expect(seen.accountId, isNull);
    });
  });
}
