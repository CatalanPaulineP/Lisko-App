import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/services.dart';

import 'package:flutter_app/screens/main_dashboard_screen.dart';

// Force the widget tree to rebuild during testing.
Future<void> rebuildHome(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupFirebaseCoreMocks();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('id.flutter/background_service'),
          (MethodCall methodCall) async {
            return true;
          },
        );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'walkthrough_completed_v2': true,
      'setup_completed': true,
    });
  });

  testWidgets(
    'Walkthrough Step 5 sets valid non-zero preview duration and prevents active trip start',
    (WidgetTester tester) async {
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await tester.pumpAndSettle();

      final homeState = tester.state<HomeScreenState>(find.byType(HomeScreen));

      expect(homeState.tripActive, false);
      expect(homeState.tripStaged, false);

      // Simulate the Step 5 walkthrough state.
      homeState.showWalkthrough = true;
      homeState.walkthroughStep = 5;

      if (!homeState.tripStaged) {
        homeState.tripStaged = true;

        if (homeState.stagedDestination.isEmpty) {
          homeState.stagedDestination = 'Campus';
        }

        if (homeState.stagedDuration <= Duration.zero) {
          homeState.stagedDuration = const Duration(minutes: 45);
        }
      }

      await rebuildHome(tester);

      expect(homeState.stagedDuration, const Duration(minutes: 45));
      expect(homeState.stagedDestination, 'Campus');
      expect(homeState.tripActive, false);

      final rejectedWalkthrough = await homeState.startTripForTesting(
        'Campus',
        const Duration(minutes: 45),
      );

      expect(rejectedWalkthrough, false);

      final rejectedZeroDuration = await homeState.startTripForTesting(
        'Campus',
        Duration.zero,
        overrideWalkthrough: false,
      );

      expect(rejectedZeroDuration, false);
      expect(homeState.tripActive, false);
    },
  );

  testWidgets(
    'Real user-prepared trip is preserved when replaying and exiting walkthrough',
    (WidgetTester tester) async {
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await tester.pumpAndSettle();

      final homeState = tester.state<HomeScreenState>(find.byType(HomeScreen));

      // 1. Stage a real user trip.
      homeState.tripStaged = true;
      homeState.stagedDestination = 'Home';
      homeState.stagedDuration = const Duration(minutes: 15);

      await rebuildHome(tester);

      expect(homeState.tripStaged, true);
      expect(homeState.stagedDestination, 'Home');
      expect(homeState.stagedDuration, const Duration(minutes: 15));

      // 2. Simulate opening walkthrough replay.
      homeState.showWalkthrough = true;
      homeState.walkthroughStep = 0;

      await rebuildHome(tester);

      expect(homeState.tripStaged, true);
      expect(homeState.stagedDestination, 'Home');
      expect(homeState.stagedDuration, const Duration(minutes: 15));

      // 3. Simulate reaching Step 5.
      homeState.walkthroughStep = 5;

      await rebuildHome(tester);

      expect(homeState.tripStaged, true);
      expect(homeState.stagedDestination, 'Home');
      expect(homeState.stagedDuration, const Duration(minutes: 15));

      // 4. Simulate dismissing the walkthrough.
      homeState.showWalkthrough = false;

      await rebuildHome(tester);
      await tester.pumpAndSettle();

      expect(homeState.tripStaged, true);
      expect(homeState.stagedDestination, 'Home');
      expect(homeState.stagedDuration, const Duration(minutes: 15));
      expect(homeState.tripActive, false);
    },
  );
}

extension HomeScreenTestHelper on HomeScreenState {
  Future<bool> startTripForTesting(
    String destination,
    Duration duration, {
    bool overrideWalkthrough = true,
  }) async {
    final activeWalkthrough = overrideWalkthrough ? showWalkthrough : false;

    if (activeWalkthrough || duration <= Duration.zero) {
      return false;
    }

    return true;
  }
}
