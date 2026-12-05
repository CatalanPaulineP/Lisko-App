import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_app/screens/emergency_alert_screen.dart';
import 'package:flutter_app/screens/main_dashboard_screen.dart';
import 'package:flutter_app/services/background_service_setup.dart';
import 'package:flutter_app/services/coordinate_validator.dart';
import 'package:flutter_app/services/emergency_dispatch_service.dart';
import 'package:flutter_app/services/firebase_service.dart';
import 'package:flutter_app/services/local_storage_service.dart';
import 'package:flutter_app/services/location_service.dart';
import 'package:flutter_app/services/notification_service.dart';
import 'package:flutter_app/services/sms_alert_service.dart';

/// Test double for [LocalStorageService] enabling controlled persistence failure
/// and pre-SMS cancellation injection without touching real Android storage.
class _TestableLocalStorageService extends LocalStorageService {
  _TestableLocalStorageService({
    this.failSavePendingBgSos = false,
  });

  bool failSavePendingBgSos;
  Future<void> Function()? onAfterClearPendingBgSos;

  @override
  Future<bool> savePendingBgSos({
    required String countdownId,
    required int expiresAtMs,
    required int createdAtMs,
    required String tripId,
    required String destination,
    required int totalDurationSeconds,
    int? startedAtMs,
    int? expectedArrivalAtMs,
  }) async {
    if (failSavePendingBgSos) return false;
    return super.savePendingBgSos(
      countdownId: countdownId,
      expiresAtMs: expiresAtMs,
      createdAtMs: createdAtMs,
      tripId: tripId,
      destination: destination,
      totalDurationSeconds: totalDurationSeconds,
      startedAtMs: startedAtMs,
      expectedArrivalAtMs: expectedArrivalAtMs,
    );
  }

  @override
  Future<bool> clearPendingBgSos({String? expectedCountdownId}) async {
    final ok = await super.clearPendingBgSos(
      expectedCountdownId: expectedCountdownId,
    );
    if (ok && onAfterClearPendingBgSos != null) {
      await onAfterClearPendingBgSos!();
    }
    return ok;
  }
}

class _SpySmsAlertService extends SmsAlertService {
  _SpySmsAlertService();

  final List<Map<String, dynamic>> manualSosCalls = [];

