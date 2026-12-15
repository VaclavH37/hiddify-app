import 'dart:convert';
import 'dart:io' show HttpHeaders;

import 'package:dartx/dartx.dart';
import 'package:dio/dio.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/db/db.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/features/connection/clock/model/clock_skew.dart';
import 'package:hiddify/features/profile/data/profile_data_mapper.dart';
import 'package:hiddify/features/profile/model/account_envelope.dart';
import 'package:hiddify/features/profile/model/hub_reachability.dart';
import 'package:hiddify/features/profile/model/hub_tier.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';
import 'package:hiddify/features/referral/model/referral_state.dart';
import 'package:hiddify/singbox/model/singbox_proxy_type.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:loggy/loggy.dart';
import 'package:meta/meta.dart';

/// parse profile subscription url and headers for data
///
/// ***name parser hierarchy:***
/// - UserOverride.name
/// - `profile-title` header
/// - `content-disposition` header
/// - url fragment (example: `https://example.com/config#user`) -> name=`user`
/// - url filename extension (example: `https://example.com/config.json`) -> name=`config`
/// - if none of these methods return a non-blank string, switch(profileType)
/// - remote:  fallback to `Remote Profile`
/// - local: fallback to protocol, extracted from content by protocol()

/// A subscription URL recovered from a `new-url` / `fallback-url` response
/// header: the decrypted `https://` [url] to request, plus the raw
/// `rayn://import/<token>` string to persist alongside it.
///
/// Compare the [url], never the [sourceToken] — the cryptolink envelope is
/// randomised, so re-encrypting the same URL yields a different string every
/// time (RAYN-LINK-SYMMETRIC-MIGRATION.md §4).
typedef SubscriptionRotation = ({String url, String sourceToken});

/// The terminal response of a subscription request: the headers, the `url` and
/// `sourceToken` that produced it (the renewed pair when a `new-url` rotation
/// was followed), the body, and whether the fallback host answered in place of
/// the primary ([viaFallback]).
typedef _ResolvedSubscription = ({
  Map<String, dynamic> headers,
  String url,
  String? sourceToken,
  String content,
  bool viaFallback,
});

/// A parsed profile plus the subscription body it came from.
///
/// The body is carried in memory, never through a file: it holds the hub IP,
/// the per-user UUIDs and the Reality shortIDs, and the caller seals it into
/// `configs/<id>.enc` immediately. Writing it to a temp file first — as this
/// parser used to — left plaintext on disk for the length of the request, and
/// permanently if the process was killed before the cleanup `finally` ran.
///
/// [referral] is what a fetched config's own response headers said about the
/// invite code; null when nothing was fetched (a local import, an offline
/// update). It is display data and stays out of the row: `populatedHeaders` is
/// replaced by every config, so the code would vanish on the first config
/// without it (see `ReferralStore`).
typedef ParsedProfile = ({ProfileEntriesCompanion entry, String content, ReferralSeen? referral});

class ProfileParser {
  // Synthetic sentinel assigned to `total` for "unlimited" traffic
  // (subscription-userinfo total=0 or missing); see [_parseSubInfo], which stores
  // `infiniteTrafficThreshold + 1`.
  //
  // It doubles as the *test* for unlimited, and that is what makes its magnitude
  // load-bearing: notification_evaluator.dart gates the 80/90/100% quota alerts on
  // `subInfo.total > infiniteTrafficThreshold`. The previous value (~857 GiB) was
  // small enough that any ordinary plan above it was classified unlimited, so those
  // users received no quota notifications at all. 1000 TiB is above any real plan.
  //
  // Upstream raised it for a different reason — its `isInfinitSize()` gate renders
  // "∞" above 10 TB, and the old sentinel fell below that, so unlimited plans showed
  // a finite cap (hiddify/hiddify-app#1974). That half does not apply here:
  // isInfinitSize() has no callers in this fork and profile_tile.dart is deleted.
  // Kept aligned with upstream anyway, since both failures share this one constant.
  static const infiniteTrafficThreshold = 1_099_511_627_776_000;
  static const infiniteTimeThreshold = 92_233_720_368;
  // Max `new-url` hops to follow in one resolve before giving up (defensive;
  // the API guarantees a renewed token never bounces back to "expired").
  static const _maxRotationHops = 3;
  static const allowedOverrideConfigs = [
    'connection-test-url',
    'direct-dns-address',
    'remote-dns-address',
    'tls-tricks',
    'dns',
    'route',
  ];
  static const allowedProfileHeaders = [
    'profile-title',
    'content-disposition',
    'subscription-userinfo',
    'profile-update-interval',
    'support-url',
    'profile-web-page-url',
    'enable-fragment',
    'subscription-refill-date',
    // Subscription-management metadata surfaced on Settings → Account. Kept in
    // `populatedHeaders` (persisted) so it's available on every auth path,
    // including token-import users who have no account-API session.
    'subscription-billing-period',
    'subscription-payment-provider',
    'subscription-manage-url',
    // Which hub the emitted outbounds dial. The middleware decides it from the
    // rolling traffic allowance and emits ONLY that tier's outbounds, so this
    // header is descriptive — the client never picks. Absent means primary; see
    // HubTier.
    'subscription-hub-tier',
    'subscription-hub-tier-until',
    // Configs only (never on an envelope). `subscription-auto-renew` is the
    // store's flag, `true`/`false`; ABSENT MEANS UNKNOWN, never false — it is
    // missing until the backend ships it. `subscription-account-id` is the
    // token's uid; kept for the account match, never logged.
    'subscription-auto-renew',
    'subscription-account-id',
  ];

