import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/widgets/connection_loss_dialog.dart';

void main() {
  testWidgets('connecting closes only its dialog on success and requires an explicit cancel', (tester) async {
    final notice = ValueNotifier<String?>(null);
    final navigator = GlobalKey<NavigatorState>();
    var disconnects = 0;
    tester.platformDispatcher.localeTestValue = const Locale('de');
    addTearDown(tester.platformDispatcher.clearLocaleTestValue);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      home: ConnectionLossDialog(
        notice: notice,
        disconnect: () {
          disconnects++;
          notice.value = null;
        },
        child: const Scaffold(body: Text('Album')),
      ),
    ));
    notice.value = 'WiiM Ultra';
    await tester.pumpAndSettle();
    expect(find.text('Connecting to WiiM Ultra'), findsOneWidget);
    expect(find.text('Minstrel will keep trying until you cancel.'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Cancel'), findsOneWidget);

    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Other page'))));
    await tester.pumpAndSettle();
    notice.value = null;
    await tester.pumpAndSettle();
    expect(find.text('Other page'), findsOneWidget);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('Album'), findsOneWidget);
    expect(disconnects, 0);

    notice.value = 'WiiM Ultra';
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(disconnects, 1);
    expect(find.byType(AlertDialog), findsNothing);
  });
}
