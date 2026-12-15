// Pigeon contract for the in-app purchase bridge: Google Play Billing on
// Android, StoreKit 2 on iOS.
//
// This is a CODEGEN INPUT, not shipped code: `dart run pigeon --input
// pigeons/rayn_billing.dart` regenerates the Dart, Kotlin and Swift glue
// listed in the @ConfigurePigeon block. Never hand-edit the generated
// *.g.dart / *.g.kt / *.g.swift.
//
// Design (see IAP_Integration/IAP-CLIENT-INTEGRATION.md + the
// project_iap_client_integration memory):
//   * Dart owns verify / import / session / UI; the native side does ONLY the
//     store dance and never persists state.
//   * Two directions: @HostApi = Dart asks native (connect/query/launch);
//     @FlutterApi = native pushes the store's purchase events up to Dart.
//   * There is deliberately NO acknowledge method — the BACKEND acknowledges
//     during verify. Omitting it makes "client never acknowledges" structural.
//     `finishSubscription` is not an exception: on Apple, StoreKit redelivers
//     an unfinished transaction forever, so finishing it is how the client says
//     "delivered", not "entitled". Dart calls it only once the backend has
//     answered, and the Play implementation is a no-op.
import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/features/auth/payment/data/rayn_billing.g.dart',
    kotlinOut: 'android/app/src/main/kotlin/com/raynlabs/app/billing/RaynBilling.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.raynlabs.app.billing'),
    swiftOut: 'ios/Runner/Billing/RaynBilling.g.swift',
    // Prefixes every generated method-channel name. It is internal (all three
    // sides are regenerated together), but it is a STRING LITERAL, so it
    // survives Dart's --obfuscate and lands verbatim in the shipped Dart
    // snapshot, the Swift binary and the Kotlin DEX.
    dartPackageName: 'rayn',
  ),
)
// Result of connecting to the store.
enum BillingConnState {
  /// Connected and ready to query/purchase.
  connected,

  /// Play Billing is unavailable on this device (no Play Store / unsupported).
  /// Not reachable on iOS — StoreKit is always present.
  unavailable,

  /// Purchasing is disabled: Play reports the feature unsupported, or Apple's
  /// `AppStore.canMakePayments` is false (e.g. parental restrictions).
  disabled,
}

// Mirrors Play `Purchase.PurchaseState`. On Apple every delivered `Transaction`
// is [purchased]; [pending] is synthesised from a `.pending` purchase result
// (Ask-to-Buy / SCA), which carries no transaction yet.
enum RaynPurchaseState { purchased, pending, unspecified }

/// One purchasable offer derived from `ProductDetails.subscriptionOfferDetails`
/// — i.e. a base plan, or an offer (the free trial) attached to a base plan.
class RaynOffer {
  RaynOffer({
    required this.basePlanId,
    this.offerId,
    required this.offerToken,
    required this.formattedPrice,
    required this.priceAmountMicros,
    required this.priceCurrencyCode,
    required this.billingPeriodIso,
    required this.isTrial,
  });

  /// "monthly" | "quarter" | "annual" — Play Console base-plan IDs, and on
  /// Apple the suffix of the per-tier product id (`rayn_premium_monthly`).
  final String basePlanId;

  /// Offer id (e.g. "trial"); null for the plain base plan with no offer.
  final String? offerId;

  /// Opaque token passed verbatim to `launchPurchase` — selects this exact
  /// base-plan/offer in the billing flow. Play: the `offerToken`. Apple: the
  /// product id, which is what resolves back to a `Product`.
  final String offerToken;

  /// Localized, currency-correct price for display, e.g. "$19.99" / "₹1,699.00".
  final String formattedPrice;

  /// Price in micros (1,000,000 = one unit) for computing per-month equivalents.
  final int priceAmountMicros;

  /// ISO-4217 code, e.g. "USD".
  final String priceCurrencyCode;