  final Ref _ref;
  final DioHttpClient _httpClient;

  /// Takes every subscription response's `Date` for the "device time is wrong"
  /// check. Subscription responses only: they come from our own middleware,
  /// never from a cache, which is what makes their `Date` worth trusting.
  final ClockEvidenceSink? _clockEvidence;

  static final _log = Loggy('profile_parser');

  ProfileParser({required Ref ref, required DioHttpClient httpClient, ClockEvidenceSink? clockEvidence})
    : _ref = ref,
      _httpClient = httpClient,
      _clockEvidence = clockEvidence;
  TaskEither<ProfileFailure, ParsedProfile> addLocal({
    required String id,
    required String content,
    required UserOverride? userOverride,
  }) {
    return TaskEither.tryCatch(
          () => expandRemoteLines(content: content, httpClient: _httpClient, cancelToken: CancelToken(), ref: _ref),
          (_, _) => const ProfileFailure.unexpected(),
        )
        .flatMap(
          (expanded) =>
              TaskEither.fromEither(populateHeaders(content: expanded).map((h) => (headers: h, content: expanded))),
        )
        .flatMap(
          (resolved) => TaskEither.fromEither(
            parse(
                  content: resolved.content,
                  profile: ProfileEntity.local(
                    id: id,
                    active: true,
                    name: '',
                    lastUpdate: DateTime.now(),
                    userOverride: userOverride,
                    populatedHeaders: resolved.headers,
                  ),
                )
                .flatMap((profEntity) => Either.tryCatch(() => profEntity.toInsertEntry(), ProfileFailure.unexpected))
                .map((entry) => (entry: entry, content: resolved.content, referral: null)),
          ),
        );
  }

  TaskEither<ProfileFailure, ParsedProfile> addRemote({
    required String id,
    required String url,
    required UserOverride? userOverride,
    String? sourceToken,
    CancelToken? cancelToken,
  }) => _resolveDownload(url, sourceToken, cancelToken).flatMap((resolved) {
    final fallback = extractFallback(resolved.headers);
    if (fallback != null) {
      _log.info('capturing fallback URL on import (host: ${Uri.tryParse(fallback.url)?.host ?? "?"})');
    }
    return TaskEither.fromEither(populateHeaders(content: resolved.content, remoteHeaders: resolved.headers)).flatMap(
      (populatedHeaders) => TaskEither.fromEither(
        parse(
              content: resolved.content,
              profile: ProfileEntity.remote(
                id: id,
                active: true,
                name: '',
                // `_resolveDownload` already followed any `new-url`, so these are
                // the renewed token's url/source when a rotation occurred.
                url: resolved.url,
                lastUpdate: DateTime.now(),
                userOverride: userOverride,
                populatedHeaders: populatedHeaders,
                sourceToken: resolved.sourceToken,
                fallbackUrl: fallback?.url,
                fallbackSourceToken: fallback?.sourceToken,
              ),
            )
            .flatMap((profEntity) => Either.tryCatch(() => profEntity.toInsertEntry(), ProfileFailure.unexpected))
            .map((entry) => (entry: entry, content: resolved.content, referral: referralSeenIn(resolved.headers))),
      ),
    );
  });

