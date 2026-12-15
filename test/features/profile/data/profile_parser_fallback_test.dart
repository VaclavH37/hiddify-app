import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/model/app_info_entity.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/features/connection/clock/model/clock_skew.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/profile/model/hub_reachability.dart';
import 'package:hiddify/features/profile/model/hub_tier.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../support/rayn_link_fixture.dart';

String _raynLink(String url) => mintRaynLink(url);

/// The MW subscription API's token-expired envelope (HTTP 200 body).
const _expiredEnvelope = '{"success":false,"error_code":4010,"message":"Subscription token expired"}';

void main() {
  setUp(useTestSecret);
  tearDown(useEmbeddedKey);

  group('extractFallback', () {
    test('returns null when `fallback-url` header is absent', () {
      expect(ProfileParser.extractFallback(const {}), isNull);
      expect(ProfileParser.extractFallback(const {'content-type': 'application/json'}), isNull);
    });

    test('returns null on empty / whitespace header', () {
      expect(ProfileParser.extractFallback(const {'fallback-url': ''}), isNull);
      expect(ProfileParser.extractFallback(const {'fallback-url': '   '}), isNull);
    });

    test('returns null when value is non-rayn https URL', () {
      expect(ProfileParser.extractFallback(const {'fallback-url': 'https://malicious.example.com/sub'}), isNull);
    });

    test('returns null on rayn:// without /import/ prefix', () {
      expect(ProfileParser.extractFallback(const {'fallback-url': 'rayn://something/abc'}), isNull);
    });

    test('returns null on rayn://import/ with empty token', () {
      expect(ProfileParser.extractFallback(const {'fallback-url': 'rayn://import/'}), isNull);
    });

    test('returns null when the rayn://import/<token> ciphertext is garbage', () {
      expect(ProfileParser.extractFallback(const {'fallback-url': 'rayn://import/not_a_real_token_x'}), isNull);
    });

    test('returns decrypted url and full rayn:// link when header is valid', () {
      const url = 'https://api.example.com/sub/abc?x=1';
      final link = _raynLink(url);

      final result = ProfileParser.extractFallback({'fallback-url': link});

      expect(result, isNotNull);
      expect(result!.url, url);
      expect(result.sourceToken, link);
    });

    test('trims surrounding whitespace before parsing', () {
      const url = 'https://api.example.com/sub';
      final link = _raynLink(url);

      final result = ProfileParser.extractFallback({'fallback-url': '  $link  '});

      expect(result, isNotNull);
      expect(result!.url, url);
      expect(result.sourceToken, link);
    });

    test('takes first element when header is a multi-value list', () {
      const url = 'https://api.example.com/sub';
      final link = _raynLink(url);

      final result = ProfileParser.extractFallback({
        'fallback-url': [link, 'rayn://import/ignored_second_value'],
      });

      expect(result, isNotNull);
      expect(result!.url, url);
      expect(result.sourceToken, link);
    });

    test('returns null when multi-value list is empty', () {
      expect(ProfileParser.extractFallback({'fallback-url': const <String>[]}), isNull);
    });

    test('returns null when value is an unsupported type', () {
      expect(ProfileParser.extractFallback(const {'fallback-url': 42}), isNull);
      expect(ProfileParser.extractFallback(const {'fallback-url': null}), isNull);
    });

    test('rejects fallback when the underlying decrypt fails (different secret)', () {
      final link = mintRaynLink('https://api.example.com/sub', secret: 'a-different-secret');
      expect(ProfileParser.extractFallback({'fallback-url': link}), isNull);
    });

    test('rejects an envelope version this build cannot open', () {
      final link = mintRaynLink('https://api.example.com/sub', version: 0x03);
      expect(ProfileParser.extractFallback({'fallback-url': link}), isNull);
    });
  });

  group('invite code', () {
    // MW-REFERRAL-CODE-CLIENT-HANDOVER.md: two headers on a config, both or
    // neither, read from the response only, and never into populatedHeaders.
    late ProviderContainer container;
    late Ref ref;

    setUp(() async {
      container = ProviderContainer(overrides: [appInfoProvider.overrideWith(_FakeAppInfo.new)]);
      ref = container.read(_dummyRefProvider);
      await container.read(appInfoProvider.future);
    });

    tearDown(() => container.dispose());

    RemoteProfileEntity entity() => RemoteProfileEntity(
      id: 'test-id',
      active: true,
      name: 'test',
      url: 'https://primary.example.com/sub',
      lastUpdate: DateTime(2020),
    );

    const pairHeaders = {
      'subscription-referral-code': 'RAYN-7KQ2XM',
      'subscription-referral-link': 'https://www.raynlabs.io/r/RAYN-7KQ2XM',
      'subscription-account-id': '74550193-125B-48ca-9715-f25bb4c8490f',
    };

    test('a config carrying the pair reports it, with the account it names', () async {
      final parser = ProfileParser(
        ref: ref,
        httpClient: _FakeHttpClient(steps: [_FakeStep.ok(headers: pairHeaders)]),
      );
      final parsed = (await parser.updateRemote(rp: entity()).run()).getOrElse((l) => fail('expected Right, got $l'));
      expect(parsed.referral, isNotNull);
      expect(parsed.referral!.pair?.code, 'RAYN-7KQ2XM');
      expect(parsed.referral!.pair?.link, 'https://www.raynlabs.io/r/RAYN-7KQ2XM');
      expect(parsed.referral!.accountId, '74550193-125b-48ca-9715-f25bb4c8490f');
    });

    test('a config without it reports a config with no pair: one miss', () async {
      final parser = ProfileParser(
        ref: ref,
        httpClient: _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]),
      );
      final parsed = (await parser.updateRemote(rp: entity()).run()).getOrElse((l) => fail('expected Right, got $l'));
      expect(parsed.referral, isNotNull);
      expect(parsed.referral!.pair, isNull);
    });

    test('a first import reports it too', () async {
      final parser = ProfileParser(
        ref: ref,
        httpClient: _FakeHttpClient(steps: [_FakeStep.ok(headers: pairHeaders)]),
      );
      final parsed =
          (await parser.addRemote(id: 'new-id', url: 'https://primary.example.com/sub', userOverride: null).run())
              .getOrElse((l) => fail('expected Right, got $l'));
      expect(parsed.referral?.pair?.code, 'RAYN-7KQ2XM');
    });

    test('it never reaches populatedHeaders', () async {
      final parser = ProfileParser(
        ref: ref,
        httpClient: _FakeHttpClient(steps: [_FakeStep.ok(headers: pairHeaders)]),
      );
      final parsed = (await parser.updateRemote(rp: entity()).run()).getOrElse((l) => fail('expected Right, got $l'));
      expect(parsed.entry.populatedHeaders.value, isNot(contains('referral')));
      expect(parsed.entry.populatedHeaders.value, isNot(contains('RAYN-7KQ2XM')));
    });

    test('an account verdict is not a config, so it reports nothing at all', () async {
      final parser = ProfileParser(
        ref: ref,
        httpClient: _FakeHttpClient(
          steps: [_FakeStep.ok(headers: pairHeaders, body: _expiredEnvelope)],
        ),
      );
      final result = await parser.updateRemote(rp: entity()).run();
      expect(result.isLeft(), isTrue);
    });

    test('the covert 404 reports nothing at all', () async {
      final parser = ProfileParser(
        ref: ref,
        httpClient: _FakeHttpClient(steps: [_FakeStep.status(404, 'Not Found', headers: pairHeaders)]),
      );
      final result = await parser.updateRemote(rp: entity()).run();
      expect(result.isLeft(), isTrue);
    });

    test('a pair written into the body is ignored: only the response headers count', () async {
      const body =
          '#subscription-referral-code: RAYN-7KQ2XM\n#subscription-referral-link: https://www.raynlabs.io/r/RAYN-7KQ2XM';
      final parser = ProfileParser(
        ref: ref,
        httpClient: _FakeHttpClient(
          steps: [_FakeStep.ok(headers: {}, body: body)],
        ),
      );
      final result = await parser.updateRemote(rp: entity()).run();
      result.fold((_) {}, (parsed) => expect(parsed.referral?.pair, isNull));
    });

    test('an offline update fetched nothing, so it reports nothing', () {
      final parsed = ProfileParser(
        ref: ref,
        httpClient: _FakeHttpClient(steps: const []),
      ).offlineUpdate(profile: entity(), content: '').getOrElse((l) => fail('expected Right, got $l'));
      expect(parsed.referral, isNull);
    });
  });

  group('reachability signal', () {
    late ProviderContainer container;
    late Ref ref;

    setUp(() async {
      container = ProviderContainer(overrides: [appInfoProvider.overrideWith(_FakeAppInfo.new)]);
      ref = container.read(_dummyRefProvider);
      // `_downloadProfile` reads `appInfoProvider.requireValue` synchronously
      // for the User-Agent header; resolve it first so the read succeeds.
      await container.read(appInfoProvider.future);
    });

    tearDown(() => container.dispose());

    RemoteProfileEntity entity() => RemoteProfileEntity(
      id: 'test-id',
      active: true,
      name: 'test',
      url: 'https://primary.example.com/sub',
      lastUpdate: DateTime(2020),
    );

    test('unreachable rides the request, THROUGH the tunnel', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.updateRemote(rp: entity(), signal: HubSignal.unreachable).run();

      expect(fake.sentHeaders.single?[hubSignalHeader], 'unreachable');
      // Not the direct leg. By the time this is sent the client has ALREADY
      // switched to the standby hub, so the tunnel is the path that works —
      // an earlier design forced this direct, which is now exactly wrong.
      expect(fake.sentDirectOnly.single, isFalse);
    });

    test('recovered rides the request the same way', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.updateRemote(rp: entity(), signal: HubSignal.recovered).run();

      expect(fake.sentHeaders.single?[hubSignalHeader], 'recovered');
      expect(fake.sentDirectOnly.single, isFalse);
    });

    test('an ordinary refresh sends no signal header at all', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.updateRemote(rp: entity()).run();

      expect(fake.sentHeaders.single, isNull);
      expect(fake.sentDirectOnly.single, isFalse);
    });
  });

  group('failure-rate counters', () {
    late ProviderContainer container;
    late Ref ref;

    setUp(() async {
      container = ProviderContainer(overrides: [appInfoProvider.overrideWith(_FakeAppInfo.new)]);
      ref = container.read(_dummyRefProvider);
      await container.read(appInfoProvider.future);
    });

    tearDown(() => container.dispose());

    RemoteProfileEntity entity() => RemoteProfileEntity(
      id: 'test-id',
      active: true,
      name: 'test',
      url: 'https://primary.example.com/sub',
      lastUpdate: DateTime(2020),
    );

    test('sends both counters when there is a window to report', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.updateRemote(rp: entity(), counters: (checks: 7, failures: 3)).run();

      expect(fake.sentHeaders.single?[hubChecksHeader], '7');
      expect(fake.sentHeaders.single?[hubFailuresHeader], '3');
    });

    test('sends NEITHER counter when no checks were made', () async {
      // A window of zero observations is not a measurement; sending it would
      // put a meaningless denominator into the middleware's aggregation.
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.updateRemote(rp: entity(), counters: (checks: 0, failures: 0)).run();

      expect(fake.sentHeaders.single?[hubChecksHeader], isNull);
      expect(fake.sentHeaders.single?[hubFailuresHeader], isNull);
    });

    test('reports a window with no failures, which is the healthy case', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.updateRemote(rp: entity(), counters: (checks: 4, failures: 0)).run();

      expect(fake.sentHeaders.single?[hubChecksHeader], '4');
      expect(fake.sentHeaders.single?[hubFailuresHeader], '0');
    });

    test('rides alongside a signal without displacing it', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.updateRemote(rp: entity(), signal: HubSignal.unreachable, counters: (checks: 2, failures: 2)).run();

      expect(fake.sentHeaders.single?[hubSignalHeader], 'unreachable');
      expect(fake.sentHeaders.single?[hubChecksHeader], '2');
    });

    test('an ordinary refresh with no counters sends no counter headers', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.updateRemote(rp: entity()).run();

      expect(fake.sentHeaders.single, isNull);
    });

    test('the window survives a fallback-host failover and is sent on both attempts', () async {
      // The delivery is only settled on success, so the backlog must still be
      // attached when the primary middleware host fails and we try the backup.
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.networkError(),
          _FakeStep.ok(headers: {}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser
          .updateRemote(
            rp: entity().copyWith(
              fallbackUrl: 'https://fallback.example.com/sub',
              fallbackSourceToken: _raynLink('https://fallback.example.com/sub'),
            ),
            counters: (checks: 9, failures: 5),
          )
          .run();

      expect(fake.sentHeaders.every((h) => h?[hubChecksHeader] == '9'), isTrue);
    });
  });

  group('fetchStandbyConfig', () {
    late ProviderContainer container;
    late Ref ref;

    setUp(() async {
      container = ProviderContainer(overrides: [appInfoProvider.overrideWith(_FakeAppInfo.new)]);
      ref = container.read(_dummyRefProvider);
      await container.read(appInfoProvider.future);
    });

    tearDown(() => container.dispose());

    RemoteProfileEntity entity() => RemoteProfileEntity(
      id: 'test-id',
      active: true,
      name: 'test',
      url: 'https://primary.example.com/sub',
      lastUpdate: DateTime(2020),
    );

    test('asks for the standby tier and returns the body', () async {
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'subscription-hub-tier': 'standby'}, body: 'standby-config'),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.fetchStandbyConfig(rp: entity()).run();

      expect(fake.sentHeaders.single?[hubTierRequestHeader], 'standby');
      expect(result.getOrElse((_) => 'FAILED'), 'standby-config');
    });

    test('goes through the tunnel like any other refresh', () async {
      // The opposite of the `unreachable` signal: this is routine cache
      // maintenance on a healthy link, not an escape from a dead one.
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'subscription-hub-tier': 'standby'}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      await parser.fetchStandbyConfig(rp: entity()).run();

      expect(fake.sentDirectOnly.single, isFalse);
      expect(fake.sentHeaders.single?[hubSignalHeader], isNull);
    });

    test('REJECTS a response the middleware answered with the primary tier', () async {
      // Sealing a primary config into the standby slot is worse than having no
      // cache: failover would swap primary for primary, restart the core, and
      // change nothing while appearing to work.
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'subscription-hub-tier': 'primary'}, body: 'primary-config'),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.fetchStandbyConfig(rp: entity()).run();

      expect(result.isLeft(), isTrue);
    });

    test('REJECTS a response with no tier header — an older middleware', () async {
      final fake = _FakeHttpClient(
        steps: [_FakeStep.ok(headers: {}, body: 'primary-config')],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.fetchStandbyConfig(rp: entity()).run();

      expect(result.isLeft(), isTrue);
    });

    test('fails over to the fallback middleware host, still asking for standby', () async {
      // A standby fetch that cannot fail over is a single point of failure in
      // exactly the scenario the standby config exists for.
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.networkError(),
          _FakeStep.ok(headers: {'subscription-hub-tier': 'standby'}, body: 'standby-config'),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser
          .fetchStandbyConfig(
            rp: entity().copyWith(
              fallbackUrl: 'https://fallback.example.com/sub',
              fallbackSourceToken: _raynLink('https://fallback.example.com/sub'),
            ),
          )
          .run();

      expect(fake.calledUrls, ['https://primary.example.com/sub', 'https://fallback.example.com/sub']);
      expect(fake.sentHeaders.every((h) => h?[hubTierRequestHeader] == 'standby'), isTrue);
      expect(result.getOrElse((_) => 'FAILED'), 'standby-config');
    });
  });

  group('updateRemote failover', () {
    late Directory tempDir;
    late ProviderContainer container;
    late Ref ref;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('fallback_test_');
      container = ProviderContainer(overrides: [appInfoProvider.overrideWith(_FakeAppInfo.new)]);
      ref = container.read(_dummyRefProvider);
      // `_downloadProfile` reads `appInfoProvider.requireValue` synchronously
      // for the User-Agent header; resolve it first so the read succeeds.
      await container.read(appInfoProvider.future);
    });

    tearDown(() {
      container.dispose();
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    // A real primary token by default, as every installed profile has one. With
    // it null, a fallback answer's token compared equal to the stored one and
    // the stuck-on-the-fallback rewrite could not happen in a test.
    RemoteProfileEntity buildEntity({
      String url = 'https://primary.example.com/sub',
      String? sourceToken,
      String? fallbackUrl,
      String? fallbackSourceToken,
    }) => RemoteProfileEntity(
      id: 'test-id',
      active: true,
      name: 'test',
      url: url,
      sourceToken: sourceToken ?? _raynLink(url),
      lastUpdate: DateTime(2020),
      fallbackUrl: fallbackUrl,
      fallbackSourceToken: fallbackSourceToken,
    );

    test('primary succeeds → fallback never attempted', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(fallbackUrl: 'https://fallback.example.com/sub')).run();

      expect(result.isRight(), isTrue);
      expect(fake.callCount, 1);
      expect(fake.calledUrls, ['https://primary.example.com/sub']);
    });

    test('primary fails → fallback succeeds', () async {
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.networkError(),
          _FakeStep.ok(headers: {}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(fallbackUrl: 'https://fallback.example.com/sub')).run();

      expect(result.isRight(), isTrue);
      expect(fake.callCount, 2);
      expect(fake.calledUrls, ['https://primary.example.com/sub', 'https://fallback.example.com/sub']);
    });

    // The regression. One failed primary request used to adopt the fallback's
    // url and token as the primary, and the client never asked the primary
    // again: the backup middleware served those users from then on.
    group('a fallback answer never rewrites the stored URLs', () {
      const primaryUrl = 'https://primary.example.com/sub';
      const fallbackUrl = 'https://fallback.example.com/sub';
      late String primaryLink;
      late String fallbackLink;

      setUp(() {
        primaryLink = _raynLink(primaryUrl);
        fallbackLink = _raynLink(fallbackUrl);
      });

      RemoteProfileEntity stored() =>
          buildEntity(sourceToken: primaryLink, fallbackUrl: fallbackUrl, fallbackSourceToken: fallbackLink);

      void expectUnchanged(ParsedProfile parsed) {
        expect(parsed.entry.url.value, primaryUrl);
        expect(parsed.entry.sourceToken.value, primaryLink);
        expect(parsed.entry.fallbackUrl.value, fallbackUrl);
        expect(parsed.entry.fallbackSourceToken.value, fallbackLink);
      }

      test('the primary URL and token survive a failover', () async {
        final fake = _FakeHttpClient(
          steps: [
            _FakeStep.networkError(),
            _FakeStep.ok(headers: {}),
          ],
        );
        final parser = ProfileParser(ref: ref, httpClient: fake);

        final result = await parser.updateRemote(rp: stored()).run();

        expect(fake.calledUrls, [primaryUrl, fallbackUrl]);
        result.fold((l) => fail('expected Right, got $l'), expectUnchanged);
      });

      test('the next refresh asks the primary first again', () async {
        final first = await ProfileParser(
          ref: ref,
          httpClient: _FakeHttpClient(
            steps: [
              _FakeStep.networkError(),
              _FakeStep.ok(headers: {}),
            ],
          ),
        ).updateRemote(rp: stored()).run();
        final entry = first.getOrElse((l) => fail('expected Right, got $l')).entry;

        final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
        await ProfileParser(ref: ref, httpClient: fake)
            .updateRemote(
              rp: buildEntity(
                url: entry.url.value!,
                sourceToken: entry.sourceToken.value,
                fallbackUrl: entry.fallbackUrl.value,
                fallbackSourceToken: entry.fallbackSourceToken.value,
              ),
            )
            .run();

        expect(fake.calledUrls, [primaryUrl]);
      });

      test("a new-url the fallback leg follows is not adopted as the primary", () async {
        const renewedUrl = 'https://renewed.example.com/sub';
        final fake = _FakeHttpClient(
          steps: [
            _FakeStep.networkError(),
            _FakeStep.ok(headers: {'new-url': _raynLink(renewedUrl)}, body: _expiredEnvelope),
            _FakeStep.ok(headers: {}),
          ],
        );
        final parser = ProfileParser(ref: ref, httpClient: fake);

        final result = await parser.updateRemote(rp: stored()).run();

        // The renewal still serves this refresh...
        expect(fake.calledUrls, [primaryUrl, fallbackUrl, renewedUrl]);
        // ...but is not stored: the primary's own answer re-offers it next time.
        result.fold((l) => fail('expected Right, got $l'), expectUnchanged);
      });

      test("the fallback's own fallback-url header is not stored", () async {
        // Naming the primary is the harmful case: it would leave the client with
        // the primary twice and no fallback at all.
        final fake = _FakeHttpClient(
          steps: [
            _FakeStep.networkError(),
            _FakeStep.ok(headers: {'fallback-url': _raynLink(primaryUrl)}),
          ],
        );
        final parser = ProfileParser(ref: ref, httpClient: fake);

        final result = await parser.updateRemote(rp: stored()).run();

        result.fold((l) => fail('expected Right, got $l'), expectUnchanged);
      });

      test("the primary's own answer still rotates and updates the fallback", () async {
        const renewedUrl = 'https://renewed.example.com/sub';
        const newFallback = 'https://new-fallback.example.com/sub';
        final renewedLink = _raynLink(renewedUrl);
        final newFallbackLink = _raynLink(newFallback);
        final fake = _FakeHttpClient(
          steps: [
            _FakeStep.ok(headers: {'new-url': renewedLink}, body: _expiredEnvelope),
            _FakeStep.ok(headers: {'fallback-url': newFallbackLink}),
          ],
        );
        final parser = ProfileParser(ref: ref, httpClient: fake);

        final result = await parser.updateRemote(rp: stored()).run();

        result.fold((l) => fail('expected Right, got $l'), (parsed) {
          expect(parsed.entry.url.value, renewedUrl);
          expect(parsed.entry.sourceToken.value, renewedLink);
          expect(parsed.entry.fallbackUrl.value, newFallback);
          expect(parsed.entry.fallbackSourceToken.value, newFallbackLink);
        });
      });
    });

    test('primary fails → fallback fails → original primary failure surfaces', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.networkError(), _FakeStep.networkError()]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(fallbackUrl: 'https://fallback.example.com/sub')).run();

      expect(result.isLeft(), isTrue);
      expect(fake.callCount, 2);
      // Original primary failure surfaces — not the fallback's. Both are
      // ProfileUnexpectedFailure here, so we just confirm the type.
      result.fold((l) => expect(l, isA<ProfileFailure>()), (_) => fail('expected Left'));
    });

    test('primary fails → no fallback configured → primary failure surfaces', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.networkError()]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity()).run();

      expect(result.isLeft(), isTrue);
      expect(fake.callCount, 1);
    });

    test('cancellation during primary → fallback never attempted', () async {
      final fake = _FakeHttpClient(steps: [_FakeStep.cancelled()]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(fallbackUrl: 'https://fallback.example.com/sub')).run();

      expect(result.isLeft(), isTrue);
      expect(fake.callCount, 1);
      result.fold((l) => expect(l, isA<ProfileCancelByUserFailure>()), (_) => fail('expected Left'));
    });

    test('header absence preserves existing fallback', () async {
      const existingFallback = 'https://old-fallback.example.com/sub';
      final existingToken = _raynLink(existingFallback);
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser
          .updateRemote(
            rp: buildEntity(fallbackUrl: existingFallback, fallbackSourceToken: existingToken),
          )
          .run();

      expect(result.isRight(), isTrue);
      result.fold((_) => fail('expected Right'), (parsed) {
        expect(parsed.entry.fallbackUrl.value, existingFallback);
        expect(parsed.entry.fallbackSourceToken.value, existingToken);
      });
    });

    test('present fallback-url header populates the columns', () async {
      const newFallback = 'https://new-fallback.example.com/sub';
      final newLink = _raynLink(newFallback);
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'fallback-url': newLink}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity()).run();

      expect(result.isRight(), isTrue);
      result.fold((_) => fail('expected Right'), (parsed) {
        expect(parsed.entry.fallbackUrl.value, newFallback);
        expect(parsed.entry.fallbackSourceToken.value, newLink);
      });
    });

    test('a fallback-url for the SAME url does not rewrite the columns (§4)', () async {
      // The regression: the cryptolink string differs on every response because
      // the GCM nonce is random. Comparing raw links would rewrite both columns
      // on every single refresh.
      const existingFallback = 'https://fallback.example.com/sub';
      final storedLink = _raynLink(existingFallback);
      final freshLink = _raynLink(existingFallback);
      expect(freshLink, isNot(storedLink), reason: 'cryptolinks for the same URL are never equal (§4)');

      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'fallback-url': freshLink}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser
          .updateRemote(
            rp: buildEntity(fallbackUrl: existingFallback, fallbackSourceToken: storedLink),
          )
          .run();

      expect(result.isRight(), isTrue);
      result.fold((_) => fail('expected Right'), (parsed) {
        expect(parsed.entry.fallbackUrl.value, existingFallback);
        // The load-bearing assertion: with a raw-string comparison the stored
        // token would have been overwritten with `freshLink` on this refresh,
        // and on every refresh thereafter.
        expect(parsed.entry.fallbackSourceToken.value, storedLink);
        expect(parsed.entry.fallbackSourceToken.value, isNot(freshLink));
      });
    });
  });

  group('expired token handling', () {
    late Directory tempDir;
    late ProviderContainer container;
    late Ref ref;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('expired_test_');
      container = ProviderContainer(overrides: [appInfoProvider.overrideWith(_FakeAppInfo.new)]);
      ref = container.read(_dummyRefProvider);
      await container.read(appInfoProvider.future);
    });

    tearDown(() {
      container.dispose();
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    RemoteProfileEntity buildEntity({String? sourceToken, String? fallbackUrl}) => RemoteProfileEntity(
      id: 'test-id',
      active: true,
      name: 'test',
      url: 'https://primary.example.com/sub',
      lastUpdate: DateTime(2020),
      sourceToken: sourceToken,
      fallbackUrl: fallbackUrl,
    );

    test('addRemote follows new-url on a 4010 (renewed) and persists the renewed token', () async {
      const renewedUrl = 'https://renewed.example.com/sub';
      final renewedLink = _raynLink(renewedUrl);
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'new-url': renewedLink}, body: _expiredEnvelope),
          _FakeStep.ok(headers: {}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser
          .addRemote(
            id: 'id-1',
            url: 'https://primary.example.com/sub',
            userOverride: null,
            sourceToken: 'rayn://import/original',
          )
          .run();

      expect(result.isRight(), isTrue);
      result.fold((_) => fail('expected Right'), (parsed) {
        expect(parsed.entry.url.value, renewedUrl);
        expect(parsed.entry.sourceToken.value, renewedLink);
      });
      expect(fake.callCount, 2);
      expect(fake.calledUrls, ['https://primary.example.com/sub', renewedUrl]);
    });

    test('addRemote surfaces subscriptionExpired on a 4010 with no new-url', () async {
      final fake = _FakeHttpClient(
        steps: [_FakeStep.ok(headers: {}, body: _expiredEnvelope)],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser
          .addRemote(
            id: 'id-1',
            url: 'https://primary.example.com/sub',
            userOverride: null,
            sourceToken: 'rayn://import/original',
          )
          .run();

      expect(result.isLeft(), isTrue);
      result.fold((l) => expect(l, isA<ProfileSubscriptionExpiredFailure>()), (_) => fail('expected Left'));
      expect(fake.callCount, 1);
    });

    test('addRemote stops following after the hop cap and reports expired', () async {
      final links = List.generate(5, (i) => _raynLink('https://hop$i.example.com/sub'));
      final fake = _FakeHttpClient(
        steps: [
          for (final link in links) _FakeStep.ok(headers: {'new-url': link}, body: _expiredEnvelope),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser
          .addRemote(
            id: 'id-1',
            url: 'https://primary.example.com/sub',
            userOverride: null,
            sourceToken: 'rayn://import/original',
          )
          .run();

      expect(result.isLeft(), isTrue);
      result.fold((l) => expect(l, isA<ProfileSubscriptionExpiredFailure>()), (_) => fail('expected Left'));
      // initial download + 3 follows (the hop cap) = 4 downloads, terminal is 4010.
      expect(fake.callCount, 4);
    });

    test('updateRemote follows new-url on a 4010 and persists the renewed token', () async {
      const renewedUrl = 'https://renewed.example.com/sub';
      final renewedLink = _raynLink(renewedUrl);
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'new-url': renewedLink}, body: _expiredEnvelope),
          _FakeStep.ok(headers: {}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity()).run();

      expect(result.isRight(), isTrue);
      result.fold((_) => fail('expected Right'), (parsed) {
        expect(parsed.entry.url.value, renewedUrl);
        expect(parsed.entry.sourceToken.value, renewedLink);
      });
      expect(fake.callCount, 2);
    });

    test('updateRemote does not failover when the primary is expired', () async {
      final fake = _FakeHttpClient(
        steps: [_FakeStep.ok(headers: {}, body: _expiredEnvelope)],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(fallbackUrl: 'https://fallback.example.com/sub')).run();

      expect(result.isLeft(), isTrue);
      result.fold((l) => expect(l, isA<ProfileSubscriptionExpiredFailure>()), (_) => fail('expected Left'));
      expect(fake.callCount, 1);
    });

    test('updateRemote surfaces the renewal details on a 4011 and does not failover', () async {
      const body =
          '{"success":false,"error_code":4011,"code":"ACCOUNT_EXPIRED","account_status":"expired", '
          '"message":"Subscription expired","expires_at":1791968400,"billing_period":"monthly", '
          '"payment_provider":"app_store","manage_url":"https://apps.apple.com/account/subscriptions"}';
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'subscription-account-code': 'ACCOUNT_EXPIRED'}, body: body),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(fallbackUrl: 'https://fallback.example.com/sub')).run();

      expect(result.isLeft(), isTrue);
      result.fold((l) {
        expect(l, isA<ProfileSubscriptionExpiredFailure>());
        final details = (l as ProfileSubscriptionExpiredFailure).details;
        expect(details?.paymentProvider, 'app_store');
        expect(details?.billingPeriod, 'monthly');
        expect(details?.manageUrl, Uri.parse('https://apps.apple.com/account/subscriptions'));
        expect(details?.expiresAt, DateTime.fromMillisecondsSinceEpoch(1791968400 * 1000, isUtc: true));
      }, (_) => fail('expected Left'));
      expect(fake.callCount, 1, reason: 'an account verdict is never retried on the fallback host');
    });

    test('updateRemote surfaces accountUnavailable on a 4012 and does not failover', () async {
      const body =
          '{"success":false,"error_code":4012,"code":"ACCOUNT_SUSPENDED","account_status":"suspended", '
          '"message":"Subscription unavailable"}';
      final fake = _FakeHttpClient(
        steps: [_FakeStep.ok(headers: {}, body: body)],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(fallbackUrl: 'https://fallback.example.com/sub')).run();

      expect(result.isLeft(), isTrue);
      result.fold((l) {
        expect(l, isA<ProfileAccountUnavailableFailure>());
        expect((l as ProfileAccountUnavailableFailure).code, 'ACCOUNT_SUSPENDED');
      }, (_) => fail('expected Left'));
      expect(fake.callCount, 1);
    });

    test('a renewed 4010 whose new_url is only in the body is followed', () async {
      const renewedUrl = 'https://renewed.example.com/sub';
      final renewedLink = _raynLink(renewedUrl);
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(
            headers: {},
            body: '{"success":false,"error_code":4010,"message":"Subscription token expired","new_url":"$renewedLink"}',
          ),
          _FakeStep.ok(headers: {}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity()).run();

      expect(result.isRight(), isTrue);
      result.fold((_) => fail('expected Right'), (parsed) {
        expect(parsed.entry.url.value, renewedUrl);
        expect(parsed.entry.sourceToken.value, renewedLink);
      });
      expect(fake.calledUrls, ['https://primary.example.com/sub', renewedUrl]);
    });

    test('an HTTP 404 is a failed refresh, never an expired account (§8)', () async {
      const covert = '{"success":false,"error_code":404,"message":"Resource not found"}';
      final fake = _FakeHttpClient(steps: [_FakeStep.status(404, covert), _FakeStep.status(404, covert)]);
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(fallbackUrl: 'https://fallback.example.com/sub')).run();

      expect(result.isLeft(), isTrue);
      result.fold((l) {
        expect(l, isA<ProfileUnexpectedFailure>());
        expect(l, isNot(isA<ProfileSubscriptionExpiredFailure>()));
      }, (_) => fail('expected Left'));
      expect(fake.callCount, 2, reason: 'a host failure is retried on the fallback host');
    });

    test('a new-url pointing at the CURRENT url is not followed (§4)', () async {
      // Regression for the ciphertext-equality bug: the header re-encrypts the
      // same URL to a different string every time, so a string comparison would
      // "rotate" on every refresh and burn up to _maxRotationHops downloads.
      const currentUrl = 'https://primary.example.com/sub';
      final storedLink = _raynLink(currentUrl);
      final echoedLink = _raynLink(currentUrl);
      expect(echoedLink, isNot(storedLink), reason: 'cryptolinks for the same URL are never equal (§4)');

      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'new-url': echoedLink}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity(sourceToken: storedLink)).run();

      expect(result.isRight(), isTrue);
      expect(fake.callCount, 1, reason: 'the rotation must not be followed — exactly one download');
    });

    test('a new-url with an unreadable envelope version is not followed', () async {
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'new-url': mintRaynLink('https://migrated.example.com/sub', version: 0x03)}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity()).run();

      expect(result.isRight(), isTrue);
      expect(fake.callCount, 1);
    });

    test('a steady-state new-url on a valid config re-fetches and rotates', () async {
      const migratedUrl = 'https://migrated.example.com/sub';
      final migratedLink = _raynLink(migratedUrl);
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'new-url': migratedLink}),
          _FakeStep.ok(headers: {}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake);

      final result = await parser.updateRemote(rp: buildEntity()).run();

      expect(result.isRight(), isTrue);
      result.fold((_) => fail('expected Right'), (parsed) {
        expect(parsed.entry.url.value, migratedUrl);
        expect(parsed.entry.sourceToken.value, migratedLink);
      });
      expect(fake.callCount, 2);
    });
  });

  group('clock evidence', () {
    // The "device time is wrong" check reads every subscription response's
    // `Date`, error responses included: the covert 404 is our middleware too.
    late ProviderContainer container;
    late Ref ref;

    setUp(() async {
      container = ProviderContainer(overrides: [appInfoProvider.overrideWith(_FakeAppInfo.new)]);
      ref = container.read(_dummyRefProvider);
      await container.read(appInfoProvider.future);
    });

    tearDown(() => container.dispose());

    RemoteProfileEntity entity() => RemoteProfileEntity(
      id: 'test-id',
      active: true,
      name: 'test',
      url: 'https://primary.example.com/sub',
      lastUpdate: DateTime(2020),
    );

    // The middleware's clock, two minutes behind this device: the device is
    // two minutes fast, as on the phone that prompted the check.
    String serverDate() => HttpDate.format(DateTime.now().toUtc().subtract(const Duration(minutes: 2)));

    test('a subscription answer hands its Date over', () async {
      final sink = _RecordingClockSink();
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.ok(headers: {'date': serverDate()}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake, clockEvidence: sink);

      await parser.updateRemote(rp: entity()).run();

      final sample = sink.samples.single;
      expect(sample.skew.inSeconds, inInclusiveRange(119, 121));
    });

    test('so does an error answer', () async {
      final sink = _RecordingClockSink();
      final fake = _FakeHttpClient(
        steps: [
          _FakeStep.status(404, '', headers: {'date': serverDate()}),
        ],
      );
      final parser = ProfileParser(ref: ref, httpClient: fake, clockEvidence: sink);

      await parser.updateRemote(rp: entity()).run();

      expect(sink.samples.single.skew.inSeconds, inInclusiveRange(119, 121));
    });

    test('an answer without a Date says nothing', () async {
      final sink = _RecordingClockSink();
      final fake = _FakeHttpClient(steps: [_FakeStep.ok(headers: {})]);
      final parser = ProfileParser(ref: ref, httpClient: fake, clockEvidence: sink);

      await parser.updateRemote(rp: entity()).run();

      expect(sink.samples, isEmpty);
      expect(sink.certificateRejections, 0);
    });
  });
}