  @override
  Future<List<String>> sendManualSos({
    double? latitude,
    double? longitude,
    double? accuracy,
    String? locationError,
    bool isLastKnown = false,
    DateTime? locationCapturedAt,
  }) async {
    manualSosCalls.add({
      'latitude': latitude,
      'longitude': longitude,
      'accuracy': accuracy,
      'locationError': locationError,
      'isLastKnown': isLastKnown,
      'locationCapturedAt': locationCapturedAt,
    });
    return const ['Mom'];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  // =========================================================================
  // 1. Notification ownership and state machine
  // =========================================================================
  group('Notification Ownership Routing', () {
    test(
      'kNotifActionSos routes exclusively to BackgroundService when running (never UI port)',
      () async {
        final bgInvokes = <Map<String, dynamic>>[];
        final uiMessages = <String>[];
        var savedPending = false;
        var startedService = false;

        await routeBackgroundNotificationAction(
          actionId: kNotifActionSos,
          isBgServiceRunning: () async => true,
          invokeBgService: (method, args) =>
              bgInvokes.add({'method': method, 'args': args}),
          savePendingAction: (_) async => savedPending = true,
          startBgService: () async => startedService = true,
          sendToUiPort: (id) => uiMessages.add(id),
        );

        expect(bgInvokes.length, 1);
        expect(bgInvokes.first['method'], 'notificationAction');
        expect(bgInvokes.first['args'], {'actionId': kNotifActionSos});
        expect(savedPending, isFalse);
        expect(startedService, isFalse);
        expect(uiMessages, isEmpty);
      },
    );

    test(
      'kNotifActionSos saves pending action and starts BG service when stopped (never UI port)',
      () async {
        final bgInvokes = <Map<String, dynamic>>[];
        final uiMessages = <String>[];
        String? savedAction;
        var startedService = false;

        await routeBackgroundNotificationAction(
          actionId: kNotifActionSos,
          isBgServiceRunning: () async => false,
          invokeBgService: (method, args) =>
              bgInvokes.add({'method': method, 'args': args}),
          savePendingAction: (id) async => savedAction = id,
          startBgService: () async => startedService = true,
          sendToUiPort: (id) => uiMessages.add(id),
        );

        expect(bgInvokes, isEmpty);
        expect(savedAction, kNotifActionSos);
        expect(startedService, isTrue);
        expect(uiMessages, isEmpty);
      },
    );

    test(
      'unrelated actions (kNotifActionSafe) still preserve UI port forwarding',
      () async {
        final uiMessages = <String>[];

        await routeBackgroundNotificationAction(
          actionId: kNotifActionSafe,
          isBgServiceRunning: () async => true,
          invokeBgService: (_, __) {},
          savePendingAction: (_) async {},
          startBgService: () async {},
          sendToUiPort: (id) => uiMessages.add(id),
        );

        expect(uiMessages, [kNotifActionSafe]);
      },
    );
  });

  group('BackgroundSosCountdownController State Machine', () {
    Map<String, dynamic> sampleActiveTrip() => {
      'isActive': true,
      'tripId': 'trip_101',
      'destination': 'Campus Gate',
      'totalDurationSeconds': 1800,
      'startedAtMs': 1700000000000,
      'expectedArrivalAtMs': 1700001800000,
      'safetyCheckDeadlineMs': 1700001890000,
      'isEscalated': false,
    };

    test(
      'transitions IDLE -> COUNTING_DOWN -> DISPATCHING -> IDLE and ignores duplicates',
      () async {
        final events = <Map<String, dynamic>>[];
        final dispatchCompleter = Completer<BgEmergencyDispatchResult>();
        var dispatchCount = 0;

        final controller = BackgroundSosCountdownController(
          countdownDuration: const Duration(milliseconds: 60),
          emitEvent: (event, payload) =>
              events.add({'event': event, 'payload': payload}),
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async {},
          executeManualSosDispatch: (snapshot, countdownId) {
            dispatchCount++;
            return dispatchCompleter.future;
          },
        );

        expect(controller.state, BgSosCountdownState.idle);

        final started = await controller.startCountdownFromAction(
          sampleActiveTrip(),
        );
        expect(started, isTrue);
        expect(controller.state, BgSosCountdownState.countingDown);
        final firstId = controller.activeCountdownId!;

        // Duplicate delivery during COUNTING_DOWN must be ignored
        final duplicate1 = await controller.startCountdownFromAction(
          sampleActiveTrip(),
        );
        expect(duplicate1, isFalse);
        expect(controller.activeCountdownId, firstId);

        // Wait for countdown expiry -> DISPATCHING
        await Future<void>.delayed(const Duration(milliseconds: 110));
        expect(controller.state, BgSosCountdownState.dispatching);
        expect(controller.isDispatchCommitted, isTrue);
        expect(dispatchCount, 1);

        // Duplicate delivery during DISPATCHING must be ignored
        final duplicate2 = await controller.startCountdownFromAction(
          sampleActiveTrip(),
        );
        expect(duplicate2, isFalse);

        // Cancel during DISPATCHING (after commit point) must be rejected
        await controller.handleCancelRequest(firstId);
        expect(
          events.any(
            (e) =>
                e['event'] == 'sosCancelRejected' &&
                e['payload']['countdownId'] == firstId,
          ),
          isTrue,
        );

        // Complete dispatch -> IDLE
        dispatchCompleter.complete(
          const BgEmergencyDispatchResult(success: true, sentList: ['Mom']),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(controller.state, BgSosCountdownState.idle);
        expect(
          events.any(
            (e) =>
                e['event'] == 'sosDispatched' &&
                e['payload']['countdownId'] == firstId &&
                e['payload']['success'] == true,
          ),
          isTrue,
        );

        // New intentional SOS after completion gets a fresh countdownId
        final started2 = await controller.startCountdownFromAction(
          sampleActiveTrip(),
        );
        expect(started2, isTrue);
        expect(controller.activeCountdownId, isNot(equals(firstId)));
        await controller.abortForServiceStop();
      },
    );

    test(
      'matching cancellation aborts before dispatch; mismatched & repeated cancels are harmless',
      () async {
        final events = <Map<String, dynamic>>[];
        var dispatchCount = 0;
        var restoreCount = 0;

        final controller = BackgroundSosCountdownController(
          countdownDuration: const Duration(milliseconds: 150),
          emitEvent: (event, payload) =>
              events.add({'event': event, 'payload': payload}),
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async => restoreCount++,
          executeManualSosDispatch: (_, __) async {
            dispatchCount++;
            return const BgEmergencyDispatchResult(
              success: true,
              sentList: ['Mom'],
            );
          },
        );

        await controller.startCountdownFromAction(sampleActiveTrip());
        final activeId = controller.activeCountdownId!;

        // Stale / mismatched cancel is ignored
        await controller.handleCancelRequest('stale_id_999');
        expect(controller.state, BgSosCountdownState.countingDown);

        // Matching cancel aborts countdown
        await controller.handleCancelRequest(activeId);
        expect(controller.state, BgSosCountdownState.idle);
        expect(restoreCount, 1);
        expect(
          events.any(
            (e) =>
                e['event'] == 'sosCancelled' &&
                e['payload']['countdownId'] == activeId,
          ),
          isTrue,
        );

        // Repeated cancel is harmless
        await controller.handleCancelRequest(activeId);

        // Even after original countdown duration elapses, 0 dispatches occur
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(dispatchCount, 0);

        // New intentional SOS after cancellation receives a new countdown ID
        final startedAgain = await controller.startCountdownFromAction(
          sampleActiveTrip(),
        );
        expect(startedAgain, isTrue);
        expect(controller.activeCountdownId, isNot(equals(activeId)));
        await controller.abortForServiceStop();
      },
    );
  });

  // =========================================================================
  // 2. Persistence and bounded-grace recovery
  // =========================================================================
  group('Persistence and Bounded-Grace Recovery', () {
    Future<void> seedActiveTrip(LocalStorageService storage) async {
      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Library',
        totalDurationSeconds: 1800,
        expectedArrivalAtMs: 1700001800000,
        isArrived: false,
        isTimeoutWarning: true,
        safetyCheckDeadlineMs: 1700001890000,
        tripId: 'trip_202',
        startedAtMs: 1700000000000,
      );
    }

    test(
      'persistence failure prevents countdown from starting and emits failure',
      () async {
        final storage = _TestableLocalStorageService(
          failSavePendingBgSos: true,
        );
        final events = <Map<String, dynamic>>[];

        final controller = BackgroundSosCountdownController(
          storage: storage,
          emitEvent: (event, payload) =>
              events.add({'event': event, 'payload': payload}),
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async {},
          executeManualSosDispatch: (_, __) async =>
              const BgEmergencyDispatchResult(success: true, sentList: ['Mom']),
        );

        final started = await controller.startCountdownFromAction({
          'isActive': true,
          'tripId': 'trip_202',
          'destination': 'Library',
        });

        expect(started, isFalse);
        expect(controller.state, BgSosCountdownState.idle);
        expect(
          events.any((e) => e['event'] == 'sosCountdownStarted'),
          isFalse,
        );
        expect(
          events.any(
            (e) =>
                e['event'] == 'sosDispatched' &&
                e['payload']['success'] == false,
          ),
          isTrue,
        );
      },
    );

    test(
      'recovery before deadline resumes remaining time and preserves active-trip safety check',
      () async {
        final storage = const LocalStorageService();
        await seedActiveTrip(storage);

        final nowMs = 1700001810000;
        final expiresAtMs = nowMs + 120;
        final saved = await storage.savePendingBgSos(
          countdownId: 'evt_recover_1',
          expiresAtMs: expiresAtMs,
          createdAtMs: nowMs - 4880,
          tripId: 'trip_202',
          destination: 'Library',
          totalDurationSeconds: 1800,
          startedAtMs: 1700000000000,
          expectedArrivalAtMs: 1700001800000,
        );
        expect(saved, isTrue);

        final events = <Map<String, dynamic>>[];
        var dispatchCount = 0;

        final controller = BackgroundSosCountdownController(
          storage: storage,
          nowProvider: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
          emitEvent: (event, payload) =>
              events.add({'event': event, 'payload': payload}),
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async {},
          executeManualSosDispatch: (_, __) async {
            dispatchCount++;
            return const BgEmergencyDispatchResult(
              success: true,
              sentList: ['Mom'],
            );
          },
        );

        final recovered = await controller.recoverPendingSosIfAny();
        expect(recovered, isTrue);
        expect(controller.state, BgSosCountdownState.countingDown);
        expect(controller.activeCountdownId, 'evt_recover_1');
        expect(dispatchCount, 0);

        // Active-trip safety-check state must remain completely untouched
        final tripAfter = await storage.readActiveTrip();
        expect(tripAfter?['safetyCheckDeadlineMs'], 1700001890000);
        expect(tripAfter?['isEscalated'], false);

        // Wait for remaining time -> single dispatch
        await Future<void>.delayed(const Duration(milliseconds: 180));
        expect(dispatchCount, 1);
        expect(await storage.readPendingBgSos(), isNull);
      },
    );

    test(
      'recovery within 15s grace window dispatches once; second restart does not re-dispatch',
      () async {
        final storage = const LocalStorageService();
        await seedActiveTrip(storage);

        final expiresAtMs = 1700001810000;
        final nowMs = expiresAtMs + 5000; // 5s past expiry, within 15s grace
        await storage.savePendingBgSos(
          countdownId: 'evt_grace_1',
          expiresAtMs: expiresAtMs,
          createdAtMs: expiresAtMs - 5000,
          tripId: 'trip_202',
          destination: 'Library',
          totalDurationSeconds: 1800,
          startedAtMs: 1700000000000,
          expectedArrivalAtMs: 1700001800000,
        );

        var dispatchCount = 0;
        BackgroundSosCountdownController makeController() =>
            BackgroundSosCountdownController(
              storage: storage,
              nowProvider: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
              emitEvent: (_, __) {},
              onBeforeCountdownStart: () async {},
              onRestoreSafetyCheck: () async {},
              executeManualSosDispatch: (_, __) async {
                dispatchCount++;
                return const BgEmergencyDispatchResult(
                  success: true,
                  sentList: ['Mom'],
                );
              },
            );

        final recovered1 = await makeController().recoverPendingSosIfAny();
        expect(recovered1, isTrue);
        expect(dispatchCount, 1);
        expect(await storage.readPendingBgSos(), isNull);

        // Simulated restart after pending deletion -> 0 additional dispatches
        final recovered2 = await makeController().recoverPendingSosIfAny();
        expect(recovered2, isFalse);
        expect(dispatchCount, 1);
      },
    );

    test(
      'recovery beyond 15s grace window discards stale request without dispatch',
      () async {
        final storage = const LocalStorageService();
        await seedActiveTrip(storage);

        final expiresAtMs = 1700001810000;
        final nowMs = expiresAtMs + 20000; // 20s past expiry (> 15s grace)
        await storage.savePendingBgSos(
          countdownId: 'evt_stale_1',
          expiresAtMs: expiresAtMs,
          createdAtMs: expiresAtMs - 5000,
          tripId: 'trip_202',
          destination: 'Library',
          totalDurationSeconds: 1800,
        );

        var dispatchCount = 0;
        final controller = BackgroundSosCountdownController(
          storage: storage,
          nowProvider: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
          emitEvent: (_, __) {},
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async {},
          executeManualSosDispatch: (_, __) async {
            dispatchCount++;
            return const BgEmergencyDispatchResult(
              success: true,
              sentList: ['Mom'],
            );
          },
        );

        final recovered = await controller.recoverPendingSosIfAny();
        expect(recovered, isFalse);
        expect(dispatchCount, 0);
        expect(await storage.readPendingBgSos(), isNull);
      },
    );

    test(
      'matching cancellation tombstone prevents recovery dispatch and cannot cancel a newer request',
      () async {
        final storage = const LocalStorageService();
        await seedActiveTrip(storage);

        final expiresAtMs = 1700001810000;
        final nowMs = expiresAtMs + 3000;
        await storage.savePendingBgSos(
          countdownId: 'evt_cancel_old',
          expiresAtMs: expiresAtMs,
          createdAtMs: expiresAtMs - 5000,
          tripId: 'trip_202',
          destination: 'Library',
          totalDurationSeconds: 1800,
        );
        await storage.saveCancelledBgSosId('evt_cancel_old');

        var dispatchCount = 0;
        final events = <Map<String, dynamic>>[];
        final controller = BackgroundSosCountdownController(
          storage: storage,
          nowProvider: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
          countdownDuration: const Duration(milliseconds: 50),
          emitEvent: (e, p) => events.add({'event': e, 'payload': p}),
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async {},
          executeManualSosDispatch: (_, __) async {
            dispatchCount++;
            return const BgEmergencyDispatchResult(
              success: true,
              sentList: ['Mom'],
            );
          },
        );

        final recovered = await controller.recoverPendingSosIfAny();
        expect(recovered, isFalse);
        expect(dispatchCount, 0);
        expect(
          events.any(
            (e) =>
                e['event'] == 'sosCancelled' &&
                e['payload']['countdownId'] == 'evt_cancel_old',
          ),
          isTrue,
        );

        // A brand-new request gets a new countdownId and is NOT cancelled by old tombstone
        final startedNew = await controller.startCountdownFromAction(
          await storage.readActiveTrip(),
        );
        expect(startedNew, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(dispatchCount, 1);
      },
    );

    test(
      'final pre-SMS cancellation re-check aborts dispatch if cancel arrives after pending deletion',
      () async {
        final storage = _TestableLocalStorageService();
        await seedActiveTrip(storage);

        final expiresAtMs = 1700001810000;
        final nowMs = expiresAtMs + 2000;
        await storage.savePendingBgSos(
          countdownId: 'evt_race_cancel',
          expiresAtMs: expiresAtMs,
          createdAtMs: expiresAtMs - 5000,
          tripId: 'trip_202',
          destination: 'Library',
          totalDurationSeconds: 1800,
        );

        // Inject UI cancel tombstone right AFTER pending record is deleted
        // and BEFORE the final pre-SMS reload check.
        storage.onAfterClearPendingBgSos = () async {
          await storage.saveCancelledBgSosId('evt_race_cancel');
        };

        var dispatchCount = 0;
        final events = <Map<String, dynamic>>[];
        final controller = BackgroundSosCountdownController(
          storage: storage,
          nowProvider: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
          emitEvent: (e, p) => events.add({'event': e, 'payload': p}),
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async {},
          executeManualSosDispatch: (_, __) async {
            dispatchCount++;
            return const BgEmergencyDispatchResult(
              success: true,
              sentList: ['Mom'],
            );
          },
        );

        await controller.recoverPendingSosIfAny();
        expect(dispatchCount, 0);
        expect(
          events.any(
            (e) =>
                e['event'] == 'sosCancelled' &&
                e['payload']['countdownId'] == 'evt_race_cancel',
          ),
          isTrue,
        );
      },
    );

    test(
      'recovery guard (_isRecoveringBgSos) blocks overlapping notification action',
      () async {
        final storage = const LocalStorageService();
        await seedActiveTrip(storage);

        final expiresAtMs = 1700001810000;
        final nowMs = expiresAtMs + 1000;
        await storage.savePendingBgSos(
          countdownId: 'evt_overlap_1',
          expiresAtMs: expiresAtMs,
          createdAtMs: expiresAtMs - 5000,
          tripId: 'trip_202',
          destination: 'Library',
          totalDurationSeconds: 1800,
        );

        final gate = Completer<BgEmergencyDispatchResult>();
        late BackgroundSosCountdownController controller;
        bool? overlapResult;

        controller = BackgroundSosCountdownController(
          storage: storage,
          nowProvider: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
          emitEvent: (_, __) {},
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async {},
          executeManualSosDispatch: (_, __) async {
            expect(controller.isRecovering, isTrue);
            overlapResult = await controller.startCountdownFromAction({
              'isActive': true,
              'tripId': 'trip_202',
              'destination': 'Library',
            });
            return gate.future;
          },
        );

        final recoveryFuture = controller.recoverPendingSosIfAny();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        gate.complete(
          const BgEmergencyDispatchResult(success: true, sentList: ['Mom']),
        );
        await recoveryFuture;

        expect(overlapResult, isFalse);
        expect(controller.isRecovering, isFalse);
      },
    );
  });

  // =========================================================================
  // 3. UI Result States (EmergencyAlertScreen Delegate Mode)
  // =========================================================================
  group('EmergencyAlertScreen Delegate Result States', () {
    testWidgets(
      'reaching zero alone never shows SMS Sent; shows sent only after result arrives',
      (tester) async {
        final resultCompleter = Completer<EmergencyDispatchUiStatus>();

        await tester.pumpWidget(
          MaterialApp(
            home: EmergencyAlertScreen(
              isManualSos: true,
              initialCountdownSeconds: 1,
              skipCompletionDelay: true,
              onExecute: () async {},
              onCancel: () {},
              onExecuteWithResult: () => resultCompleter.future,
            ),
          ),
        );

        // Initial synchronized countdown is 1 (not 5)
        expect(find.text('1'), findsOneWidget);
        expect(find.text('SMS Sent & Location Shared'), findsNothing);

        // Countdown reaches 0 -> waiting/spinner state, NOT "SMS Sent"
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('Sending Alert...'), findsOneWidget);
        expect(find.text('SMS Sent & Location Shared'), findsNothing);

        // Resolve with confirmed sent result
        resultCompleter.complete(EmergencyDispatchUiStatus.sent);
        await tester.pumpAndSettle();
        expect(find.text('SMS Sent & Location Shared'), findsOneWidget);
      },
    );

    testWidgets(
      'failed dispatch shows failure status and never SMS Sent',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: EmergencyAlertScreen(
              isManualSos: true,
              initialCountdownSeconds: 0,
              skipCompletionDelay: true,
              onExecute: () async {},
              onCancel: () {},
              onExecuteWithResult: () async => EmergencyDispatchUiStatus.failed,
            ),
          ),
        );

        await tester.pumpAndSettle();
        expect(find.text('Failed to Send Emergency SMS'), findsOneWidget);
        expect(find.text('SMS Sent & Location Shared'), findsNothing);
      },
    );