  TaskEither<ProfileFailure, ParsedProfile> updateRemote({
    required RemoteProfileEntity rp,
    CancelToken? cancelToken,
    HubSignal? signal,
    HubCounters? counters,
  }) => _downloadWithFailover(rp, cancelToken, signal: signal, counters: counters).flatMap((resolved) {
    var rotated = rp;
    // Only the primary's answer may change the stored URLs. A fallback answer
    // stands in for this one refresh: its url and token are the fallback's own,
    // and adopting them as the primary made a single failed request permanent --
    // every later refresh asked the fallback as "primary" and, with the
    // fallback's `fallback-url` naming itself, never asked the primary again.
    // Clients were left served only by the backup middleware that way.
    //
    // A `new-url` the fallback leg followed is dropped for the reason
    // [fetchStandbyConfig] drops one: rotation is idempotent, the old token stays
    // valid and every later response re-offers the renewal, so the next primary
    // answer records it. Its `fallback-url` is dropped too: it names the
    // fallback of the host that answered, not of the primary.
    if (resolved.viaFallback) {
      _log.info('served by the fallback for this refresh; stored subscription URLs unchanged');
    } else {
      // `_resolveDownload` already followed any `new-url`; persist the resulting
      // token when it changed.
      if (resolved.sourceToken != rp.sourceToken) {
        _log.info('rotating subscription URL on refresh (new host: ${Uri.tryParse(resolved.url)?.host ?? "?"})');
        rotated = rotated.copyWith(url: resolved.url, sourceToken: resolved.sourceToken);
      }
      final fallback = extractFallback(resolved.headers);
      // Same as the rotation guard above: compare decrypted URLs, never cryptolink
      // strings, or this rewrites both columns on every refresh (§4).
      if (fallback != null && fallback.url != rp.fallbackUrl) {
        _log.info('updating fallback URL on refresh (host: ${Uri.tryParse(fallback.url)?.host ?? "?"})');
        rotated = rotated.copyWith(fallbackUrl: fallback.url, fallbackSourceToken: fallback.sourceToken);
      }
    }
    return TaskEither.fromEither(populateHeaders(content: resolved.content, remoteHeaders: resolved.headers)).flatMap(
      (populatedHeaders) => TaskEither.fromEither(
        parse(
              content: resolved.content,
              profile: rotated.copyWith(populatedHeaders: populatedHeaders),
            )
            .flatMap((profEntity) => Either.tryCatch(() => profEntity.toUpdateEntry(), ProfileFailure.unexpected))
            .map((entry) => (entry: entry, content: resolved.content, referral: referralSeenIn(resolved.headers))),
      ),
    );
  });

  Either<ProfileFailure, ParsedProfile> offlineUpdate({required ProfileEntity profile, required String content}) =>
      profile
          .map(
            remote: (rp) => parse(profile: rp, content: content),
            local: (lp) => parse(content: content, profile: lp),
          )
          .flatMap((profEntity) => Either.tryCatch(() => profEntity.toUpdateEntry(), ProfileFailure.unexpected))
          .map((entry) => (entry: entry, content: content, referral: null));

  /// [signal], when present, rides along as the `x-rayn-hub-signal` request
  /// header and forces the DIRECT leg.
  ///
  /// Direct is not an optimisation here, it is the point: the only reason to
  /// send `unreachable` is that the tunnel does not carry traffic, so routing
  /// the escalation through it would burn the full timeout before falling back.
  TaskEither<ProfileFailure, ({Map<String, dynamic> headers, String content})> _downloadProfile(
    String url,
    CancelToken? cancelToken, {
    HubSignal? signal,
    HubTier? requestTier,
    HubCounters? counters,
  }) => TaskEither.tryCatch(() async {
    // if (url.startsWith("http://"))
    //   throw const ProfileFailure.invalidUrl('HTTP is not supported. Please use HTTPS for secure connection.');

    // getText, not download: the body must stay in memory (see [ParsedProfile]).
    final sentAt = DateTime.now();
    final rs = await _httpClient
        .getText(
          url.trim(),
          cancelToken: cancelToken,
          userAgent: _ref.read(appInfoProvider).requireValue.subscriptionUserAgent,
          extraHeaders: _requestHeaders(signal: signal, requestTier: requestTier, counters: counters),
        )
        .catchError((err) {
          if (CancelToken.isCancel(err as DioException)) {
            throw const ProfileFailure.cancelByUser('HTTP request for getting profile content canceled by user.');
          }
          // A non-2xx — the covert 404, or an edge error. Status and request
          // id only: the body says nothing by design, and this is the one
          // line support has to go on.
          if (err.response case final response?) {
            _noteClock(sentAt, response.headers);
            _log.warning(
              'subscription request answered ${response.statusCode} (cf-ray ${response.headers.value("cf-ray") ?? "-"})',
            );
          }
          if (isCertificateDateFailure(err.error)) _clockEvidence?.certificateDatesRejected();
          throw err;
        });
    _noteClock(sentAt, rs.headers);
    final content = await expandRemoteLines(
      content: rs.data ?? '',
      httpClient: _httpClient,
      cancelToken: cancelToken ?? CancelToken(),
      ref: _ref,
    );
    // fixing headers before return
    final headers = rs.headers.map.map((key, value) {
      if (value.length == 1) return MapEntry(key, value.first);
      return MapEntry(key, value);
    });
    return (headers: headers, content: content);
  }, (err, st) => err is ProfileFailure ? err : ProfileFailure.unexpected(err, st));

  void _noteClock(DateTime sentAt, Headers headers) {
    final sink = _clockEvidence;
    if (sink == null) return;
    final sample = ClockSample.fromResponse(
      sentAt: sentAt,
      receivedAt: DateTime.now(),
      date: headers.value(HttpHeaders.dateHeader),
      age: headers.value(HttpHeaders.ageHeader),
    );
    if (sample != null) sink.sample(sample);
  }