final _dummyRefProvider = Provider<Ref>((ref) => ref);

class _RecordingClockSink implements ClockEvidenceSink {
  final samples = <ClockSample>[];
  int certificateRejections = 0;

  @override
  void sample(ClockSample sample) => samples.add(sample);

  @override
  void certificateDatesRejected() => certificateRejections++;
}

class _FakeAppInfo extends AppInfo {
  @override
  Future<AppInfoEntity> build() async => const AppInfoEntity(
    name: 'Rayn',
    version: '1.0.0',
    buildNumber: '1',
    release: Release.general,
    operatingSystem: 'test',
    operatingSystemVersion: '1',
    environment: Environment.prod,
  );
}

class _FakeStep {
  _FakeStep._({this.headers, this.error, this.body = ''});
  factory _FakeStep.ok({required Map<String, dynamic> headers, String body = ''}) =>
      _FakeStep._(headers: headers, body: body);
  factory _FakeStep.networkError() => _FakeStep._(error: _NetworkErrorMarker());
  factory _FakeStep.cancelled() => _FakeStep._(error: _CancelMarker());

  /// A non-2xx answer, which dio raises as a bad-response exception before
  /// the parser ever sees the body — the middleware's covert 404.
  factory _FakeStep.status(int statusCode, String body, {Map<String, dynamic>? headers}) =>
      _FakeStep._(error: _StatusMarker(statusCode), body: body, headers: headers);

