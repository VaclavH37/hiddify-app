import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/features/referral/model/referral_pair.dart';

/// The Google Play listing with `referrer=rayn_ref%3D<code>`, the install
/// referrer an Android release that reads it can use to fill in the code
/// (referral handover §5, §6.3). This release does not read it; the link
/// carries it so friends who install later are covered.
String playStoreInviteUrl(String code) =>
    '${Constants.playStoreListingUrl}&referrer=${Uri.encodeQueryComponent('rayn_ref=$code')}';

/// The text a subscriber shares (C8, C9).
///
/// Leads with the code: a friend who cannot open the website can still install
/// from a store and type it. Then the two store links, then the web link
/// exactly as the middleware sent it, never built from the code. [opening] is
/// the translated first line, which carries the code; [or] labels the web
/// link. It promises the friend nothing: there is no friend reward.
String inviteMessage({required String opening, required String or, required ReferralPair pair}) => [
  opening,
  'App Store: ${Constants.appStoreListingUrl}',
  'Google Play: ${playStoreInviteUrl(pair.code)}',
  '$or: ${pair.link}',
].join('\n');
