import 'dart:convert';

import 'package:hiddify/features/referral/model/referral_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Reads and writes the [ReferralState] JSON in SharedPreferences.
///
/// One key, the same shape as `AccountStateStore`. Deliberately not in the
/// profile row's `populatedHeaders`: every config replaces that wholesale, so a
/// single config without the pair would wipe it, which is exactly what the
/// two-miss rule exists to prevent.
class ReferralStore {
  ReferralStore(this._prefs);

  final SharedPreferences _prefs;

  static const key = 'referral_state';

  /// Whatever is stored, for any profile, or null.
  ReferralState? read() {
    final raw = _prefs.getString(key);
    if (raw == null) return null;
    try {
      return ReferralState.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  /// The stored state when it belongs to [profileId].
  ReferralState? readFor(String profileId) {
    final stored = read();
    return stored?.profileId == profileId ? stored : null;
  }

  Future<void> write(ReferralState? state) async {
    if (state == null) {
      await clear();
      return;
    }
    await _prefs.setString(key, jsonEncode(state.toJson()));
  }

  Future<void> clear() => _prefs.remove(key);
}
