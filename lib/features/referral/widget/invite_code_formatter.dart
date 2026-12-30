import 'package:flutter/services.dart';
import 'package:hiddify/features/referral/data/referral_api.dart';

/// What both invite code fields (sign-up and "Have an invite code?") do to
/// their input, in this order: a link gives up its code first, and only then is
/// the length capped.
///
/// The other way round, `https://www.raynlabs.io/r/WANDER24` (34 characters)
/// was cut to end in `WANDER`, and sign-up answers the same whatever the code
/// is, so nobody was told.
final inviteCodeFormatters = <TextInputFormatter>[
  const InviteLinkFormatter(),
  LengthLimitingTextInputFormatter(ReferralApi.maxCodeLength),
];

/// Replaces an invite link, or a shared message that has one in it, with the
/// code at its end. The user sees the code that will be sent and can change it.
///
/// Goes by the `/r/` in the path and not by the host: the backend owns the
/// domain and can move it. A code never has a slash, so typed codes are left
/// exactly as they are.
class InviteLinkFormatter extends TextInputFormatter {
  const InviteLinkFormatter();

  static final _link = RegExp('/r/([A-Za-z0-9-]+)');

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final code = _link.firstMatch(newValue.text)?.group(1);
    if (code == null) return newValue;
    return TextEditingValue(
      text: code,
      selection: TextSelection.collapsed(offset: code.length),
    );
  }
}