  /// ISO-8601 billing period of the recurring phase: "P1M" | "P3M" | "P1Y".
  final String billingPeriodIso;

  /// Whether this offer leads with a free-trial phase (priceAmountMicros == 0).
  final bool isTrial;
}

/// A Play `Purchase` reduced to what the backend verify call needs.
class RaynPurchase {
  RaynPurchase({
    required this.purchaseToken,
    required this.productId,
    required this.state,
    required this.isAcknowledged,
    required this.originalId,
    required this.purchaseDateMs,
  });

  /// The store's opaque identifier for this purchase, sent to the backend's
  /// verify endpoint. Play: `Purchase.getPurchaseToken()`, posted as
  /// `purchaseToken`. Apple: `String(Transaction.id)`, posted as
  /// `transactionId` — a JSON STRING; encoding Apple's `UInt64` as a number
  /// is a 400.
  final String purchaseToken;

  /// The subscription product id: `rayn_premium` on Play (one product carrying
  /// every base plan), or the per-tier id on Apple (`rayn_premium_monthly`).
  final String productId;

  final RaynPurchaseState state;

  /// Already settled server-side. Play: the backend acknowledged it. Apple: we
  /// already called [RaynBilling.finishPurchase], which only ever happens after
  /// a backend 200 — so the meaning carries. Lets the re-verify loop skip
  /// purchases that are already bound.
  final bool isAcknowledged;

  /// The subscription this purchase belongs to, stable across renewals. Apple:
  /// `String(Transaction.originalID)` — every renewal is a new transaction with
  /// the same original id, and the backend keys on it. Play: the purchase
  /// token itself, which a renewal keeps. Dart verifies one transaction per
  /// subscription and finishes the whole subscription at once.
  final String originalId;

  /// When the store recorded the purchase, unix milliseconds. Apple:
  /// `Transaction.purchaseDate`; Play: `Purchase.getPurchaseTime()`. Lets Dart
  /// pick the newest transaction of a subscription when several are waiting.
  final int purchaseDateMs;
}

/// Synchronous result of `launchBillingFlow` — only reports whether the sheet
/// opened. The actual purchase arrives later via [RaynBillingEvents].
class LaunchResult {
  LaunchResult({required this.responseCode, this.debugMessage});

  /// Play `BillingResponseCode` (0 = OK, 1 = USER_CANCELED, 7 = ITEM_ALREADY
  /// _OWNED, …). The Apple host deliberately emits these same integers, so the
  /// Dart layer needs no per-store branching.
  final int responseCode;

  final String? debugMessage;
}

/// The App Store subscription this Apple ID holds, or last held, in the
/// subscription group. Apple only; Play answers "none".
class RaynSubscriptionStatus {
  RaynSubscriptionStatus({this.productId, required this.active});

  /// The product the subscription renews to (renewal info's auto-renew
  /// preference), else the product of its latest transaction. Null when this
  /// Apple ID has never subscribed in the group. A referral free month is
  /// claimed for this product: claiming for another one would turn into a
  /// plan change at renewal (referral handover §8.2, step 3).
  final String? productId;

  /// Whether the subscription is in force now (subscribed, or in its grace
  /// period). A free month claimed while it is applies at the next renewal;
  /// one claimed after it lapsed starts now.
  final bool active;
}

/// A promotional offer the backend signed for a referral free month
/// (referral handover §8.2, step 4), passed to StoreKit exactly as received.
/// Lives in memory for one purchase only: the nonce is single use.
class RaynPromotionalOffer {
  RaynPromotionalOffer({
    required this.productId,
    required this.offerId,
    required this.keyId,
    required this.nonce,
    required this.signature,
    required this.timestampMs,
    required this.appAccountToken,
  });

  /// The product to buy, the one the claim was made for.
  final String productId;

  /// The offer's id in App Store Connect; one per product, never hard-coded.
  final String offerId;

  /// The id of the key the backend signed with.
  final String keyId;

