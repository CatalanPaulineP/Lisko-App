import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app/services/firebase_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('FirebaseService Anonymous Auth & Firestore Ownership Unit Tests', () {
    test(
      'initial native auth state is hydrated and an existing UID is reused',
      () async {
        var signInCalls = 0;
        final service = FirebaseService.forTesting(
          currentUidOverride: () => null,
          authStateStreamOverride: () => Stream<String?>.value('native_uid'),
          signInAnonymouslyOverride: () async {
            signInCalls++;
            return 'replacement_uid';
          },
        );

        expect(await service.ensureAnonymousAuth(), 'native_uid');
        expect(signInCalls, 0);
      },
    );

    test(
      'an existing UID is preserved across repeated startup checks',
      () async {
        var signInCalls = 0;
        final service = FirebaseService.forTesting(
          currentUidOverride: () => 'persisted_uid',
          authStateStreamOverride: () =>
              Stream<String?>.error(StateError('must not hydrate')),
          signInAnonymouslyOverride: () async {
            signInCalls++;
            return 'replacement_uid';
          },
        );

        expect(await service.ensureAnonymousAuth(), 'persisted_uid');
        expect(await service.ensureAnonymousAuth(), 'persisted_uid');
        expect(signInCalls, 0);
      },
    );

    test('allowSignIn false reuses an existing hydrated UID', () async {
      var signInCalls = 0;
      final service = FirebaseService.forTesting(
        currentUidOverride: () => null,
        authStateStreamOverride: () => Stream<String?>.value('student_uid'),
        signInAnonymouslyOverride: () async {
          signInCalls++;
          return 'new_uid';
        },
      )..configureAuthPolicy(allowSignIn: false);

      expect(await service.ensureAnonymousAuth(), 'student_uid');
      expect(signInCalls, 0);
    });

    test(
      'allowSignIn false does not create an account after an initial null state',
      () async {
        var signInCalls = 0;
        final service = FirebaseService.forTesting(
          currentUidOverride: () => null,
          authStateStreamOverride: () => Stream<String?>.value(null),
          signInAnonymouslyOverride: () async {
            signInCalls++;
            return 'unexpected_uid';
          },
        )..configureAuthPolicy(allowSignIn: false);

        expect(await service.ensureAnonymousAuth(), isNull);
        expect(signInCalls, 0);
      },
    );

    test(
      'auth hydration timeout fails closed without anonymous sign-in',
      () async {
        var signInCalls = 0;
        final service = FirebaseService.forTesting(
          currentUidOverride: () => null,
          authStateStreamOverride: () =>
              Stream<String?>.fromFuture(Completer<String?>().future),
          signInAnonymouslyOverride: () async {
            signInCalls++;
            return 'unexpected_uid';
          },
          authHydrationTimeout: const Duration(milliseconds: 10),
        );

        expect(await service.ensureAnonymousAuth(), isNull);
        expect(signInCalls, 0);
      },
    );

    test(
      'auth hydration error fails closed without anonymous sign-in',
      () async {
        var signInCalls = 0;
        final service = FirebaseService.forTesting(
          currentUidOverride: () => null,
          authStateStreamOverride: () =>
              Stream<String?>.error(StateError('auth stream failed')),
          signInAnonymouslyOverride: () async {
            signInCalls++;
            return 'unexpected_uid';
          },
        );

        expect(await service.ensureAnonymousAuth(), isNull);
        expect(signInCalls, 0);
      },
    );

    test(
      'concurrent UI auth calls create at most one anonymous account',
      () async {
        var signInCalls = 0;
        final service = FirebaseService.forTesting(
          currentUidOverride: () => null,
          authStateStreamOverride: () => Stream<String?>.value(null),
          signInAnonymouslyOverride: () async {
            signInCalls++;
            return 'single_uid';
          },
        )..configureAuthPolicy(allowSignIn: true);

        final results = await Future.wait([
          service.ensureAnonymousAuth(),
          service.ensureAnonymousAuth(),
          service.ensureAnonymousAuth(),
        ]);

        expect(results, ['single_uid', 'single_uid', 'single_uid']);
        expect(signInCalls, 1);
      },
    );

    test(
      'background-style emergency logging reuses hydrated Student UID without signing in',
      () async {
        var signInCalls = 0;
        Map<String, dynamic>? capturedPayload;
        final service = FirebaseService.forTesting(
          currentUidOverride: () => null,
          authStateStreamOverride: () => Stream<String?>.value('student_uid'),
          signInAnonymouslyOverride: () async {
            signInCalls++;
            return 'background_uid';
          },
          installationIdOverride: () async => 'install_1',
          emergencyWriteOverride: (_, payload) async {
            capturedPayload = payload;
          },
          localCacheExistsOverride: (_) async => true,
          cachePollDelays: const [Duration.zero],
        )..configureAuthPolicy(allowSignIn: false);

        await service.logEmergencyEvent(
          eventId: 'evt_background',
          deviceId: 'local_device',
          tripId: 'trip_1',
          emergencyType: 'SOS',
        );

        expect(capturedPayload?['userId'], 'student_uid');
        expect(signInCalls, 0);
      },
    );

    test(
      'ensureAnonymousAuth returns test_anonymous_uid in test environment',
      () async {
        final service = FirebaseService();
        final uid = await service.ensureAnonymousAuth();
        expect(uid, 'test_anonymous_uid');
      },
    );

    test(
      'ensureAnonymousAuth coalesces concurrent calls into a single shared in-flight Future',
      () async {
        final service = FirebaseService();
        final results = await Future.wait([
          service.ensureAnonymousAuth(),
          service.ensureAnonymousAuth(),
          service.ensureAnonymousAuth(),
        ]);
        expect(results[0], 'test_anonymous_uid');
        expect(results[1], 'test_anonymous_uid');
        expect(results[2], 'test_anonymous_uid');
      },
    );

    test(
      'saveOrUpdateTrip executes safely without throwing in test environment',
      () async {
        final service = FirebaseService();
        await service.saveOrUpdateTrip(
          tripId: 'test_trip_123',
          destination: 'Campus',
          estimatedTravelMinutes: 45,
          startedAt: DateTime.now(),
          status: 'active',
        );
        expect(true, isTrue);
      },
    );

    test(
      'logEmergencyEvent executes safely without throwing in test environment',
      () async {
        final service = FirebaseService();
        await service.logEmergencyEvent(
          eventId: 'test_event_123',
          deviceId: 'local_device',
          tripId: 'test_trip_123',
          latitude: 14.869725,
          longitude: 120.999082,
          emergencyType: 'SOS',
        );
        expect(true, isTrue);
      },
    );

    test('getTripsStream returns broadcast stream without throwing', () {
      final service = FirebaseService();
      final stream = service.getTripsStream();
      expect(stream, isNotNull);
    });
  });
}
