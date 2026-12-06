import 'dart:async';
import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_app/services/coordinate_validator.dart';
import 'package:flutter_app/services/firebase_service.dart';
import 'package:flutter_app/services/local_storage_service.dart';
import 'package:flutter_app/services/location_service.dart';
import 'package:flutter_app/services/sms_alert_service.dart';

Position _makePosition({
  required double latitude,
  required double longitude,
  required DateTime timestamp,
  double accuracy = 10.0,
}) {
  return Position(
    longitude: longitude,
    latitude: latitude,
    timestamp: timestamp,
    accuracy: accuracy,
    altitude: 0.0,
    altitudeAccuracy: 0.0,
    heading: 0.0,
    headingAccuracy: 0.0,
    speed: 0.0,
    speedAccuracy: 0.0,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('CoordinateValidator', () {
    test('accepts valid nonzero coordinates and exact geographic bounds', () {
      expect(validateCoordinates(14.869725, 120.999082).isValid, isTrue);
      expect(validateCoordinates(-90.0, -180.0).isValid, isTrue);
      expect(validateCoordinates(90.0, 180.0).isValid, isTrue);
      expect(validateCoordinates(-90.0, 180.0).isValid, isTrue);
      expect(validateCoordinates(90.0, -180.0).isValid, isTrue);
    });

    test('accepts genuine (0, 0) coordinates', () {
      final result = validateCoordinates(0.0, 0.0);
      expect(result.state, CoordinateState.valid);
      expect(result.isValid, isTrue);
      expect(result.latitude, 0.0);
      expect(result.longitude, 0.0);
    });

    test('classifies null/null as unavailable', () {
      final result = validateCoordinates(null, null);
      expect(result.state, CoordinateState.unavailable);
      expect(result.isUnavailable, isTrue);
      expect(result.isValid, isFalse);
      expect(result.isInvalid, isFalse);
    });

    test('classifies partial, non-finite, and out-of-range coordinates as invalid', () {
      expect(validateCoordinates(14.8, null).state, CoordinateState.invalid);
      expect(validateCoordinates(null, 120.9).state, CoordinateState.invalid);
      expect(validateCoordinates(double.nan, 120.9).state, CoordinateState.invalid);
      expect(validateCoordinates(14.8, double.nan).state, CoordinateState.invalid);
      expect(validateCoordinates(double.infinity, 120.9).state, CoordinateState.invalid);
      expect(validateCoordinates(14.8, double.negativeInfinity).state, CoordinateState.invalid);
      expect(validateCoordinates(90.0001, 120.9).state, CoordinateState.invalid);
      expect(validateCoordinates(-90.0001, 120.9).state, CoordinateState.invalid);
      expect(validateCoordinates(14.8, 180.0001).state, CoordinateState.invalid);
      expect(validateCoordinates(14.8, -180.0001).state, CoordinateState.invalid);
    });
  });

  group('LocationService — validation, background safety, freshness & trip matching', () {
    final baseNow = DateTime(2026, 12, 5, 12, 0, 0);

    test('accepts genuine (0, 0) live GPS coordinates', () async {
      final zeroPos = _makePosition(
        latitude: 0.0,
        longitude: 0.0,
        timestamp: baseNow,
      );
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) => Stream.value(zeroPos),
        getCurrentPosition: (_) => Completer<Position>().future,
        getLastKnownPosition: () async => null,
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation();
      expect(result.hasValidCoordinates, isTrue);
      expect(result.latitude, 0.0);
      expect(result.longitude, 0.0);
      expect(result.source, EmergencyLocationSource.liveFix);
      expect(result.isFreshFix, isTrue);
      expect(result.isFallbackLocation, isFalse);
      expect(result.locationError, isNull);
    });

    test('returns Permission Denied without requesting UI permissions', () async {
      bool serviceChecked = false;
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.denied,
        isLocationServiceEnabled: () async {
          serviceChecked = true;
          return true;
        },
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation();
      expect(result.hasValidCoordinates, isFalse);
      expect(result.coordinateState, CoordinateState.unavailable);
      expect(result.locationError, 'Permission Denied');
      expect(result.source, EmergencyLocationSource.none);
      expect(serviceChecked, isFalse);
    });

    test('returns GPS Disabled when location service is off', () async {
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.always,
        isLocationServiceEnabled: () async => false,
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation();
      expect(result.hasValidCoordinates, isFalse);
      expect(result.locationError, 'GPS Disabled');
      expect(result.source, EmergencyLocationSource.none);
    });

    test('fails fast without hanging for maxWait when both live acquisition methods error', () async {
      final stopwatch = Stopwatch()..start();
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) => Stream<Position>.error(Exception('FGS SecurityException')),
        getCurrentPosition: (_) => Future<Position>.error(Exception('FGS SecurityException')),
        getLastKnownPosition: () async => null,
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation(
        maxWait: const Duration(seconds: 12),
      );
      stopwatch.stop();

      expect(result.hasValidCoordinates, isFalse);
      expect(result.locationError, 'Location Unavailable');
      expect(stopwatch.elapsedMilliseconds, lessThan(2000));
    });

    test('background-safe mode (allowPositionStream: false) acquires via one-shot without opening a stream', () async {
      bool streamCalled = false;
      final livePos = _makePosition(
        latitude: 14.8697,
        longitude: 120.9991,
        timestamp: baseNow,
      );
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) {
          streamCalled = true;
          return const Stream<Position>.empty();
        },
        getCurrentPosition: (_) async => livePos,
        getLastKnownPosition: () async => null,
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation(
        allowPositionStream: false,
      );
      expect(streamCalled, isFalse);
      expect(result.hasValidCoordinates, isTrue);
      expect(result.source, EmergencyLocationSource.liveFix);
    });

    test('rejects invalid live coordinates (NaN / out-of-range) and falls back to fresh last-known', () async {
      final invalidLive = _makePosition(
        latitude: 95.0,
        longitude: 120.9,
        timestamp: baseNow,
      );
      final freshLastKnown = _makePosition(
        latitude: 14.8192,
        longitude: 120.9610,
        timestamp: baseNow.subtract(const Duration(minutes: 2)),
      );
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) => Stream.value(invalidLive),
        getCurrentPosition: (_) async => _makePosition(
          latitude: double.nan,
          longitude: 120.9,
          timestamp: baseNow,
        ),
        getLastKnownPosition: () async => freshLastKnown,
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation(
        maxWait: const Duration(seconds: 5),
      );
      expect(result.hasValidCoordinates, isTrue);
      expect(result.latitude, 14.8192);
      expect(result.longitude, 120.9610);
      expect(result.source, EmergencyLocationSource.lastKnown);
      expect(result.isFallbackLocation, isTrue);
      expect(result.isFreshFix, isFalse);
      expect(result.capturedAt, freshLastKnown.timestamp);
    });

    test('rejects stale OS last-known position older than 5-minute TTL', () async {
      final staleLastKnown = _makePosition(
        latitude: 14.8192,
        longitude: 120.9610,
        timestamp: baseNow.subtract(const Duration(minutes: 6)),
      );
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) => Stream<Position>.error(Exception('no signal')),
        getCurrentPosition: (_) => Future<Position>.error(Exception('no signal')),
        getLastKnownPosition: () async => staleLastKnown,
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation();
      expect(result.hasValidCoordinates, isFalse);
      expect(result.source, EmergencyLocationSource.none);
      expect(result.locationError, 'Location Unavailable');
    });

    test('idle SOS (null/empty tripId) never uses in-memory or SharedPreferences cached trip coordinates', () async {
      const storage = LocalStorageService();
      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Campus',
        tripId: 'trip_old_1',
        cachedLat: 14.85,
        cachedLng: 120.98,
        cachedLocationAtMs: baseNow.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch,
      );

      final cachedPos = _makePosition(
        latitude: 14.85,
        longitude: 120.98,
        timestamp: baseNow.subtract(const Duration(minutes: 1)),
      );
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) => Stream<Position>.error(Exception('no gps')),
        getCurrentPosition: (_) => Future<Position>.error(Exception('no gps')),
        getLastKnownPosition: () async => null,
        storageService: storage,
        nowProvider: () => baseNow,
      );

      final resultNullTrip = await service.acquireEmergencyLocation(
        cachedTripPosition: cachedPos,
        tripId: null,
      );
      expect(resultNullTrip.hasValidCoordinates, isFalse);

      final resultEmptyTrip = await service.acquireEmergencyLocation(
        cachedTripPosition: cachedPos,
        tripId: '',
      );
      expect(resultEmptyTrip.hasValidCoordinates, isFalse);
    });

    test('rejects cached trip coordinates when tripId does not match active trip', () async {
      const storage = LocalStorageService();
      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Campus',
        tripId: 'trip_A',
        cachedLat: 14.85,
        cachedLng: 120.98,
        cachedLocationAtMs: baseNow.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch,
      );

      final tripAPos = _makePosition(
        latitude: 14.85,
        longitude: 120.98,
        timestamp: baseNow.subtract(const Duration(minutes: 1)),
      );
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) => Stream<Position>.error(Exception('no gps')),
        getCurrentPosition: (_) => Future<Position>.error(Exception('no gps')),
        getLastKnownPosition: () async => null,
        storageService: storage,
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation(
        cachedTripPosition: tripAPos,
        cachedTripPositionTripId: 'trip_A',
        tripId: 'trip_B',
      );
      expect(result.hasValidCoordinates, isFalse);
      expect(result.source, EmergencyLocationSource.none);
    });

    test('rejects stale or untimestamped SharedPreferences cached trip coordinates', () async {
      // Legacy record with cachedLat/cachedLng but NO cachedLocationAtMs
      SharedPreferences.setMockInitialValues({
        'active_trip_state_json': jsonEncode({
          'isActive': true,
          'tripId': 'trip_legacy',
          'destination': 'Campus',
          'cachedLat': 14.85,
          'cachedLng': 120.98,
        }),
      });
      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) => Stream<Position>.error(Exception('no gps')),
        getCurrentPosition: (_) => Future<Position>.error(Exception('no gps')),
        getLastKnownPosition: () async => null,
        nowProvider: () => baseNow,
      );

      final legacyResult = await service.acquireEmergencyLocation(
        tripId: 'trip_legacy',
      );
      expect(legacyResult.hasValidCoordinates, isFalse);

      // Stale timestamp (>5 min)
      const storage = LocalStorageService();
      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Campus',
        tripId: 'trip_stale',
        cachedLat: 14.85,
        cachedLng: 120.98,
        cachedLocationAtMs: baseNow.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
      );
      final staleResult = await service.acquireEmergencyLocation(
        tripId: 'trip_stale',
      );
      expect(staleResult.hasValidCoordinates, isFalse);
    });

    test('accepts fresh SharedPreferences cached coordinates matching active tripId (including (0, 0))', () async {
      const storage = LocalStorageService();
      final capturedAt = baseNow.subtract(const Duration(minutes: 2));
      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Campus',
        tripId: 'trip_match',
        cachedLat: 0.0,
        cachedLng: 0.0,
        cachedLocationAtMs: capturedAt.millisecondsSinceEpoch,
      );

      final service = LocationService.forTesting(
        checkPermission: () async => LocationPermission.whileInUse,
        isLocationServiceEnabled: () async => true,
        getPositionStream: (_) => Stream<Position>.error(Exception('no gps')),
        getCurrentPosition: (_) => Future<Position>.error(Exception('no gps')),
        getLastKnownPosition: () async => null,
        storageService: storage,
        nowProvider: () => baseNow,
      );

      final result = await service.acquireEmergencyLocation(
        tripId: 'trip_match',
      );
      expect(result.hasValidCoordinates, isTrue);
      expect(result.latitude, 0.0);
      expect(result.longitude, 0.0);
      expect(result.source, EmergencyLocationSource.cachedActiveTrip);
      expect(result.isFallbackLocation, isTrue);
      expect(result.capturedAt, capturedAt);
    });
  });

  group('LocalStorageService — cached location validation & trip isolation', () {
    test('rejects invalid coordinates and accepts (0, 0) with timestamp and tripId', () async {
      const storage = LocalStorageService();
      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Campus',
        tripId: 'trip_1',
      );

      expect(await storage.updateCachedLocation(95.0, 120.9, tripId: 'trip_1'), isFalse);
      expect(await storage.updateCachedLocation(double.nan, 120.9, tripId: 'trip_1'), isFalse);
      expect(await storage.updateCachedLocation(14.8, 120.9, tripId: 'trip_other'), isFalse);

      final savedMs = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;
      expect(
        await storage.updateCachedLocation(0.0, 0.0, tripId: 'trip_1', capturedAtMs: savedMs),
        isTrue,
      );

      final active = await storage.readActiveTrip();
      expect(active?['cachedLat'], 0.0);
      expect(active?['cachedLng'], 0.0);
      expect(active?['cachedLocationAtMs'], savedMs);
      expect(active?['cachedLocationTripId'], 'trip_1');
    });

    test('saveActiveTrip does not carry cached coordinates across different tripIds', () async {
      const storage = LocalStorageService();
      final ts = DateTime(2026, 12, 5, 12, 0).millisecondsSinceEpoch;

      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Campus',
        tripId: 'trip_1',
        cachedLat: 14.8697,
        cachedLng: 120.9991,
        cachedLocationAtMs: ts,
      );

      // Same tripId update (e.g. timeout warning) preserves cached coordinates
      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Campus',
        tripId: 'trip_1',
        isTimeoutWarning: true,
      );
      var state = await storage.readActiveTrip();
      expect(state?['cachedLat'], 14.8697);
      expect(state?['cachedLocationAtMs'], ts);

      // New tripId must NOT inherit trip_1's cached coordinates
      await storage.saveActiveTrip(
        isActive: true,
        destination: 'Home',
        tripId: 'trip_2',
      );
      state = await storage.readActiveTrip();
      expect(state?['tripId'], 'trip_2');
      expect(state?['cachedLat'], isNull);
      expect(state?['cachedLng'], isNull);
      expect(state?['cachedLocationAtMs'], isNull);
    });
  });

  group('SmsAlertService — location formatting', () {
    final fixedNow = DateTime(2026, 12, 5, 14, 30, 0);

    test('formats valid nonzero coordinates and genuine (0, 0) without rejection', () async {
      final sms = SmsAlertService(
        reverseGeocodeOverride: (lat, lng) async =>
            (lat == 0.0 && lng == 0.0) ? null : 'Pulong Buhangin, Sta. Maria',
        nowProvider: () => fixedNow,
      );

      final nonzeroMsg = await sms.buildManualSosMessage(
        latitude: 14.869725,
        longitude: 120.999082,
        timestamp: fixedNow,
      );
      expect(nonzeroMsg, contains('Loc: Pulong Buhangin, Sta. Maria'));
      expect(nonzeroMsg, contains('Coordinates: 14.869725, 120.999082'));

      final zeroMsg = await sms.buildManualSosMessage(
        latitude: 0.0,
        longitude: 0.0,
        timestamp: fixedNow,
      );
      expect(zeroMsg, contains('Coordinates: 0.000000, 0.000000'));
      expect(zeroMsg, isNot(contains('Location unavailable')));
    });

    test('clearly distinguishes last-known fallback coordinates from live fixes', () async {
      final sms = SmsAlertService(
        reverseGeocodeOverride: (_, __) async => 'Sta. Maria, Bulacan',
        nowProvider: () => fixedNow,
      );

      final msg = await sms.buildEmergencyAlertMessage(
        destination: 'Campus',
        latitude: 14.819200,
        longitude: 120.961000,
        isArrived: false,
        isLastKnown: true,
        locationCapturedAt: fixedNow.subtract(const Duration(minutes: 3)),
        timestamp: fixedNow,
      );
      expect(msg, contains('Last known location (3 mins ago): Sta. Maria, Bulacan'));
      expect(msg, contains('Last known coordinates: 14.819200, 120.961000'));
    });

    test('formats unavailable, partial, and invalid coordinates as Location unavailable without fabricating (0, 0)', () async {
      bool geocoderCalled = false;
      final sms = SmsAlertService(
        reverseGeocodeOverride: (_, __) async {
          geocoderCalled = true;
          return 'Should Not Be Called';
        },
        nowProvider: () => fixedNow,
      );

      final gpsOff = await sms.buildManualSosMessage(
        locationError: 'GPS Disabled',
        timestamp: fixedNow,
      );
      expect(gpsOff, contains('Loc: Location unavailable (GPS disabled)'));
      expect(gpsOff, isNot(contains('0.000000')));

      final permDenied = await sms.buildManualSosMessage(
        locationError: 'Permission Denied',
        timestamp: fixedNow,
      );
      expect(permDenied, contains('Loc: Location unavailable (Location permission denied)'));

      final partial = await sms.buildManualSosMessage(
        latitude: 14.869725,
        longitude: null,
        timestamp: fixedNow,
      );
      expect(partial, contains('Loc: Location unavailable'));
      expect(partial, isNot(contains('Coordinates:')));

      final outOfRange = await sms.buildManualSosMessage(
        latitude: 999.0,
        longitude: 120.9,
        timestamp: fixedNow,
      );
      expect(outOfRange, contains('Loc: Location unavailable'));
      expect(geocoderCalled, isFalse);
    });
  });

  group('FirebaseService — nullable coordinates, single-write cache confirmation & auth mutex', () {
    test('buildEmergencyEventPayload includes valid coords (including (0, 0)) and omits unavailable/invalid coords', () {
      final service = FirebaseService();
      final ts = Timestamp.fromDate(DateTime(2026, 12, 5, 12, 0));

      final nonzero = service.buildEmergencyEventPayload(
        userId: 'uid_1',
        installationId: 'inst_1',
        deviceId: 'local_device',
        tripId: 'trip_1',
        latitude: 14.869725,
        longitude: 120.999082,
        emergencyType: 'SOS',
        triggeredAt: ts,
      );
      expect(nonzero['latitude'], 14.869725);
      expect(nonzero['longitude'], 120.999082);

      final zero = service.buildEmergencyEventPayload(
        userId: 'uid_1',
        installationId: 'inst_1',
        deviceId: 'local_device',
        tripId: '',
        latitude: 0.0,
        longitude: 0.0,
        emergencyType: 'SOS',
        triggeredAt: ts,
      );
      expect(zero['latitude'], 0.0);
      expect(zero['longitude'], 0.0);

      for (final pair in <(double?, double?)>[
        (null, null),
        (14.8, null),
        (null, 120.9),
        (double.nan, 120.9),
        (14.8, double.infinity),
        (91.0, 120.9),
        (14.8, -181.0),
      ]) {
        final payload = service.buildEmergencyEventPayload(
          userId: 'uid_1',
          installationId: 'inst_1',
          deviceId: 'local_device',
          tripId: 'trip_1',
          latitude: pair.$1,
          longitude: pair.$2,
          emergencyType: 'TIMEOUT_ESCALATION',
          triggeredAt: ts,
        );
        expect(payload.containsKey('latitude'), isFalse);
        expect(payload.containsKey('longitude'), isFalse);
        expect(payload['userId'], 'uid_1');
        expect(payload['status'], 'active');
      }
    });

    test('ensureAnonymousAuth caller timeout does NOT clear _authInFlight or trigger duplicate sign-ins', () async {
      int signInCalls = 0;
      String? currentUid;
      final signInCompleter = Completer<String?>();

      final service = FirebaseService.forTesting(
        currentUidOverride: () => currentUid,
        authStateStreamOverride: () => Stream<String?>.value(null),
        signInAnonymouslyOverride: () {
          signInCalls++;
          return signInCompleter.future;
        },
      )..configureAuthPolicy(allowSignIn: true);

      // Caller 1 times out while native signInAnonymously is still in flight
      final firstResult = await service.ensureAnonymousAuth(
        timeout: const Duration(milliseconds: 20),
      );
      expect(firstResult, isNull);
      expect(signInCalls, 1);

      // Caller 2 joins while first sign-in is still running -> MUST reuse _authInFlight
      final secondFuture = service.ensureAnonymousAuth();
      expect(signInCalls, 1);

      // Underlying sign-in finally completes
      currentUid = 'anon_uid_1';
      signInCompleter.complete('anon_uid_1');

      expect(await secondFuture, 'anon_uid_1');
      expect(signInCalls, 1);

      // Subsequent call immediately uses cached currentUid without signing in again
      expect(await service.ensureAnonymousAuth(), 'anon_uid_1');
      expect(signInCalls, 1);
    });

    test('logEmergencyEvent writes strictly once, omits null coords, and confirms via bounded local cache poll offline', () async {
      int writeCalls = 0;
      int cachePollCalls = 0;
      Map<String, dynamic>? capturedPayload;
      final serverAckCompleter = Completer<void>(); // Never resolves (simulates offline)

      final service = FirebaseService.forTesting(
        currentUidOverride: () => 'uid_offline',
        installationIdOverride: () async => 'inst_offline',
        emergencyWriteOverride: (eventId, payload) {
          writeCalls++;
          capturedPayload = payload;
          return serverAckCompleter.future;
        },
        localCacheExistsOverride: (eventId) async {
          cachePollCalls++;
          if (cachePollCalls == 1) {
            throw Exception('unavailable'); // Simulates cachedThreadPool race on first check
          }
          return true; // Second check confirms LocalStore SQLite commit
        },
        cachePollDelays: const [
          Duration(milliseconds: 5),
          Duration(milliseconds: 5),
        ],
      );

      await service.logEmergencyEvent(
        eventId: 'evt_offline_1',
        deviceId: 'local_device',
        tripId: 'trip_1',
        latitude: null,
        longitude: null,
        emergencyType: 'SOS',
        writeTimeout: const Duration(seconds: 2),
      );

      expect(writeCalls, 1);
      expect(cachePollCalls, 2);
      expect(capturedPayload, isNotNull);
      expect(capturedPayload!.containsKey('latitude'), isFalse);
      expect(capturedPayload!.containsKey('longitude'), isFalse);

      // Delayed server PERMISSION_DENIED after return must not cause unhandled async error
      serverAckCompleter.completeError(Exception('PERMISSION_DENIED'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });

    test('logEmergencyEvent skips write cleanly when auth times out with null UID', () async {
      int writeCalls = 0;
      final neverAuth = Completer<String?>();

      final service = FirebaseService.forTesting(
        currentUidOverride: () => null,
        authStateStreamOverride: () => Stream<String?>.value(null),
        signInAnonymouslyOverride: () => neverAuth.future,
        emergencyWriteOverride: (_, __) async {
          writeCalls++;
        },
      )..configureAuthPolicy(allowSignIn: true);

      await service.logEmergencyEvent(
        eventId: 'evt_no_uid',
        deviceId: 'local_device',
        tripId: '',
        latitude: 14.8,
        longitude: 120.9,
        emergencyType: 'SOS',
        authTimeout: const Duration(milliseconds: 20),
      );

      expect(writeCalls, 0);
      neverAuth.complete(null);
    });
  });
}
