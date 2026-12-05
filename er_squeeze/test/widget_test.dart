import 'package:er_squeeze/main.dart';
import 'package:er_squeeze/screens/app_entry.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('application uses the Squeeze entry screen', (tester) async {
    // Inspect the app shell without mounting platform-dependent onboarding.
    late MaterialApp shell;
    await tester.pumpWidget(Builder(builder: (context) {
      shell = const App().build(context) as MaterialApp;
      return const SizedBox.shrink();
    }));
    expect(shell.title, 'Squeeze!');
    expect(shell.home, isA<AppEntry>());
  });
}
