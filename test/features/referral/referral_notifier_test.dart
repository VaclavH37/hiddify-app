import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/auth/account/model/account_state.dart';
import 'package:hiddify/features/auth/account/notifier/account_state_notifier.dart';
import 'package:hiddify/features/profile/model/account_envelope.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/referral/data/referral_store.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';
import 'package:hiddify/features/referral/notifier/referral_notifier.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The code follows the active profile, survives a relaunch, and hides while
/// the account is blocked without being forgotten.
void main() {
  const pair = ReferralPair(code: 'RAYN-7KQ2XM', link: 'https://www.raynlabs.io/r/RAYN-7KQ2XM');
  const account = '74550193-125b-48ca-9715-f25bb4c8490f';

  RemoteProfileEntity profile(String id) => RemoteProfileEntity(
    id: id,
    active: true,
    name: id,
    url: 'https://sub.example.com/$id',
    lastUpdate: DateTime(2026),
  );

  late StreamController<ProfileEntity?> active;
  late _AccountState accountState;
  late ProviderContainer container;

  Future<void> start({Map<String, Object> stored = const {}, bool appStore = false}) async {
    SharedPreferences.setMockInitialValues(stored);
    active = StreamController<ProfileEntity?>.broadcast();
    accountState = _AccountState();
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWith((ref) => SharedPreferences.getInstance()),
        activeProfileProvider.overrideWith(() => _ActiveProfile(active.stream)),
        accountStateNotifierProvider.overrideWith(() => accountState),
        appStoreBuildProvider.overrideWithValue(appStore),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await active.close();
    });
    await container.read(sharedPreferencesProvider.future);
    // Keep them alive and listening for the whole test.
    container.listen(referralNotifierProvider, (_, _) {});
    container.listen(visibleReferralProvider, (_, _) {});
    container.listen(inviteEntryProvider, (_, _) {});
  }

  Future<void> activate(ProfileEntity? p) async {
    active.add(p);
    await pumpEventQueue();
  }

  ReferralNotifier notifier() => container.read(referralNotifierProvider.notifier);

  test('a config carrying the pair shows it for the active profile', () async {
    await start();
    await activate(profile('p1'));
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
    expect(container.read(visibleReferralProvider), pair);
  });

  test('a first import stores it before the profile is active, and shows it once it is', () async {
    await start();
    await activate(null);
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
    expect(container.read(visibleReferralProvider), isNull);
    await activate(profile('p1'));
    expect(container.read(visibleReferralProvider), pair);
  });

  test('another profile shows nothing; going back shows it again', () async {
    await start();
    await activate(profile('p1'));
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
    await activate(profile('p2'));
    expect(container.read(visibleReferralProvider), isNull);
    await activate(profile('p1'));
    expect(container.read(visibleReferralProvider), pair);
  });

  test('two configs in a row without it hide it', () async {
    await start();
    await activate(profile('p1'));
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: null));
    expect(container.read(visibleReferralProvider), pair, reason: 'one miss keeps it');
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: null));
    expect(container.read(visibleReferralProvider), isNull);
  });

  test('it survives a relaunch (offline, C5)', () async {
    await start();
    await activate(profile('p1'));
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(ReferralStore.key)!;
    container.dispose();
    await active.close();

    await start(stored: {ReferralStore.key: saved});
    await activate(profile('p1'));
    expect(container.read(visibleReferralProvider), pair);
  });

  test('a blocked account hides it without forgetting it', () async {
    await start();
    await activate(profile('p1'));
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
    accountState.set(AccountExpired(details: AccountExpiry.none, detectedAt: DateTime.utc(2026, 12)));
    expect(container.read(visibleReferralProvider), isNull);
    expect(container.read(referralNotifierProvider)?.misses, 0, reason: 'a verdict is not a miss (C4)');
    accountState.set(const AccountActive());
    expect(container.read(visibleReferralProvider), pair);
  });

  test('clear forgets it (logout, deletion)', () async {
    await start();
    await activate(profile('p1'));
    await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
    await notifier().clear();
    expect(container.read(visibleReferralProvider), isNull);
    expect((await SharedPreferences.getInstance()).getString(ReferralStore.key), isNull);
  });

  // Settings → Invite friends is also where free months are claimed on iOS
  // (owner, 2026-12-16), replacing an always-visible "Claim a free month" row.
  group('the Settings entry', () {
    for (final appStore in [false, true]) {
      final build = appStore ? 'App Store' : 'other';

      test('$build build: only for an account with a code on file', () async {
        await start(appStore: appStore);
        await activate(profile('p1'));
        expect(container.read(inviteEntryProvider), isFalse, reason: 'never had a code: nothing to share or claim');
        await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
        expect(container.read(inviteEntryProvider), isTrue);
      });

      test('$build build: two configs without the code remove it', () async {
        await start(appStore: appStore);
        await activate(profile('p1'));
        await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
        await notifier().observeConfig((profileId: 'p1', accountId: account, pair: null));
        await notifier().observeConfig((profileId: 'p1', accountId: account, pair: null));
        expect(container.read(inviteEntryProvider), isFalse);
      });

      test('$build build: logout removes it', () async {
        await start(appStore: appStore);
        await activate(profile('p1'));
        await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
        await notifier().clear();
        expect(container.read(inviteEntryProvider), isFalse);
      });
    }

    test('App Store build: a lapsed referrer keeps it, to claim free months, but has nothing to share', () async {
      await start(appStore: true);
      await activate(profile('p1'));
      await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
      accountState.set(AccountExpired(details: AccountExpiry.none, detectedAt: DateTime.utc(2026, 12)));
      expect(container.read(inviteEntryProvider), isTrue);
      expect(container.read(visibleReferralProvider), isNull);
    });

    test(
      'other builds: a lapsed account loses it, since Play rewards need no claim; renewing brings it back',
      () async {
        await start();
        await activate(profile('p1'));
        await notifier().observeConfig((profileId: 'p1', accountId: account, pair: pair));
        accountState.set(AccountExpired(details: AccountExpiry.none, detectedAt: DateTime.utc(2026, 12)));
        expect(container.read(inviteEntryProvider), isFalse);
        accountState.set(const AccountActive());
        expect(container.read(inviteEntryProvider), isTrue);
      },
    );
  });
}

class _ActiveProfile extends ActiveProfile {
  _ActiveProfile(this.stream);

  final Stream<ProfileEntity?> stream;

  @override
  Stream<ProfileEntity?> build() => stream;
}

class _AccountState extends AccountStateNotifier {
  @override
  AccountState build() => const AccountActive();

  // ignore: use_setters_to_change_properties
  void set(AccountState next) => state = next;
}
