import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/features/auth/payment/data/rayn_billing.g.dart';
import 'package:hiddify/features/auth/payment/widget/plan_card.dart';

RaynOffer _offer(String basePlanId, {required bool isTrial}) => RaynOffer(
  basePlanId: basePlanId,
  offerToken: basePlanId,
  formattedPrice: r'$19.99',
  priceAmountMicros: 19990000,
  priceCurrencyCode: 'USD',
  billingPeriodIso: 'P1M',
  isTrial: isTrial,
);

void main() {
  final t = AppLocale.en.buildSync();

  Future<void> pump(WidgetTester tester, RaynOffer offer, {bool? showTrial}) => tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(brightness: Brightness.light, extensions: const [RaynPalette.light]),
      home: showTrial == null
          ? PlanCard(t: t, offer: offer, busy: false, enabled: true, onTap: () {})
          : PlanCard(t: t, offer: offer, busy: false, enabled: true, onTap: () {}, showTrial: showTrial),
    ),
  );

  testWidgets('says "Free trial" only when the store reports one', (tester) async {
    await pump(tester, _offer('monthly', isTrial: true));
    expect(find.text('Free trial'), findsOneWidget);

    await pump(tester, _offer('monthly', isTrial: false));
    expect(find.text('Free trial'), findsNothing);
  });

  testWidgets('the web to store switch never says it, and the annual plan keeps "Best value"', (tester) async {
    await pump(tester, _offer('monthly', isTrial: true), showTrial: false);
    expect(find.text('Free trial'), findsNothing);

    await pump(tester, _offer('annual', isTrial: true), showTrial: false);
    expect(find.text('Free trial'), findsNothing);
    expect(find.text('Best value'), findsOneWidget);
  });
}