  final Map<String, dynamic>? headers;
  final Object? error;
  final String body;
}

class _NetworkErrorMarker {}

class _CancelMarker {}

class _StatusMarker {
  _StatusMarker(this.statusCode);
  final int statusCode;
}

class _FakeHttpClient extends DioHttpClient {
  _FakeHttpClient({required this.steps}) : super(timeout: const Duration(seconds: 1), userAgent: 'test', debug: false);

  final List<_FakeStep> steps;
  int callCount = 0;
  final List<String> calledUrls = [];

  /// Per-call record of the two arguments the reachability signal rides on, so a
  /// test can assert the wire contract rather than just the constant.
  final List<Map<String, String>?> sentHeaders = [];
  final List<bool> sentDirectOnly = [];

  @override
  Future<Response<String>> getText(
    String url, {
    CancelToken? cancelToken,
    String? userAgent,
    ({String username, String password})? credentials,
    bool proxyOnly = false,
    bool directOnly = false,
    Map<String, String>? extraHeaders,
  }) async {
    final idx = callCount;
    callCount++;
    calledUrls.add(url);
    sentHeaders.add(extraHeaders);
    sentDirectOnly.add(directOnly);
    if (idx >= steps.length) {
      throw StateError('unexpected extra subscription request: $url');
    }
    final step = steps[idx];
    if (step.error != null) {
      if (step.error is _CancelMarker) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: url),
          reason: 'cancelled',
        );
      }
      if (step.error case final _StatusMarker status) {
        final options = RequestOptions(path: url);
        throw DioException.badResponse(
          statusCode: status.statusCode,
          requestOptions: options,
          response: Response<String>(
            requestOptions: options,
            statusCode: status.statusCode,
            data: step.body,
            headers: Headers.fromMap({
              for (final e in (step.headers ?? const {}).entries) e.key: ['${e.value}'],
            }),
          ),
        );
      }
      throw DioException(
        requestOptions: RequestOptions(path: url),
        type: DioExceptionType.connectionError,
        message: 'fake network error',
      );
    }
    final headersMap = <String, List<String>>{};
    step.headers!.forEach((k, v) {
      if (v is List) {
        headersMap[k] = v.map((e) => e.toString()).toList();
      } else {
        headersMap[k] = [v.toString()];
      }
    });
    return Response<String>(
      requestOptions: RequestOptions(path: url),
      headers: Headers.fromMap(headersMap),
      statusCode: 200,
      data: step.body,
    );
  }

  @override
  Future<bool> isPortOpen(String host, int port, {Duration timeout = const Duration(seconds: 5)}) async => false;
}