  /// Builds the optional request headers a subscription fetch may carry.
  ///
  /// Null rather than an empty map when there is nothing to send, so an
  /// ordinary refresh is byte-for-byte the request it has always been — every
  /// header the client adds is one more thing that distinguishes this app's
  /// traffic from anything else's.
  static Map<String, String>? _requestHeaders({HubSignal? signal, HubTier? requestTier, HubCounters? counters}) {
    final headers = <String, String>{
      if (signal != null) hubSignalHeader: signal.wireValue,
      if (requestTier != null) hubTierRequestHeader: requestTier.name,
      // Both or neither, and only with something to say. A window of zero
      // observations is not a measurement, and sending it would put a
      // meaningless denominator into the middleware's aggregation.
      if (counters != null && counters.checks > 0) ...{
        hubChecksHeader: '${counters.checks}',
        hubFailuresHeader: '${counters.failures}',
      },
    };
    return headers.isEmpty ? null : headers;
  }

  /// Fetches the STANDBY-hub config body, and nothing else.
  ///
  /// Deliberately NOT an `updateRemote` variant. It returns only the body: the
  /// response's headers describe the standby projection, and letting them reach
  /// `populatedHeaders` would overwrite the live tier and quota metadata that
  /// the account UI reads. The primary refresh path stays the only writer of
  /// stored profile state.
  ///
  /// A `new-url` this fetch follows is likewise discarded. That is safe because
  /// rotation is idempotent — the old token stays valid and every later
  /// response re-offers the renewal — so the next primary refresh records it.
  ///
  /// The tier guard is the important part. A middleware that does not implement
  /// the request header answers with the PRIMARY config, and sealing that into
  /// the standby slot would be worse than having no cache at all: failover
  /// would swap primary for primary, restart the core, and change nothing,
  /// while looking like it had worked.
  TaskEither<ProfileFailure, String> fetchStandbyConfig({required RemoteProfileEntity rp, CancelToken? cancelToken}) =>
      _downloadWithFailover(rp, cancelToken, requestTier: HubTier.standby).flatMap((resolved) {
        final served = hubTierOf(resolved.headers['subscription-hub-tier']?.toString());
        if (served != HubTier.standby) {
          _log.warning('standby fetch answered with the [${served.name}] tier; discarding it');
          return TaskEither<ProfileFailure, String>.left(
            const ProfileFailure.invalidConfig('the middleware did not serve the standby hub'),
          );
        }
        return TaskEither<ProfileFailure, String>.right(resolved.content);
      });

  /// One subscription request that follows `new-url` token rotation to the
  /// terminal response (see [Confirmed decisions] in the plan). Returns the
  /// terminal `headers` plus the `url`/`sourceToken` that produced it (the
  /// renewed token when a `new-url` was followed). A terminal `4010` envelope
  /// with no (further) `new-url` is a lapsed subscription →
  /// [ProfileFailure.subscriptionExpired]. Capped at [_maxRotationHops].
  TaskEither<ProfileFailure, _ResolvedSubscription> _resolveDownload(
    String url,
    String? sourceToken,
    CancelToken? cancelToken, {
    int depth = 0,
    HubSignal? signal,
    HubTier? requestTier,
    HubCounters? counters,
  }) => _downloadProfile(url, cancelToken, signal: signal, requestTier: requestTier, counters: counters).flatMap((
    downloaded,
  ) {
    final envelope = AccountEnvelope.parse(downloaded.content, downloaded.headers);
    // The header is the contract; the body's `new_url` is the same link and is
    // only consulted when the header is missing.
    final rotation =
        extractRotation(downloaded.headers) ??
        switch (envelope) {
          AccountEnvelopeExpired(:final newUrl?) => rotationFromLink(newUrl, header: 'new_url'),
          _ => null,
        };
    // Compare the DECRYPTED url, not the cryptolink: the envelope is randomised,
    // so the same URL re-encrypts to a different string on every response and a
    // string comparison would follow a "rotation" on every single refresh (§4).
    if (rotation != null && rotation.url != url && depth < _maxRotationHops) {
      _log.info(
        'following `new-url` to renewed token (hop ${depth + 1}, host: ${Uri.tryParse(rotation.url)?.host ?? "?"})',
      );
      return _resolveDownload(
        rotation.url,
        rotation.sourceToken,
        cancelToken,
        depth: depth + 1,
        signal: signal,
        requestTier: requestTier,
        counters: counters,
      );
    }
    // An account verdict, never a config. Logged by kind only: the body can
    // carry a renew link and the plan, and the log is exportable.
    // `cf-ray` is Cloudflare's request id; the Worker forwards it to the
    // backend as X-Request-Id, so one value finds a verdict in both logs.
    switch (envelope) {
      case AccountEnvelopeExpired(:final details, :final legacy):
        _log.warning(
          'subscription expired with no renewal available '
          '(${legacy ? "legacy 4010" : "verdict"}; cf-ray ${rayId(downloaded.headers) ?? "-"})',
        );
        return TaskEither<ProfileFailure, _ResolvedSubscription>.left(ProfileFailure.subscriptionExpired(details));
      case AccountEnvelopeUnavailable(:final code, :final retryAfter):
        _log.warning(
          'account unavailable ($code'
          '${retryAfter == null ? "" : ", retry after ${retryAfter.inSeconds}s"}; '
          'cf-ray ${rayId(downloaded.headers) ?? "-"})',
        );
        return TaskEither<ProfileFailure, _ResolvedSubscription>.left(
          ProfileFailure.accountUnavailable(code, retryAfter),
        );
      case null:
        break;
    }
    // A config, with the same request id the verdicts carry: a fetch that came
    // back fine and then failed locally can still be matched to the Worker's log.
    // Whether the invite code came with it, never the code itself: the
    // middleware logs `referral=1` for the same request, so the two can be
    // matched by the ray id.
    _log.info(
      'subscription answered with a config (cf-ray ${rayId(downloaded.headers) ?? "-"}; '
      'invite code ${referralPairFromHeaders(downloaded.headers) == null ? "not sent" : "sent"})',
    );
    return TaskEither.right((
      headers: downloaded.headers,
      url: url,
      sourceToken: sourceToken,
      content: downloaded.content,
      viaFallback: false,
    ));
  });

