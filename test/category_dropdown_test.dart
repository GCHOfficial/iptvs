// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iptvs/screens/channel_list_chrome.dart';
import 'package:iptvs/sources/source.dart';

void main() {
  // IPTVS-14: a refresh dropped the selected category, and opening the menu
  // read past the end of the shorter list.
  testWidgets('a selected category that a refresh removed falls back to All', (
    tester,
  ) async {
    Widget app(int count) => MaterialApp(
      home: Scaffold(
        body: ChannelCategoryDropdown(
          categories: [
            for (var i = 0; i < count; i++) Category(id: '$i', title: 'Cat $i'),
          ],
          value: '9',
          onChanged: (_) {},
        ),
      ),
    );
    await tester.pumpWidget(app(10));
    expect(find.text('Cat 9'), findsOneWidget);

    await tester.pumpWidget(app(3));
    expect(tester.takeException(), isNull);
    await tester.tap(find.byType(ChannelCategoryDropdown));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Cat 2').hitTestable(), findsOneWidget);
  });
}
