import 'package:meta/meta.dart';

/// The subscriber's invite code and the web link for it, as the middleware
/// sends them on a subscription config (MW-REFERRAL-CODE-CLIENT-HANDOVER.md).
///
/// Display data only. It never takes part in a config rebuild, a lease, the
/// hub fingerprint or URL rotation, and it is never logged: a record tying a
/// code to a device is not needed by anyone.
@immutable
class ReferralPair {
  const ReferralPair({required this.code, required this.link});

  /// `RAYN-` and six characters; permanent for the account.
  final String code;

  /// Where the code can be used on the web. Used exactly as received, never
  /// built from the code: the backend owns the domain and path, and it can
  /// change.
  final String link;

  static const codeHeader = 'subscription-referral-code';
  static const linkHeader = 'subscription-referral-link';

  @override
  bool operator ==(Object other) => other is ReferralPair && other.code == code && other.link == link;

  @override
  int get hashCode => Object.hash(code, link);

  // Deliberately no toString with the values: a stray interpolation into a log
  // line must not print the code.
  @override
  String toString() => 'ReferralPair(…)';
}

/// `RAYN-` plus six characters from an alphabet without `0`, `1`, `I`, `L`,
/// `O` and `U` (the middleware's own check, §2.3).
final referralCodePattern = RegExp(r'^RAYN-[2-9A-HJKMNP-TV-Z]{6}$');

/// The longest link the middleware sends.
const maxReferralLinkLength = 256;

final _unsafe = RegExp(r'[\s\x00-\x1f\x7f]');

/// The pair on a config response's headers, or null when there is none.
///
/// Both or neither (C2): one header alone, or either value failing the checks
/// the middleware already applied (C12), means no pair. A header that arrived
/// more than once comes through as a list and is refused too: the middleware
/// never repeats one, so something in between changed the response.
ReferralPair? referralPairFromHeaders(Map<String, dynamic> headers) {
  final code = _single(headers[ReferralPair.codeHeader]);
  final link = _single(headers[ReferralPair.linkHeader]);
  if (code == null || link == null) return null;
  if (!referralCodePattern.hasMatch(code)) return null;
  if (!_linkIsValid(link, code)) return null;
  return ReferralPair(code: code, link: link);
}

String? _single(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// `https://` with a host, at most [maxReferralLinkLength] characters, no
/// query, fragment or `user@`, and a path ending in `/` and exactly [code].
bool _linkIsValid(String link, String code) {
  if (link.length > maxReferralLinkLength || _unsafe.hasMatch(link)) return false;
  final uri = Uri.tryParse(link);
  if (uri == null) return false;
  return uri.scheme == 'https' &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      uri.path.endsWith('/$code');
}