  /// Wraps [_resolveDownload] with the fallback-URL failover policy. Used by
  /// [updateRemote] only — initial imports have no stored fallback yet.
  ///
  /// Failover triggers on any [ProfileFailure] from the primary except
  /// [ProfileCancelByUserFailure] (user intent) and the two account verdicts,
  /// [ProfileSubscriptionExpiredFailure] and [ProfileAccountUnavailableFailure]
  /// (the fallback host asks the same backend and would answer the same, so we
  /// surface the verdict instead).
  ///
  /// A fallback answer comes back marked [_ResolvedSubscription.viaFallback], so
  /// callers can keep it from rewriting what is stored about the primary.
  TaskEither<ProfileFailure, _ResolvedSubscription> _downloadWithFailover(
    RemoteProfileEntity rp,
    CancelToken? cancelToken, {
    HubSignal? signal,
    HubTier? requestTier,
    HubCounters? counters,
  }) => TaskEither(() async {
    final primary = await _resolveDownload(
      rp.url,
      rp.sourceToken,
      cancelToken,
      signal: signal,
      requestTier: requestTier,
      counters: counters,
    ).run();
    final primaryFailure = primary.fold<ProfileFailure?>((l) => l, (_) => null);
    if (primaryFailure == null) return primary;
    if (primaryFailure is ProfileCancelByUserFailure) return primary;
    if (primaryFailure is ProfileSubscriptionExpiredFailure) return primary;
    if (primaryFailure is ProfileAccountUnavailableFailure) return primary;
    final fallback = rp.fallbackUrl;
    if (fallback == null || fallback.isEmpty) return primary;
    _log.info(
      'primary subscription URL failed (${Uri.tryParse(rp.url)?.host ?? "?"}); '
      'attempting fallback (${Uri.tryParse(fallback)?.host ?? "?"})',
    );
    final secondary = await _resolveDownload(
      fallback,
      rp.fallbackSourceToken,
      cancelToken,
      signal: signal,
      requestTier: requestTier,
      counters: counters,
    ).run();
    final secondaryFailure = secondary.fold<ProfileFailure?>((l) => l, (_) => null);
    if (secondaryFailure == null) {
      _log.info('fallback subscription URL succeeded');
      return secondary.map(
        (r) => (headers: r.headers, url: r.url, sourceToken: r.sourceToken, content: r.content, viaFallback: true),
      );
    }
    if (secondaryFailure is ProfileCancelByUserFailure) return secondary;
    _log.warning('fallback URL also failed; surfacing original primary failure');
    return primary;
  });

  /// Reads the optional `new-url` rotation header on a subscription response,
  /// validates it parses as a `rayn://import/<token>` deep link, and decrypts
  /// to recover the underlying https URL. Returns the parsed link or null if
  /// the header is absent or invalid for any reason — callers fall through to
  /// using the existing URL/token unchanged.
  ///
  /// `result.url` is the decrypted https URL; `result.name` carries the raw
  /// `rayn://import/<token>` string the caller persists as the new sourceToken.
  static SubscriptionRotation? extractRotation(Map<String, dynamic> headers) {
    final raw = headers['new-url'];
    final value = switch (raw) {
      final String s => s,
      final List l when l.isNotEmpty => l.first?.toString(),
      _ => null,
    };
    return rotationFromLink(value, header: 'new-url');
  }

  /// Cloudflare's request id from a response's headers, whole (it carries a
  /// location suffix; support searches by the hex before the dash).
  static String? rayId(Map<String, dynamic> headers) => switch (headers['cf-ray']) {
    final String s when s.trim().isNotEmpty => s.trim(),
    final List l when l.isNotEmpty => l.first?.toString(),
    _ => null,
  };