  /// Lowercase UUID, single use.
  final String nonce;

  /// Base64 of a DER ECDSA signature.
  final String signature;

  /// When it was signed, unix milliseconds.
  final int timestampMs;

  /// The account's id as a lowercase UUID, bound to the purchase.
  final String appAccountToken;
}

/// Dart -> Kotlin. Calls we initiate against the BillingClient.
@HostApi()
abstract class RaynBilling {
  /// Build + connect the BillingClient (idempotent; reconnects if dropped).
  @async
  BillingConnState connect();

  /// Query the purchasable offers for [productId].
  ///
  /// Play: one product (`rayn_premium`) carrying the base plans plus the trial
  /// offer. Apple: [productId] names the subscription GROUP, which the host
  /// expands into one product per base plan (`<productId>_<basePlanId>`) and
  /// returns a single offer for each.
  @async
  List<RaynOffer> queryOffers(String productId);

  /// Launch the purchase UI for [offerToken], binding the purchase to the
  /// account: Play `setObfuscatedAccountId`, Apple `.appAccountToken`. Both
  /// take the raw lowercase RouteKey `user_id`; Apple additionally requires it
  /// to parse as a UUID, and the host omits the option rather than send a
  /// fabricated value. Not @async — it returns immediately; the purchase
  /// comes back through [RaynBillingEvents].
  LaunchResult launchPurchase(String offerToken, String obfuscatedAccountId);

  /// Subscription purchases the backend may not have yet, and with
  /// [includeSettled] the ones it already has.
  ///
  /// Without: the purchases whose verify never got its answer — Apple
  /// `Transaction.unfinished`, Play the purchases the backend has not
  /// acknowledged. This is the launch replay. With: also the settled ones —
  /// Apple `Transaction.currentEntitlements`, Play every purchase — which is
  /// Restore Purchases, and covers a reinstall or a new device. The settled
  /// set is never replayed at launch: the backend already has those, and each
  /// replay was one more verify against a 5-per-minute limit.
  @async
  List<RaynPurchase> queryActivePurchases(bool includeSettled);

  /// Tell the store every unfinished transaction of a subscription has been
  /// delivered.
  ///
  /// Apple-only in effect. StoreKit redelivers an unfinished transaction
  /// forever, so it has to be finished once the BACKEND has answered — this is
  /// delivery confirmation, NOT acknowledgement, and entitlement still follows
  /// the backend. Finishing by [RaynPurchase.originalId] rather than one
  /// transaction id is what stops older renewals of the same subscription
  /// coming back at the next launch. Play never acknowledges locally, so its
  /// implementation is a deliberate no-op.
  @async
  void finishSubscription(String originalId);

  /// The App Store subscription in the group [productId] names (expanded as
  /// in [queryOffers]). Play has no use for it and answers "none".
  @async
  RaynSubscriptionStatus currentSubscription(String productId);

  /// Buy [offer]'s product with the backend-signed promotional offer, bound to
  /// the account. Apple only; Play answers FEATURE_NOT_SUPPORTED (-2). Like
  /// [launchPurchase] it reports only whether the sheet opened; the purchase
  /// arrives through [RaynBillingEvents] and is verified and finished like any
  /// other.
  LaunchResult launchPromotionalPurchase(RaynPromotionalOffer offer);

  /// Tear down the store connection (e.g. on logout / app dispose).
  void endConnection();
}

/// Kotlin -> Dart. Play's asynchronous push events.
@FlutterApi()
abstract class RaynBillingEvents {
  /// From `PurchasesUpdatedListener`. Dart verifies PURCHASED items, shows
  /// "processing" for PENDING, and resets the UI on USER_CANCELED.
  void onPurchasesUpdated(List<RaynPurchase> purchases, int responseCode);

  /// From `onBillingServiceDisconnected` — Dart may trigger a reconnect. Never
  /// fired on iOS; StoreKit has no connection to lose.
  void onBillingDisconnected();
}
