import 'package:hiddify/features/auth/login/data/auth_api_client.dart';
import 'package:hiddify/features/auth/login/data/session_token_store.dart';
import 'package:hiddify/features/auth/login/model/auth_api_exception.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'referral_api.g.dart';

@Riverpod(keepAlive: true)
ReferralApi referralApi(Ref ref) =>
    ReferralApi(client: ref.watch(authApiClientProvider), sessions: ref.watch(sessionTokenStoreProvider));

/// What entering a friend's code after signing up came to
/// (referral handover §6.2). Branches on the status and the machine `code`,
/// never on the message.
enum AttachOutcome {
  /// 200: the friend is rewarded once this account subscribes.
  applied,

  /// 400 `INVALID_REFERRAL_CODE`.
  invalidCode,

  /// 400 `OWN_REFERRAL_CODE`.
  ownCode,

  /// 409 `REFERRAL_NOT_ELIGIBLE`. The backend never says why, on purpose.
  notEligible,

  /// 429: ten attempts an hour.
  tooManyAttempts,

  /// 404: the programme is switched off. The option is hidden.
  programmeOff,

  /// No session, or it lapsed (401).
  needsSignIn,

  /// The account host could not be reached.
  unreachable,

  /// Anything else.
  failed,
}

/// The signed-in referral calls on the account API (`api.raynlabs.io`),
/// DIRECT like every other account call.
///
/// The codes a user types are sent as typed (trimmed) and never logged: the
/// backend accepts any case, with or without `RAYN-`, with spaces or dashes,
/// and there is deliberately nothing here that could tell whether a code
/// exists.
class ReferralApi with InfraLogger {
  ReferralApi({required AuthApiClient client, required SessionTokenStore sessions})
    : _client = client,
      _sessions = sessions;

  final AuthApiClient _client;
  final SessionTokenStore _sessions;

  /// The longest code the backend accepts.
  static const maxCodeLength = 32;

  /// `POST /api/public/account/referral/attach`: a friend's code for an
  /// account that signed up without one.
  Future<AttachOutcome> attach(String code) async {
    final bearer = await _sessions.read();
    if (bearer == null || bearer.isEmpty) return AttachOutcome.needsSignIn;
    try {
      await _client.post('/api/public/account/referral/attach', {'code': code.trim()}, bearer: bearer);
      return AttachOutcome.applied;
    } on AuthApiException catch (e) {
      final outcome = attachOutcomeFor(e);
      loggy.info("invite code entry answered ${e.status} (${outcome.name})");
      return outcome;
    }
  }
}

/// §6.2's table.
AttachOutcome attachOutcomeFor(AuthApiException e) {
  if (e.isUnreachable) return AttachOutcome.unreachable;
  return switch ((e.status, e.code)) {
    (400, 'INVALID_REFERRAL_CODE') => AttachOutcome.invalidCode,
    (400, 'OWN_REFERRAL_CODE') => AttachOutcome.ownCode,
    (409, 'REFERRAL_NOT_ELIGIBLE') => AttachOutcome.notEligible,
    (429, _) => AttachOutcome.tooManyAttempts,
    (404, _) => AttachOutcome.programmeOff,
    (401, _) => AttachOutcome.needsSignIn,
    _ => AttachOutcome.failed,
  };
}
