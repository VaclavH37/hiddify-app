import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:uuid/uuid.dart';

void main() {
  const validBaseUrl = "https://example.com/configurations/user1/filename.yaml";
  const validExtendedUrl = "https://example.com/configurations/user1/filename.yaml?test#b";
  const validSupportUrl = "https://example.com/support";

  group("parse", () {
    test("Should use filename in url with no headers and fragment", () {
      final profile = ProfileParser.parse(
        content: '',
        profile: ProfileEntity.remote(
          id: const Uuid().v4(),
          active: true,
          name: '',
          url: validBaseUrl,
          lastUpdate: DateTime.now(),
        ),
      );
      expect(profile.isRight(), true);
      profile.match((l) {}, (r) {
        expect(r is RemoteProfileEntity, true);
        r.map(
          remote: (rp) {
            expect(rp.name, equals("filename"));
            expect(rp.url, equals(validBaseUrl));
            expect(rp.options, isNull);
            expect(rp.subInfo, isNull);
          },
          local: (lp) {},
        );
      });
    });

    test("Should use fragment in url with no headers", () {
      final profile = ProfileParser.parse(
        content: '',
        profile: ProfileEntity.remote(
          id: const Uuid().v4(),
          active: true,
          name: '',
          url: validExtendedUrl,
          lastUpdate: DateTime.now(),
        ),
      );
      expect(profile.isRight(), true);
      profile.match((l) {}, (r) {
        expect(r is RemoteProfileEntity, true);
        r.map(
          remote: (rp) {
            expect(rp.name, equals("b"));
            expect(rp.url, equals(validExtendedUrl));
            expect(rp.options, isNull);
            expect(rp.subInfo, isNull);
          },
          local: (lp) {},
        );
      });
    });

    test("Should use base64 title in headers", () {
      final headers = <String, List<String>>{
        "profile-title": ["base64:ZXhhbXBsZVRpdGxl"],
        "profile-update-interval": ["1"],
        "connection-test-url": [validBaseUrl],
        "remote-dns-address": [validBaseUrl],
        "subscription-userinfo": ["upload=0;download=1024;total=10240.5;expire=1704054600.55"],
        "profile-web-page-url": [validBaseUrl],
        "support-url": [validSupportUrl],
      };
      // This fix occurs in the _downloadProfile method within ProfileParser, and the fixed headers are passed to populateHeaders
      final fixedHeaders = headers.map((key, value) {
        if (value.length == 1) return MapEntry(key, value.first);
        return MapEntry(key, value);
      });
      final allHeaders = ProfileParser.populateHeaders(content: '', remoteHeaders: fixedHeaders);
      expect(allHeaders.isRight(), true);
      allHeaders.match((l) {}, (r) {
        final profile = ProfileParser.parse(
          content: '',
          profile: ProfileEntity.remote(
            id: const Uuid().v4(),
            active: true,
            name: '',
            url: validExtendedUrl,
            lastUpdate: DateTime.now(),
            populatedHeaders: r,
          ),
        );
        expect(profile.isRight(), true);
        profile.match((l) {}, (r) {
          expect(r is RemoteProfileEntity, true);
          r.map(
            remote: (rp) {
              expect(rp.name, equals("exampleTitle"));
              expect(rp.url, equals(validExtendedUrl));
              expect(rp.options, equals(const ProfileOptions(updateInterval: Duration(hours: 1))));
              expect(
                rp.subInfo,
                equals(
                  SubscriptionInfo(
                    upload: 0,
                    download: 1024,
                    total: 10240,
                    expire: DateTime.fromMillisecondsSinceEpoch(1704054600 * 1000),
                    webPageUrl: validBaseUrl,
                    supportUrl: validSupportUrl,
                  ),
                ),
              );
            },
            local: (lp) {},
          );
        });
      });
    });

    test("Should use infinite when given 0 for subscription properties", () {
      final headers = <String, List<String>>{
        "profile-title": ["title"],
        "profile-update-interval": ["1"],
        "subscription-userinfo": ["upload=0;download=1024;total=0;expire=0"],
        "profile-web-page-url": [validBaseUrl],
        "support-url": [validSupportUrl],
      };
      // This fix occurs in the _downloadProfile method within ProfileParser, and the fixed headers are passed to populateHeaders
      final fixedHeaders = headers.map((key, value) {
        if (value.length == 1) return MapEntry(key, value.first);
        return MapEntry(key, value);
      });
      final allHeaders = ProfileParser.populateHeaders(content: '', remoteHeaders: fixedHeaders);
      expect(allHeaders.isRight(), true);
      allHeaders.match((l) {}, (r) {
        final profile = ProfileParser.parse(
          content: '',
          profile: RemoteProfileEntity(
            id: const Uuid().v4(),
            active: true,
            name: '',
            url: validBaseUrl,
            lastUpdate: DateTime.now(),
            populatedHeaders: r,
          ),
        );
        expect(profile.isRight(), true);
        profile.match((l) {}, (r) {
          expect(r is RemoteProfileEntity, true);
          r.map(
            remote: (rp) {
              expect(rp.subInfo, isNotNull);
              expect(rp.subInfo!.total, equals(ProfileParser.infiniteTrafficThreshold + 1));
              expect(
                rp.subInfo!.expire,
                equals(DateTime.fromMillisecondsSinceEpoch(ProfileParser.infiniteTimeThreshold * 1000)),
              );
            },
            local: (lp) {},
          );
        });
      });
    });

    test("Should parse subscription-refill-date into refillDate", () {
      final headers = <String, List<String>>{
        "profile-title": ["title"],
        "subscription-userinfo": ["upload=0;download=1024;total=10240;expire=1704054600"],
        "subscription-refill-date": ["1782864600"],
      };
      final fixedHeaders = headers.map((key, value) {
        if (value.length == 1) return MapEntry(key, value.first);
        return MapEntry(key, value);
      });
      final allHeaders = ProfileParser.populateHeaders(content: '', remoteHeaders: fixedHeaders);
      expect(allHeaders.isRight(), true);
      allHeaders.match((l) {}, (r) {
        final profile = ProfileParser.parse(
          content: '',
          profile: RemoteProfileEntity(
            id: const Uuid().v4(),
            active: true,
            name: '',
            url: validBaseUrl,
            lastUpdate: DateTime.now(),
            populatedHeaders: r,
          ),
        );
        expect(profile.isRight(), true);
        profile.match((l) {}, (r) {
          r.map(
            remote: (rp) {
              expect(rp.subInfo, isNotNull);
              expect(
                rp.subInfo!.refillDate,
                equals(DateTime.fromMillisecondsSinceEpoch(1782864600 * 1000)),
              );
            },
            local: (lp) {},
          );
        });
      });
    });

    test("Should leave refillDate null when subscription-refill-date is 0 or absent", () {
      for (final refill in <String?>["0", null]) {
        final headers = <String, List<String>>{
          "profile-title": ["title"],
          "subscription-userinfo": ["upload=0;download=1024;total=10240;expire=1704054600"],
          if (refill != null) "subscription-refill-date": [refill],
        };
        final fixedHeaders = headers.map((key, value) {
          if (value.length == 1) return MapEntry(key, value.first);
          return MapEntry(key, value);
        });
        final allHeaders = ProfileParser.populateHeaders(content: '', remoteHeaders: fixedHeaders);
        allHeaders.match((l) {}, (r) {
          final profile = ProfileParser.parse(
            content: '',
            profile: RemoteProfileEntity(
              id: const Uuid().v4(),
              active: true,
              name: '',
              url: validBaseUrl,
              lastUpdate: DateTime.now(),
              populatedHeaders: r,
            ),
          );
          profile.match((l) {}, (r) {
            r.map(
              remote: (rp) {
                expect(rp.subInfo, isNotNull);
                expect(rp.subInfo!.refillDate, isNull);
              },
              local: (lp) {},
            );
          });
        });
      }
    });
  });

  /// Parses a profile whose headers are [headers], as a download hands them on
  /// (one value per header). Fails the test if the parse itself fails.
  RemoteProfileEntity parseWithHeaders(Map<String, String> headers) {
    final populated = ProfileParser.populateHeaders(content: '', remoteHeaders: {...headers});
    final parsed = ProfileParser.parse(
      content: '',
      profile: RemoteProfileEntity(
        id: const Uuid().v4(),
        active: true,
        name: '',
        url: validBaseUrl,
        lastUpdate: DateTime.now(),
        populatedHeaders: populated.getOrElse((l) => fail("headers: $l")),
      ),
    );
    return parsed.getOrElse((l) => fail("parse: $l")) as RemoteProfileEntity;
  }

  group("subscription-userinfo", () {
    // One malformed segment used to throw, and the parse is one try/catch, so
    // the whole profile failed to load: no name, no traffic, nothing.
    final expected = SubscriptionInfo(
      upload: 0,
      download: 1024,
      total: 10240,
      expire: DateTime.fromMillisecondsSinceEpoch(1704054600 * 1000),
    );

    for (final (label, value) in [
      ("a trailing ;", "upload=0;download=1024;total=10240;expire=1704054600;"),
      ("a stray ;;", "upload=0;;download=1024;total=10240;expire=1704054600"),
      ("spaces after each ;", "upload=0; download=1024; total=10240; expire=1704054600; "),
      ("a bare word", "upload=0;download=1024;unlimited;total=10240;expire=1704054600"),
      ("an empty key", "upload=0;=5;download=1024;total=10240;expire=1704054600"),
    ]) {
      test("Should skip $label", () {
        final rp = parseWithHeaders({"subscription-userinfo": value});
        expect(rp.subInfo, equals(expected));
      });
    }

    test("Should still need upload and download", () {
      final rp = parseWithHeaders({
        "profile-title": "title",
        "subscription-userinfo": "total=10240;expire=1704054600;",
      });
      expect(rp.name, equals("title"));
      expect(rp.subInfo, isNull);
    });

    // NaN and Infinity parse as numbers, and truncating them threw, failing the
    // whole profile. They now read as unreadable, as "total=abc" always did.
    for (final value in ["NaN", "Infinity", "-Infinity"]) {
      test("Should read a total of $value like any unreadable total: unlimited", () {
        final rp = parseWithHeaders({
          "profile-title": "title",
          "subscription-userinfo": "upload=0;download=1024;total=$value;expire=1704054600",
        });
        expect(rp.subInfo?.total, equals(ProfileParser.infiniteTrafficThreshold + 1));
      });

      test("Should still load the profile when upload is $value", () {
        final rp = parseWithHeaders({
          "profile-title": "title",
          "subscription-userinfo": "upload=$value;download=1024;total=10240;expire=1704054600",
        });
        expect(rp.name, equals("title"));
        expect(rp.subInfo, isNull);
      });
    }
  });

  group("profile-update-interval", () {
    // int.parse threw on anything but an integer, and the parse is one
    // try/catch, so the whole profile failed to load over one setting.
    for (final (value, hours) in [("1", 1), ("12.0", 12), ("1.5", 1), (" 2 ", 2), ("0", 0)]) {
      test("Should read '$value' as $hours h", () {
        final rp = parseWithHeaders({"profile-title": "title", "profile-update-interval": value});
        expect(rp.options, equals(ProfileOptions(updateInterval: Duration(hours: hours))));
      });
    }

    for (final value in ["abc", "1h", "NaN", "Infinity"]) {
      test("Should ignore '$value' and still load the profile", () {
        final rp = parseWithHeaders({"profile-title": "title", "profile-update-interval": value});
        expect(rp.name, equals("title"));
        expect(rp.options, isNull);
      });
    }
  });

  group("profile-title base64", () {
    for (final (label, value, name) in [
      ("padded", "UmF5bg==", "Rayn"),
      ("without its padding", "UmF5bg", "Rayn"),
      ("in the URL-safe alphabet", "UmF5bj8_Pw", "Rayn???"),
      ("with spaces around it", " UmF5bg== ", "Rayn"),
      ("not ASCII", "6IqC54K5", "节点"),
    ]) {
      test("Should decode a title $label", () {
        expect(ProfileParser.decodeBase64Title(value), equals(name));
        expect(parseWithHeaders({"profile-title": "base64:$value"}).name, equals(name));
      });
    }

    // Undecodable used to throw, failing the whole profile; the name now falls
    // through to the next source, here the URL's file name.
    for (final (label, value) in [("not base64", "not base64!!"), ("not UTF-8", "//4=")]) {
      test("Should fall through when the title is $label", () {
        expect(ProfileParser.decodeBase64Title(value), isEmpty);
        expect(parseWithHeaders({"profile-title": "base64:$value"}).name, equals("filename"));
      });
    }
  });

  group("hub tier headers", () {
    // The middleware decides the tier and emits only that tier's outbounds; the
    // client's whole job is to carry these two headers through to the UI and the
    // reconnect. They ride populatedHeaders rather than a Drift column, so they
    // have to be on the allowlist or they are silently dropped here.
    test("Should keep subscription-hub-tier and subscription-hub-tier-until", () {
      final headers = ProfileParser.populateHeaders(
        content: '',
        remoteHeaders: {
          'subscription-hub-tier': 'standby',
          'subscription-hub-tier-until': '1790000000',
        },
      );
      expect(headers.isRight(), true);
      headers.match((l) {}, (r) {
        expect(r['subscription-hub-tier'], equals('standby'));
        expect(r['subscription-hub-tier-until'], equals('1790000000'));
      });
    });

    test("Should still drop headers that are not on the allowlist", () {
      final headers = ProfileParser.populateHeaders(
        content: '',
        remoteHeaders: {'subscription-hub-tier': 'standby', 'x-rayn-internal': 'leak'},
      );
      headers.match((l) {}, (r) {
        expect(r.containsKey('subscription-hub-tier'), true);
        expect(r.containsKey('x-rayn-internal'), false);
      });
    });
  });
}