  /// Validates one `rayn://import/<token>` link from a rotation source
  /// ([header] names it in the log) and decrypts it. Null when absent or
  /// unusable for any reason — callers keep the current URL/token.
  @visibleForTesting
  static SubscriptionRotation? rotationFromLink(String? value, {required String header}) {
    if (value == null || value.trim().isEmpty) return null;
    final trimmed = value.trim();
    switch (LinkParser.parse(trimmed)) {
      case RaynLinkOk(:final url):
        return (url: url, sourceToken: trimmed);
      case RaynLinkUnsupportedVersion(:final version):
        // Loud: the backend has moved past what this build can read, so we will
        // silently stop following rotations until the app is updated.
        _log.error('`$header` uses cryptolink version 0x${version.toRadixString(16)} — app update required');
        return null;
      case RaynLinkInvalid(:final reason):
        _log.warning('rotation `$header` rejected ($reason)');
        return null;
    }
  }

  /// Reads the optional `fallback-url` response header on a subscription
  /// response, validates it parses as `rayn://import/<token>`, and decrypts
  /// to recover the underlying https URL. Returns the parsed link or null
  /// if the header is absent or invalid for any reason — callers fall
  /// through to keeping the existing fallback unchanged.
  ///
  /// `result.url` is the decrypted https URL; `result.name` carries the raw
  /// `rayn://import/<token>` string the caller persists as `fallbackSourceToken`.
  static SubscriptionRotation? extractFallback(Map<String, dynamic> headers) {
    final raw = headers['fallback-url'];
    final value = switch (raw) {
      final String s => s,
      final List l when l.isNotEmpty => l.first?.toString(),
      _ => null,
    };
    if (value == null || value.trim().isEmpty) return null;
    final trimmed = value.trim();
    switch (LinkParser.parse(trimmed)) {
      case RaynLinkOk(:final url):
        return (url: url, sourceToken: trimmed);
      case RaynLinkUnsupportedVersion(:final version):
        _log.error('`fallback-url` uses cryptolink version 0x${version.toRadixString(16)} — app update required');
        return null;
      case RaynLinkInvalid(:final reason):
        _log.warning('fallback header `fallback-url` rejected ($reason)');
        return null;
    }
  }

  /// Expands a line-list subscription: any line that is itself an http(s) URL is
  /// fetched and substituted inline. Returns the expanded body.
  ///
  /// Everything here is in memory. The previous file-based version downloaded
  /// each nested URL to `<temp>.<index>` and never deleted those fragments —
  /// the caller's cleanup only removed the base temp file — so a line-list
  /// subscription left plaintext node data in `configs/` indefinitely.
  Future<String> expandRemoteLines({
    required String content,
    required DioHttpClient httpClient,
    required CancelToken cancelToken,
    required Ref ref,
    int parallelism = 4,
  }) async {
    final lines = content.split('\n');

    final results = List<String?>.filled(lines.length, null);

    int index = 0;

    Future<void> worker() async {
      while (true) {
        if (cancelToken.isCancelled) return;

        final currentIndex = index++;
        if (currentIndex >= lines.length) return;

        final line = lines[currentIndex];

        // Non-URL
        if (!line.startsWith('http://') && !line.startsWith('https://')) {
          results[currentIndex] = line.trim();
          continue;
        }

        try {
          final rs = await httpClient.getText(
            line,
            cancelToken: cancelToken,
            userAgent: ref.read(appInfoProvider).requireValue.subscriptionUserAgent,
          );
          results[currentIndex] = (rs.data ?? '').trim();
        } catch (err) {
          if (err is DioException && CancelToken.isCancel(err)) {
            return;
          }
          results[currentIndex] = '';
        }
      }
    }

    // Start workers
    await Future.wait(List.generate(parallelism, (_) => worker()));

    if (results.any((e) => e != null)) {
      return results.join("\n");
    }
    return content;
  }

  static Either<ProfileFailure, Map<String, dynamic>> populateHeaders({
    required String content,
    Map<String, dynamic>? remoteHeaders,
  }) => Either.tryCatch(() {
    final contentHeaders = _parseHeadersFromContent(content);
    return _mergeAndValidateHeaders(contentHeaders, remoteHeaders ?? {});
  }, ProfileFailure.unexpected);

  /// Merges into a copy. Merging into [remoteHeaders] itself wrote the body's
  /// `#key: value` lines into the caller's map of the RESPONSE's headers, so
  /// anything read from that map afterwards (the invite code, the account id)
  /// could have come from the body.
  static Map<String, dynamic> _mergeAndValidateHeaders(
    Map<String, dynamic> contentHeaders,
    Map<String, dynamic> remoteHeaders,
  ) {
    final merged = {...remoteHeaders};
    for (final entry in contentHeaders.entries) {
      if (!merged.keys.contains(entry.key)) {
        merged[entry.key] = entry.value;
      }
    }
    final headers = <String, dynamic>{};
    for (final entry in merged.entries) {
      if (allowedProfileHeaders.contains(entry.key) && entry.value != null && entry.value.toString().isNotEmpty) {
        headers[entry.key] = entry.value;
      }
    }
    return headers;
  }