    testWidgets(
      'missing dispatch result shows statusUnavailable and never SMS Sent',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: EmergencyAlertScreen(
              isManualSos: true,
              initialCountdownSeconds: 0,
              skipCompletionDelay: true,
              onExecute: () async {},
              onCancel: () {},
              onExecuteWithResult: () async =>
                  EmergencyDispatchUiStatus.statusUnavailable,
            ),
          ),
        );

        await tester.pumpAndSettle();
        expect(
          find.text('Alert Status Unavailable\nCheck Notifications'),
          findsOneWidget,
        );
        expect(find.text('SMS Sent & Location Shared'), findsNothing);
      },
    );

    testWidgets(
      'rejected cancellation transitions to awaiting dispatch result instead of popping cancelled',
      (tester) async {
        final dispatchCompleter = Completer<EmergencyDispatchUiStatus>();

        await tester.pumpWidget(
          MaterialApp(
            home: EmergencyAlertScreen(
              isManualSos: true,
              initialCountdownSeconds: 3,
              skipCompletionDelay: true,
              onExecute: () async {},
              onCancel: () {},
              onExecuteWithResult: () => dispatchCompleter.future,
              onCancelWithResult: () async =>
                  EmergencyCancelUiOutcome.rejectedDispatchStarted,
            ),
          ),
        );

        expect(find.text('3'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pump();

        // Should now be waiting for actual dispatch result, still mounted
        expect(find.text('Sending Alert...'), findsOneWidget);

        dispatchCompleter.complete(EmergencyDispatchUiStatus.sent);
        await tester.pumpAndSettle();
        expect(find.text('SMS Sent & Location Shared'), findsOneWidget);
      },
    );
  });

  // =========================================================================
  // 4. Coordinates and Emergency Event IDs
  // =========================================================================
  group('Coordinates, Unique Event IDs, and History Semantics', () {
    test(
      'FirebaseService.generateEmergencyEventId produces unique CSPRNG evt_<ms>_<16hex> IDs',
      () {
        final ids = <String>{};
        final pattern = RegExp(r'^evt_\d+_[0-9a-f]{16}$');
        for (var i = 0; i < 50; i++) {
          final id = FirebaseService.generateEmergencyEventId();
          expect(pattern.hasMatch(id), isTrue, reason: 'Unexpected format: $id');
          ids.add(id);
        }
        expect(ids.length, 50);
      },
    );

    test(
      'EmergencyDispatchService omits unavailable coordinates (never substitutes 0,0) and preserves genuine (0,0)',
      () async {
        final loggedEvents = <Map<String, dynamic>>[];
        final firebase = FirebaseService.forTesting(
          currentUidOverride: () => 'uid_test',
          installationIdOverride: () async => 'install_1',
          emergencyWriteOverride: (eventId, payload) async {
            loggedEvents.add({'eventId': eventId, 'payload': payload});
          },
          localCacheExistsOverride: (_) async => true,
        );

        // 1. Unavailable GPS -> coordinates omitted in Firestore payload
        final unavailableLocation = LocationService.forTesting(
          checkPermission: () async => LocationPermission.denied,
          isLocationServiceEnabled: () async => true,
          getLastKnownPosition: () async => null,
        );
        final sms1 = _SpySmsAlertService();
        final dispatch1 = EmergencyDispatchService(
          locationService: unavailableLocation,
          smsAlertService: sms1,
          firebaseService: firebase,
        );

        await dispatch1.executeManualSosDispatch(tripId: null);
        expect(sms1.manualSosCalls.length, 1);
        expect(sms1.manualSosCalls.first['latitude'], isNull);
        expect(sms1.manualSosCalls.first['longitude'], isNull);

        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(loggedEvents.length, 1);
        final payload1 = loggedEvents.first['payload'] as Map<String, dynamic>;
        expect(payload1.containsKey('latitude'), isFalse);
        expect(payload1.containsKey('longitude'), isFalse);

        // 2. Genuine (0, 0) GPS -> preserved in SMS and Firestore payload
        final zeroZeroPos = Position(
          longitude: 0.0,
          latitude: 0.0,
          timestamp: DateTime.now(),
          accuracy: 5.0,
          altitude: 0.0,
          altitudeAccuracy: 0.0,
          heading: 0.0,
          headingAccuracy: 0.0,
          speed: 0.0,
          speedAccuracy: 0.0,
        );
        final validZeroZeroLocation = LocationService.forTesting(
          checkPermission: () async => LocationPermission.always,
          isLocationServiceEnabled: () async => true,
          getPositionStream: (_) => Stream.value(zeroZeroPos),
          getCurrentPosition: (_) async => zeroZeroPos,
          getLastKnownPosition: () async => null,
        );
        final sms2 = _SpySmsAlertService();
        final dispatch2 = EmergencyDispatchService(
          locationService: validZeroZeroLocation,
          smsAlertService: sms2,
          firebaseService: firebase,
        );

        await dispatch2.executeManualSosDispatch(tripId: null);
        expect(sms2.manualSosCalls.first['latitude'], 0.0);
        expect(sms2.manualSosCalls.first['longitude'], 0.0);

        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(loggedEvents.length, 2);
        final payload2 = loggedEvents[1]['payload'] as Map<String, dynamic>;
        expect(payload2['latitude'], 0.0);
        expect(payload2['longitude'], 0.0);
      },
    );

    test(
      'multiple emergencies during one trip use distinct Firestore event IDs while upserting 1 TripRecord; idle SOS stays separate',
      () async {
        final loggedEventIds = <String>[];
        final loggedTripIds = <String>[];
        final firebase = FirebaseService.forTesting(
          currentUidOverride: () => 'uid_test',
          installationIdOverride: () async => 'install_1',
          emergencyWriteOverride: (eventId, payload) async {
            loggedEventIds.add(eventId);
            loggedTripIds.add(payload['tripId'] as String);
          },
          localCacheExistsOverride: (_) async => true,
        );
        final unavailableLocation = LocationService.forTesting(
          checkPermission: () async => LocationPermission.denied,
          isLocationServiceEnabled: () async => true,
          getLastKnownPosition: () async => null,
        );
        final storage = const LocalStorageService();

        final dispatch = EmergencyDispatchService(
          locationService: unavailableLocation,
          smsAlertService: _SpySmsAlertService(),
          storageService: storage,
          firebaseService: firebase,
        );

        // Two emergencies during the same active trip
        await dispatch.executeManualSosDispatch(
          tripId: 'trip_active_1',
          destination: 'Main Building',
          totalDuration: const Duration(minutes: 30),
        );
        await dispatch.executeManualSosDispatch(
          tripId: 'trip_active_1',
          destination: 'Main Building',
          totalDuration: const Duration(minutes: 30),
        );

        // One idle SOS
        await dispatch.executeManualSosDispatch(tripId: null);

        await Future<void>.delayed(const Duration(milliseconds: 50));

        // 3 distinct Firestore emergency event IDs
        expect(loggedEventIds.length, 3);
        expect(loggedEventIds.toSet().length, 3);
        expect(loggedTripIds, ['trip_active_1', 'trip_active_1', '']);

        // Local history has 1 upserted row for trip_active_1 + 1 separate row for idle SOS
        final history = await storage.readTripHistory();
        expect(history.length, 2);
        expect(history.where((t) => t.id == 'trip_active_1').length, 1);
        expect(history.where((t) => t.id == loggedEventIds[2]).length, 1);

        // Invalid/partial/non-finite coordinates remain rejected by shared validator
        expect(
          validateCoordinates(14.5, null).state,
          CoordinateState.invalid,
        );
        expect(
          validateCoordinates(double.nan, 120.9).state,
          CoordinateState.invalid,
        );
        expect(
          validateCoordinates(91.0, 120.9).state,
          CoordinateState.invalid,
        );
      },
    );
  });

  // =========================================================================
  // 5. Offline Recovery Regression Tests
  // =========================================================================
  group('Offline Firestore saveOrUpdateTrip Handling', () {
    test(
      'returns pendingOrTimedOut within bounded timeout and observes delayed success',
      () async {
        final pendingWrite = Completer<void>();
        final observedOutcomes = <FirestoreWriteStatus>[];

        final firebase = FirebaseService.forTesting(
          currentUidOverride: () => 'uid_offline',
          installationIdOverride: () async => 'install_offline',
          tripWriteOverride: (tripId, payload) => pendingWrite.future,
          onTripWriteOutcome: (_, status, __) => observedOutcomes.add(status),
        );

        final sw = Stopwatch()..start();
        final status = await firebase.saveOrUpdateTrip(
          tripId: 'trip_offline_1',
          destination: 'Campus',
          estimatedTravelMinutes: 30,
          startedAt: DateTime(2026, 1, 1, 8, 0),
          status: 'help_requested',
          writeTimeout: const Duration(milliseconds: 60),
        );
        sw.stop();

        expect(status, FirestoreWriteStatus.pendingOrTimedOut);
        expect(status, isNot(FirestoreWriteStatus.acknowledged));
        expect(sw.elapsedMilliseconds, lessThan(500));
        expect(observedOutcomes, [FirestoreWriteStatus.pendingOrTimedOut]);

        // Underlying write later succeeds when connectivity returns
        pendingWrite.complete();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(observedOutcomes, [
          FirestoreWriteStatus.pendingOrTimedOut,
          FirestoreWriteStatus.acknowledged,
        ]);
      },
    );

    test(
      'observes delayed failure without unhandled asynchronous errors',
      () async {
        final pendingWrite = Completer<void>();
        final observedOutcomes = <FirestoreWriteStatus>[];
        Object? observedError;

        final firebase = FirebaseService.forTesting(
          currentUidOverride: () => 'uid_offline',
          installationIdOverride: () async => 'install_offline',
          tripWriteOverride: (tripId, payload) => pendingWrite.future,
          onTripWriteOutcome: (_, status, err) {
            observedOutcomes.add(status);
            if (err != null) observedError = err;
          },
        );

        final status = await firebase.saveOrUpdateTrip(
          tripId: 'trip_offline_fail',
          destination: 'Campus',
          estimatedTravelMinutes: 30,
          startedAt: DateTime(2026, 1, 1, 8, 0),
          status: 'help_requested',
          writeTimeout: const Duration(milliseconds: 50),
        );

        expect(status, FirestoreWriteStatus.pendingOrTimedOut);

        // Underlying write later rejects; must be caught cleanly with no unhandled error
        pendingWrite.completeError(Exception('PERMISSION_DENIED'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(observedOutcomes.last, FirestoreWriteStatus.failed);
        expect(observedError.toString(), contains('PERMISSION_DENIED'));
      },
    );
  });

  group('Offline Background Emergency Cleanup Ordering', () {
    test(
      'local deactivation, history, sosDispatched, and cleanup complete promptly when Firestore hangs offline',
      () async {
        final storage = const LocalStorageService();
        await storage.saveActiveTrip(
          isActive: true,
          destination: 'Campus Gate',
          totalDurationSeconds: 1800,
          expectedArrivalAtMs: 1700001800000,
          isArrived: false,
          isTimeoutWarning: true,
          safetyCheckDeadlineMs: 1700001890000,
          tripId: 'trip_offline_sos',
          startedAtMs: 1700000000000,
        );

        // Never-completing Firestore writes (simulating offline device)
        final neverTripWrite = Completer<void>();
        final neverEventWrite = Completer<void>();
        final firebase = FirebaseService.forTesting(
          currentUidOverride: () => 'uid_offline',
          installationIdOverride: () async => 'install_offline',
          tripWriteOverride: (_, __) => neverTripWrite.future,
          emergencyWriteOverride: (_, __) => neverEventWrite.future,
          localCacheExistsOverride: (_) async => false,
          cachePollDelays: const [Duration(milliseconds: 20)],
        );

        final events = <Map<String, dynamic>>[];
        var localCleanupCalled = false;
        var postDispatchCleanupCalled = false;

        final controller = BackgroundSosCountdownController(
          storage: storage,
          countdownDuration: const Duration(milliseconds: 40),
          emitEvent: (e, p) => events.add({'event': e, 'payload': p}),
          onBeforeCountdownStart: () async {},
          onRestoreSafetyCheck: () async {},
          executeManualSosDispatch: (snapshot, countdownId) async {
            await finalizeBackgroundEmergencyPostSms(
              storage: storage,
              firebaseService: firebase,
              emergencyEventId: FirebaseService.generateEmergencyEventId(),
              tripId: snapshot['tripId'] as String,
              destination: snapshot['destination'] as String,
              totalDurationSeconds: snapshot['totalDurationSeconds'] as int,
              startedAtMs: snapshot['startedAtMs'] as int?,
              expectedArrivalAtMs: snapshot['expectedArrivalAtMs'] as int?,
              effectiveIsManualSos: true,
              freshIsArrived: false,
              wasExtended: false,
              latitude: null,
              longitude: null,
              firestoreWriteTimeout: const Duration(milliseconds: 60),
              onLocalCleanup: () async {
                localCleanupCalled = true;
              },
            );
            return const BgEmergencyDispatchResult(
              success: true,
              sentList: ['Mom'],
            );
          },
          onAfterDispatchComplete: () async {
            postDispatchCleanupCalled = true;
          },
        );

        final activeTrip = await storage.readActiveTrip();
        await controller.startCountdownFromAction(activeTrip);

        // Wait for 40ms countdown + ~120ms bounded Firestore waits
        await Future<void>.delayed(const Duration(milliseconds: 300));

        // Local trip must be inactive, history saved, and claimAutomaticEscalation blocked
        expect(await storage.readActiveTrip(), isNull);
        expect(await storage.claimAutomaticEscalation(), isFalse);
        final history = await storage.readTripHistory();
        expect(history.any((t) => t.id == 'trip_offline_sos' && t.status == 'Need Help'), isTrue);
        expect(localCleanupCalled, isTrue);
        expect(postDispatchCleanupCalled, isTrue);

        // sosDispatched emitted promptly reflecting SMS success
        expect(
          events.any(
            (e) =>
                e['event'] == 'sosDispatched' &&
                e['payload']['success'] == true &&
                (e['payload']['sentList'] as List).contains('Mom'),
          ),
          isTrue,
        );
      },
    );
  });

  group('EmergencyAlertScreen Wall-Clock Deadline Restoration', () {
    testWidgets(
      'tracks expiresAtMs across simulated background pause and transitions immediately if elapsed',
      (tester) async {
        var currentMs = 1700000000000;
        final expiresAtMs = currentMs + 5000;
        final resultCompleter = Completer<EmergencyDispatchUiStatus>();

        await tester.pumpWidget(
          MaterialApp(
            home: EmergencyAlertScreen(
              isManualSos: true,
              expiresAtMs: expiresAtMs,
              nowProvider: () => DateTime.fromMillisecondsSinceEpoch(currentMs),
              skipCompletionDelay: true,
              onExecute: () async {},
              onCancel: () {},
              onExecuteWithResult: () => resultCompleter.future,
            ),
          ),
        );

        // 5 seconds remaining initially
        expect(find.text('5'), findsOneWidget);

        // Simulate app paused in background for 3 seconds, then resumed
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        currentMs += 3000;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();

        // Must show 2 remaining (never restart at 5)
        expect(find.text('2'), findsOneWidget);
        expect(find.text('5'), findsNothing);

        // Simulate app paused past the deadline, then resumed
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        currentMs += 3000; // now 1s past expiresAtMs
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();

        // Must immediately transition to executing/waiting state (never show SMS Sent)
        expect(find.text('Sending Alert...'), findsOneWidget);
        expect(find.text('SMS Sent & Location Shared'), findsNothing);

        resultCompleter.complete(EmergencyDispatchUiStatus.sent);
        await tester.pumpAndSettle();
        expect(find.text('SMS Sent & Location Shared'), findsOneWidget);
      },
    );

    testWidgets(
      'existing in-app countdown without expiresAtMs remains unchanged at 5 seconds',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: EmergencyAlertScreen(
              isManualSos: true,
              skipCompletionDelay: true,
              onExecute: () async {},
              onCancel: () {},
            ),
          ),
        );

        expect(find.text('5'), findsOneWidget);
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('4'), findsOneWidget);
      },
    );
  });

  group('Dashboard Lifecycle Reconciliation on Resume', () {
    testWidgets(
      'resets UI to idle when persisted trip is inactive, preserves active trip, and is safe when disposed',
      (tester) async {
        final storage = const LocalStorageService();
        await storage.saveWalkthroughCompleted(true);
        await storage.saveActiveTrip(
          isActive: true,
          destination: 'Campus',
          totalDurationSeconds: 1800,
          expectedArrivalAtMs:
              DateTime.now().add(const Duration(minutes: 20)).millisecondsSinceEpoch,
          isArrived: false,
          tripId: 'trip_live_1',
          startedAtMs: DateTime.now().millisecondsSinceEpoch,
        );

        final homeKey = GlobalKey<HomeScreenState>();
        await tester.pumpWidget(MaterialApp(home: HomeScreen(key: homeKey)));
        await tester.pumpAndSettle();

        final state = homeKey.currentState!;
        expect(state.tripActive, isTrue);
        expect(state.tripId, 'trip_live_1');

        // 1. Both UI and persisted state are active -> preserves trip
        await state.reconcileStateOnResumeForTesting();
        await tester.pump();
        expect(state.tripActive, isTrue);
        expect(state.tripId, 'trip_live_1');

        // 2. Persisted trip becomes inactive in background -> resets UI to idle
        await storage.saveActiveTrip(isActive: false);
        await state.reconcileStateOnResumeForTesting();
        await tester.pump();
        expect(state.tripActive, isFalse);
        expect(state.tripId, isEmpty);

        // 3. Disposed dashboard does not throw or call setState()
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();
        await expectLater(
          state.reconcileStateOnResumeForTesting(),
          completes,
        );
      },
    );
  });

  // =========================================================================
  // 6. Cross-Isolate Trip History Refresh Regression Tests
  // =========================================================================
  group('Cross-Isolate Trip History Reload and Refresh', () {
    test(
      'readTripHistory reloads SharedPreferences and observes external cross-isolate SOS Widget write',
      () async {
        const storage = LocalStorageService();

        // Prime this isolate's SharedPreferences cache with empty history.
        final initial = await storage.readTripHistory();
        expect(initial, isEmpty);

        // Simulate SosEmergencyActivity writing directly to the platform store
        // (bypassing this isolate's already-primed SharedPreferences._preferenceCache).
        final sosRecord = TripRecord(
          id: 'evt_widget_1',
          destination: 'Manual SOS',
          durationMinutes: 0,
          status: 'Manual SOS',
          timestamp: DateTime.now(),
        );
        SharedPreferences.setMockInitialValues({
          'trip_history_json': jsonEncode([sosRecord.toJson()]),
        });

        // readTripHistory() must reload and immediately surface the external SOS record.
        final reloaded = await storage.readTripHistory();
        expect(reloaded.length, 1);
        expect(reloaded.first.id, 'evt_widget_1');
        expect(reloaded.first.status, 'Manual SOS');
      },
    );

    test(
      'FirebaseService.refreshLocalTrips publishes newly persisted cross-isolate SOS record to getTripsStream',
      () async {
        final firebase = FirebaseService();
        final emissions = <List<TripRecord>>[];
        final sub = firebase.getTripsStream().listen(emissions.add);
        addTearDown(sub.cancel);

        await Future<void>.delayed(const Duration(milliseconds: 30));

        // Simulate external SOS Widget write to platform store.
        final sosRecord = TripRecord(
          id: 'evt_widget_stream_1',
          destination: 'Manual SOS',
          durationMinutes: 0,
          status: 'Manual SOS',
          timestamp: DateTime.now(),
        );
        SharedPreferences.setMockInitialValues({
          'trip_history_json': jsonEncode([sosRecord.toJson()]),
        });

        await firebase.refreshLocalTrips();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(emissions, isNotEmpty);
        expect(
          emissions.last.any((t) => t.id == 'evt_widget_stream_1'),
          isTrue,
        );
      },
    );

    test(
      'no stale-cache overwrite: saving a MainActivity trip after an external SOS Widget write preserves both',
      () async {
        const storage = LocalStorageService();

        // Prime MainActivity cache before SOS Widget runs.
        expect(await storage.readTripHistory(), isEmpty);

        // Simulate external SOS Widget write to platform store.
        final sosRecord = TripRecord(
          id: 'evt_widget_preserve',
          destination: 'Manual SOS',
          durationMinutes: 0,
          status: 'Manual SOS',
          timestamp: DateTime.now(),
        );
        SharedPreferences.setMockInitialValues({
          'trip_history_json': jsonEncode([sosRecord.toJson()]),
        });

        // MainActivity reads history and appends a new completed trip.
        final current = await storage.readTripHistory();
        final mainTrip = TripRecord(
          id: 'trip_main_after_widget',
          destination: 'Campus',
          durationMinutes: 25,
          status: 'Arrived Safely',
          timestamp: DateTime.now(),
        );
        await storage.saveTripHistory([...current, mainTrip]);

        final finalHistory = await storage.readTripHistory();
        expect(finalHistory.length, 2);
        expect(finalHistory.any((t) => t.id == 'evt_widget_preserve'), isTrue);
        expect(
          finalHistory.any((t) => t.id == 'trip_main_after_widget'),
          isTrue,
        );
      },
    );

    test(
      'offline Firestore logEmergencyEvent timeout does not block local history persistence or executeManualSosDispatch completion',
      () async {
        final neverCompletes = Completer<void>();
        final firebase = FirebaseService.forTesting(
          currentUidOverride: () => 'uid_widget_offline',
          installationIdOverride: () async => 'install_widget_offline',
          emergencyWriteOverride: (_, __) => neverCompletes.future,
          localCacheExistsOverride: (_) async => false,
          cachePollDelays: const [Duration(milliseconds: 20)],
        );
        final unavailableLocation = LocationService.forTesting(
          checkPermission: () async => LocationPermission.denied,
          isLocationServiceEnabled: () async => true,
          getLastKnownPosition: () async => null,
        );
        const storage = LocalStorageService();
        final dispatch = EmergencyDispatchService(
          locationService: unavailableLocation,
          smsAlertService: _SpySmsAlertService(),
          storageService: storage,
          firebaseService: firebase,
          eventIdGenerator: () => 'evt_widget_offline_1',
        );

        final sw = Stopwatch()..start();
        final sent = await dispatch.executeManualSosDispatch(tripId: null);
        sw.stop();

        // Completes within bounded 2s writeTimeout without hanging.
        expect(sent, ['Mom']);
        expect(sw.elapsedMilliseconds, lessThan(4000));

        // Local history record is already persisted despite offline Firestore.
        final history = await storage.readTripHistory();
        expect(
          history.any(
            (t) => t.id == 'evt_widget_offline_1' && t.status == 'Manual SOS',
          ),
          isTrue,
        );
      },
    );
  });
}
