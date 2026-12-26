import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/core/widget/rayn_page_header.dart';

/// The location picker's header: a back arrow and three actions around the
/// title, in the font the app ships.
void main() {
  setUpAll(() async {
    final bytes = File('assets/fonts/Geist-Bold.ttf').readAsBytesSync();
    await (FontLoader('Geist')..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  });

  Future<void> pump(
    WidgetTester tester,
    String title, {
    required double width,
    int actions = 3,
    TextDirection direction = TextDirection.ltr,
    double textScale = 1,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 800);
    addTearDown(tester.view.reset);
    IconButton button() => IconButton(icon: const Icon(Icons.refresh_rounded), onPressed: () {});
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: const [RaynPalette.light]),
        home: MediaQuery(
          data: MediaQueryData(size: Size(width, 800), textScaler: TextScaler.linear(textScale)),
          child: Directionality(
            textDirection: direction,
            child: Scaffold(
              body: RaynPageHeader(
                title: title,
                leading: button(),
                trailing: [for (var i = 0; i < actions; i++) button()],
              ),
            ),
          ),
        ),
      ),
    );
  }

  int lines(WidgetTester tester, String title) {
    final paragraph = tester.renderObject<RenderParagraph>(find.text(title));
    return paragraph
        .getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: title.length))
        .map((b) => b.top)
        .toSet()
        .length;
  }

  for (final width in [411.0, 360.0, 320.0]) {
    testWidgets('one word stays whole at ${width.toInt()} dp', (tester) async {
      for (final title in ['Location', 'Notifications', 'Расположение']) {
        await pump(tester, title, width: width);
        expect(tester.takeException(), isNull);
        expect(lines(tester, title), 1, reason: title);
        // Inside the space between the back arrow and the actions.
        final drawn = tester.getRect(find.text(title));
        expect(drawn.right, lessThanOrEqualTo(tester.getRect(find.byType(IconButton).at(1)).left), reason: title);
      }
    });
  }

  testWidgets('it stays whole at a large text size and right to left', (tester) async {
    await pump(tester, 'Location', width: 360, textScale: 2);
    expect(tester.takeException(), isNull);
    expect(lines(tester, 'Location'), 1);
    await pump(tester, 'Location', width: 360, direction: TextDirection.rtl);
    expect(lines(tester, 'Location'), 1);
    // Against the back arrow, which is on the right here.
    final arrow = tester.getRect(find.byType(IconButton).first);
    expect(arrow.left - tester.getRect(find.text('Location')).right, closeTo(8, 1));
  });

  testWidgets('a title that fits keeps its full size, and words still wrap', (tester) async {
    // A common phone, all three actions: the picker as most people see it.
    await pump(tester, 'Location', width: 411);
    expect(find.descendant(of: find.byType(RaynPageHeader), matching: find.byType(FittedBox)), findsNothing);
    await pump(tester, 'Claim a free month', width: 360, actions: 1);
    expect(find.descendant(of: find.byType(RaynPageHeader), matching: find.byType(FittedBox)), findsNothing);
    expect(lines(tester, 'Claim a free month'), greaterThan(1));
  });
}
