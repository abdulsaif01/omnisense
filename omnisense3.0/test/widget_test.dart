import 'package:flutter_test/flutter_test.dart';
import 'package:omnisense/main.dart';

void main() {
  testWidgets('OmniSense App launch smoke test', (WidgetTester tester) async {
    // Build OmniSense app and trigger a frame.
    await tester.pumpWidget(const OmniSenseApp());

    // Verify OmniSense App title exists
    expect(find.text('OmniSense'), findsOneWidget);
  });
}