  static Map<String, dynamic> _parseHeadersFromContent(String content) {
    final headers = <String, dynamic>{};
    final content_ = safeDecodeBase64(content);
    final lines = content_.split("\n");
    final linesToProcess = lines.length < 10 ? lines.length : 10;
    for (int i = 0; i < linesToProcess; i++) {
      final line = lines[i];
      if (line.startsWith("#") || line.startsWith("//")) {
        final index = line.indexOf(':');
        if (index == -1) continue;
        final key = line.substring(0, index).replaceFirst(RegExp("^#|//"), "").trim().toLowerCase();
        final value = line.substring(index + 1).trim();
        headers[key] = value;
      }
    }
    return headers;
  }

  /// Reads `subscription-userinfo`, e.g.
  /// `upload=0; download=1024; total=10240; expire=1704054600`.
  ///
  /// A segment that is not a `key=value` pair (a trailing `;`, a stray `;;`, a
  /// bare word) is skipped. Every segment used to be read as a pair, so one of
  /// those threw, and because [parse] is one try/catch the whole profile failed
  /// to load. Values may be decimals and are truncated; one that is not a finite
  /// number is unreadable, like any other non-number (`NaN` and `Infinity`
  /// parse, but truncating them throws).
  static SubscriptionInfo? _parseSubscriptionInfo(String subInfoStr) {
    final map = <String, int?>{};
    for (final segment in subInfoStr.split(';')) {
      final parts = segment.split('=');
      if (parts.length < 2) continue;
      final key = parts.first.trim();
      if (key.isEmpty) continue;
      final value = num.tryParse(parts[1].trim());
      map[key] = value != null && value.isFinite ? value.toInt() : null;
    }
    if (map case {"upload": final upload?, "download": final download?, "total": final total, "expire": var expire}) {
      final total1 = (total == null || total == 0) ? infiniteTrafficThreshold + 1 : total;
      expire = (expire == null || expire == 0) ? infiniteTimeThreshold : expire;
      return SubscriptionInfo(
        upload: upload,
        download: download,
        total: total1,
        expire: DateTime.fromMillisecondsSinceEpoch(expire * 1000),
      );
    }
    return null;
  }

  /// Decodes a `profile-title: base64:<value>` header.
  ///
  /// Accepts the value without its `=` padding, which some servers leave off,
  /// and in the URL-safe alphabet. Returns '' when it is not base64 or not UTF-8,
  /// so the name falls through to the next source: it used to throw, and
  /// [parse] is one try/catch, so the whole profile failed to load.
  @visibleForTesting
  static String decodeBase64Title(String value) {
    try {
      return utf8.decode(base64.decode(base64.normalize(value.trim()))).trim();
    } on FormatException {
      return '';
    }
  }

