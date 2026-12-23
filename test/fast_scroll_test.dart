import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/widgets/fast_scroll.dart';

void main() {
  test('letters ignore accents, quotes and case; digits and symbols are #', () {
    expect(fastScrollLetter('Henryk Szeryng'), 'H');
    expect(fastScrollLetter('Édith Piaf'), 'E');
    expect(fastScrollLetter('  "abba"'), 'A');
    expect(fastScrollLetter('10cc'), '#');
    expect(fastScrollLetter('!!!'), '#');
    expect(fastScrollLetter(''), '#');
    expect(fastScrollLetter('Чайковский'), 'Ч');
  });

  test('CarPlay prefixes use the same folded initials as the phone', () {
    expect(fastScrollKey('  "Scóoter'), 'SCOOTER');
    expect(fastScrollKey('10cc'), '#10CC');
    expect(fastScrollKey('Čajkovskij'), 'CAJKOVSKIJ');
    expect(fastScrollKey(''), '#');
    // Scripts without letter case keep their letters, as CarPlay groups them.
    for (final name in ['Ωmega', 'Яблоко', 'Արամ', 'אביב', 'بحر', 'कमल', 'กา', '가을', 'あさ', '中文']) {
      expect(fastScrollKey(name), name.toUpperCase(), reason: name);
    }
  });

  Widget app({required bool enabled, VoidCallback? onDragStart}) {
    final names = [for (var i = 0; i < 260; i++) '${String.fromCharCode(65 + i ~/ 10)}name $i'];
    return MaterialApp(
      home: Scaffold(
        body: FastScroll(
          enabled: enabled,
          itemCount: names.length,
          labelAt: (i) => fastScrollLetter(names[i]),
          onDragStart: onDragStart,
          child: ListView.builder(
            primary: true,
            itemCount: names.length,
            itemExtent: 56,
            itemBuilder: (_, i) => ListTile(title: Text(names[i])),
          ),
        ),
      ),
    );
  }

  testWidgets('dragging the thumb jumps through the list and shows the letter', (tester) async {
    var starts = 0;
    await tester.pumpWidget(app(enabled: true, onDragStart: () => starts++));
    // The thumb appears once the list scrolls.
    await tester.drag(find.byType(ListView), const Offset(0, -100));
    await tester.pump();
    final thumb = find.byKey(const ValueKey('fast-scroll-thumb'));
    expect(thumb, findsOneWidget);

    final size = tester.getSize(find.byType(FastScroll));
    final gesture = await tester.startGesture(tester.getCenter(thumb));
    await gesture.moveTo(Offset(size.width - 10, size.height / 2));
    await tester.pump();
    expect(starts, 1);
    expect(find.byKey(const ValueKey('fast-scroll-bubble')), findsOneWidget);
    // Halfway down 26 letters of ten rows each: row 130 is N.
    expect(
      find.descendant(of: find.byKey(const ValueKey('fast-scroll-bubble')), matching: find.text('N')),
      findsOneWidget,
    );
    expect(find.text('Nname 130'), findsOneWidget);

    await gesture.moveTo(Offset(size.width - 10, size.height));
    await tester.pump();
    expect(find.text('Zname 259'), findsOneWidget);
    await gesture.up();
    await tester.pump(const Duration(seconds: 2));
    expect(find.byKey(const ValueKey('fast-scroll-bubble')), findsNothing);
  });

  testWidgets('no thumb when turned off', (tester) async {
    await tester.pumpWidget(app(enabled: false));
    await tester.drag(find.byType(ListView), const Offset(0, -100));
    await tester.pump();
    expect(find.byKey(const ValueKey('fast-scroll-thumb')), findsNothing);
  });
}