  @visibleForTesting
  static Either<ProfileFailure, ProfileEntity> parse({required String content, required ProfileEntity profile}) =>
      Either.tryCatch(() {
        final headers = Map<String, dynamic>.from(profile.populatedHeaders ?? {});
        var name = '';
        if (profile.userOverride?.name case final String oName when oName.isNotEmpty) {
          name = oName;
        }

        if (headers['profile-title'] case final String titleHeader when name.isEmpty) {
          if (titleHeader.startsWith("base64:")) {
            name = decodeBase64Title(titleHeader.replaceFirst("base64:", ""));
          } else {
            name = titleHeader.trim();
          }
        }
        if (headers['content-disposition'] case final String contentDispositionHeader when name.isEmpty) {
          final regExp = RegExp('filename="([^"]*)"');
          final match = regExp.firstMatch(contentDispositionHeader);
          if (match != null && match.groupCount >= 1) {
            name = match.group(1) ?? '';
          }
        }
        if (profile case RemoteProfileEntity(:final url)) {
          if (Uri.parse(url).fragment case final fragment when name.isEmpty) {
            name = fragment;
          }
          if (url.split("/").lastOrNull case final part? when name.isEmpty) {
            final pattern = RegExp(r"\.(json|yaml|yml|txt)[\s\S]*");
            name = part.replaceFirst(pattern, "");
          }
        }
        if (name.isBlank) {
          switch (profile) {
            case RemoteProfileEntity():
              name = "Remote Profile";

            case LocalProfileEntity():
              name = protocol(content);
          }
        }

        if (headers['enable-fragment'].toString() == 'true' || profile.userOverride?.enableFragment == true) {
          headers['tls-tricks'] = {'enable-fragment': true};
        }

        final isAutoUpdateDisable = profile.userOverride?.isAutoUpdateDisable ?? false;
        ProfileOptions? options;
        if (profile.userOverride?.updateInterval case final int updateInterval
            when updateInterval > 0 && !isAutoUpdateDisable) {
          options = ProfileOptions(updateInterval: Duration(hours: updateInterval));
        }
        if (headers['profile-update-interval'] case final String updateIntervalStr
            when options == null && !isAutoUpdateDisable) {
          // Whole hours. A decimal is truncated, as in subscription-userinfo,
          // and anything that is not a number is ignored: int.parse threw on
          // both, failing the whole profile rather than this one setting. 0
          // still means every refresh cycle, as before; what the middleware
          // means by it is not known.
          if (num.tryParse(updateIntervalStr.trim()) case final hours? when hours.isFinite) {
            options = ProfileOptions(updateInterval: Duration(hours: hours.toInt()));
          }
        }

        SubscriptionInfo? subInfo;
        if (headers['subscription-userinfo'] case final String subInfoStr) {
          subInfo = _parseSubscriptionInfo(subInfoStr);
        }

        if (subInfo != null) {
          if (headers['profile-web-page-url'] case final String profileWebPageUrl when isUrl(profileWebPageUrl)) {
            subInfo = subInfo.copyWith(webPageUrl: profileWebPageUrl);
          }
          if (headers['support-url'] case final String profileSupportUrl when isUrl(profileSupportUrl)) {
            subInfo = subInfo.copyWith(supportUrl: profileSupportUrl);
          }
          // `subscription-refill-date`: unix seconds for the next quota reset.
          // Treat 0/absent/garbage as "unknown" → leave null so the UI hides it.
          if (headers['subscription-refill-date'] case final String refillStr) {
            final refillSecs = int.tryParse(refillStr.trim());
            if (refillSecs != null && refillSecs > 0) {
              subInfo = subInfo.copyWith(refillDate: DateTime.fromMillisecondsSinceEpoch(refillSecs * 1000));
            }
          }
        }

        headers.removeWhere(
          (key, value) => !allowedOverrideConfigs.contains(key) || value == null || value.toString().isEmpty,
        );

        final profileOverrideStr = jsonEncode({for (final key in headers.keys) key: headers[key]});

        return profile.map(
          remote: (rp) => rp.copyWith(
            name: name,
            lastUpdate: DateTime.now(),
            options: options,
            subInfo: subInfo,
            profileOverride: profileOverrideStr,
          ),
          local: (lp) => lp.copyWith(name: name, lastUpdate: DateTime.now(), profileOverride: profileOverrideStr),
        );
      }, ProfileFailure.unexpected);

  static String protocol(String content) {
    if (content.contains("[Interface]")) {
      return ProxyType.wireguard.label;
    }
    final lines = content.split('\n');
    String? name;
    for (final line in lines) {
      final uri = Uri.tryParse(line);
      if (uri == null) continue;
      final fragment = uri.hasFragment ? Uri.decodeComponent(uri.fragment.split(" -> ")[0]) : null;
      name ??= switch (uri.scheme) {
        'ss' => fragment ?? ProxyType.shadowsocks.label,
        'ssconf' => fragment ?? ProxyType.shadowsocks.label,
        'vmess' => ProxyType.vmess.label,
        'vless' => fragment ?? ProxyType.vless.label,
        'trojan' => fragment ?? ProxyType.trojan.label,
        'tuic' => fragment ?? ProxyType.tuic.label,
        'hy2' || 'hysteria2' => fragment ?? ProxyType.hysteria2.label,
        'hy' || 'hysteria' => fragment ?? ProxyType.hysteria.label,
        'ssh' => fragment ?? ProxyType.ssh.label,
        'wg' => fragment ?? ProxyType.wireguard.label,
        'awg' => fragment ?? ProxyType.awg.label,
        'shadowtls' => fragment ?? ProxyType.shadowtls.label,
        'mieru' => fragment ?? ProxyType.mieru.label,
        'warp' => fragment ?? ProxyType.warp.label,
        _ => null,
      };
    }
    return name ?? ProxyType.unknown.label;
  }

  static Map<String, dynamic> applyProfileOverride(Map<String, dynamic> main, String? profileOverride) {
    if (profileOverride == null) return main;
    if (profileOverride.contains("{")) {
      final profileOverrideMap = jsonDecode(profileOverride) as Map<String, dynamic>;
      return _mergeJson(main, profileOverrideMap);
    } else {
      return main;
    }
  }

  static Map<String, dynamic> _mergeJson(Map<String, dynamic> main, Map<String, dynamic> override) {
    override.forEach((key, value) {
      if (main.containsKey(key)) {
        if (main[key] is Map<String, dynamic> && value is Map<String, dynamic>) {
          main[key] = _mergeJson(main[key] as Map<String, dynamic>, value);
        } else {
          main[key] = value;
        }
      } else {
        main[key] = value;
      }
    });
    return main;
  }
}
