import 'dart:async';
import 'dart:developer' as developer;
import 'dart:math';
import 'package:flutter/widgets.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'coordinate_validator.dart';
import 'local_storage_service.dart';

/// Outcome of a bounded Firestore write operation.
///
/// Explicitly distinguishes server-acknowledged writes from writes that remain
/// queued/pending offline after the caller's bounded wait expires.
enum FirestoreWriteStatus {
  /// Server acknowledged the write before the caller's wait expired.
  acknowledged,

  /// Underlying write was submitted and remains queued/pending offline (not server-confirmed).
  pendingOrTimedOut,

  /// Underlying write failed with an error.
  failed,

  /// Write was skipped (e.g., test stub, unavailable Firestore, or missing UID).
  skipped,
}

/// Service for interacting with Firebase Cloud Firestore.
///
/// Maintains the trips, emergency_events, and trusted_contacts collections.
class FirebaseService {
  static final FirebaseService _instance = FirebaseService._internal();
  factory FirebaseService() => _instance;
  FirebaseService._internal()
    : _useTestStub = true,
      _currentUidOverride = null,
      _signInAnonymouslyOverride = null,
      _authStateStreamOverride = null,
      _emergencyWriteOverride = null,
      _tripWriteOverride = null,
      _onTripWriteOutcome = null,
      _localCacheExistsOverride = null,
      _installationIdOverride = null,
      _cachePollDelays = _defaultCachePollDelays,
      _authHydrationTimeout = _defaultAuthHydrationTimeout;

  /// Injectable constructor for deterministic unit testing of auth mutex,
  /// emergency payload construction, bounded trip writes, and cache confirmation.
  @visibleForTesting
  FirebaseService.forTesting({
    String? Function()? currentUidOverride,
    Future<String?> Function()? signInAnonymouslyOverride,
    Stream<String?> Function()? authStateStreamOverride,
    Future<void> Function(String eventId, Map<String, dynamic> payload)?
    emergencyWriteOverride,
    Future<void> Function(String tripId, Map<String, dynamic> payload)?
    tripWriteOverride,
    void Function(String tripId, FirestoreWriteStatus status, Object? error)?
    onTripWriteOutcome,
    Future<bool> Function(String eventId)? localCacheExistsOverride,
    Future<String> Function()? installationIdOverride,
    List<Duration>? cachePollDelays,
    Duration authHydrationTimeout = _defaultAuthHydrationTimeout,
  }) : _useTestStub = false,
       _currentUidOverride = currentUidOverride,
       _signInAnonymouslyOverride = signInAnonymouslyOverride,
       _authStateStreamOverride = authStateStreamOverride,
       _emergencyWriteOverride = emergencyWriteOverride,
       _tripWriteOverride = tripWriteOverride,
       _onTripWriteOutcome = onTripWriteOutcome,
       _localCacheExistsOverride = localCacheExistsOverride,
       _installationIdOverride = installationIdOverride,
       _cachePollDelays = cachePollDelays ?? _defaultCachePollDelays,
       _authHydrationTimeout = authHydrationTimeout;

  static final Random _secureRandom = Random.secure();

  /// Generates a cryptographically secure, collision-resistant emergency event ID
  /// in the format `evt_<epochMs>_<16hex>`.
  static String generateEmergencyEventId({DateTime? now}) {
    final epochMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final hexBuffer = StringBuffer();
    for (var i = 0; i < 8; i++) {
      hexBuffer.write(
        _secureRandom.nextInt(256).toRadixString(16).padLeft(2, '0'),
      );
    }
    return 'evt_${epochMs}_${hexBuffer.toString()}';
  }

  static const List<Duration> _defaultCachePollDelays = [
    Duration(milliseconds: 50),
    Duration(milliseconds: 100),
    Duration(milliseconds: 150),
    Duration(milliseconds: 250),
    Duration(milliseconds: 250),
    Duration(milliseconds: 250),
    Duration(milliseconds: 250),
    Duration(milliseconds: 250),
  ];

  static const Duration _defaultAuthHydrationTimeout = Duration(seconds: 5);

  final bool _useTestStub;
  final String? Function()? _currentUidOverride;
  final Future<String?> Function()? _signInAnonymouslyOverride;
  final Stream<String?> Function()? _authStateStreamOverride;
  final Future<void> Function(String eventId, Map<String, dynamic> payload)?
  _emergencyWriteOverride;
  final Future<void> Function(String tripId, Map<String, dynamic> payload)?
  _tripWriteOverride;
  final void Function(
    String tripId,
    FirestoreWriteStatus status,
    Object? error,
  )?
  _onTripWriteOutcome;
  final Future<bool> Function(String eventId)? _localCacheExistsOverride;
  final Future<String> Function()? _installationIdOverride;
  final List<Duration> _cachePollDelays;
  final Duration _authHydrationTimeout;
  bool _allowAnonymousSignIn = false;

  bool get _isTestEnvironment {
    if (!_useTestStub) return false;
    try {
      final binding = WidgetsBinding.instance.runtimeType.toString();
      return binding.contains('TestWidgetsFlutterBinding') ||
          binding.contains('AutomatedTestWidgetsFlutterBinding');
    } catch (_) {
      return false;
    }
  }

  FirebaseFirestore? get _firestore {
    if (_isTestEnvironment) return null;
    try {
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  FirebaseAuth? get _auth {
    if (_isTestEnvironment) return null;
    try {
      return FirebaseAuth.instance;
    } catch (_) {
      return null;
    }
  }

  Future<String?>? _authInFlight;

  /// Controls whether this isolate may create its own anonymous account.
  ///
  /// The UI isolate may allow sign-in; background isolates should disable it
  /// and only reuse an already authenticated UID.
  void configureAuthPolicy({required bool allowSignIn}) {
    _allowAnonymousSignIn = allowSignIn;
  }

  /// Ensures Firebase Anonymous Authentication is initialized and returns the authenticated user ID.
  ///
  /// Waits for the initial auth state before considering sign-in. A hydration
  /// timeout or stream error fails closed and never creates an account.
  /// Uses a shared in-flight Future mutex (`_authInFlight`) so concurrent
  /// callers never launch duplicate `signInAnonymously()` requests.
  ///
  /// When [timeout] is provided, only the caller's wait is bounded; `_authInFlight`
  /// remains active until the underlying native sign-in settles, preventing
  /// concurrent sign-in races and UID overwrites.
  Future<String?> ensureAnonymousAuth({Duration? timeout}) {
    final future = _ensureAnonymousAuthCore();
    if (timeout == null) {
      return future;
    }
    return future.timeout(timeout, onTimeout: () => null);
  }

  Future<String?> _ensureAnonymousAuthCore() async {
    if (_isTestEnvironment) return 'test_anonymous_uid';

    final auth = _auth;
    final existingUid = _currentUidOverride != null
        ? _currentUidOverride()
        : auth?.currentUser?.uid;
    if (existingUid != null && existingUid.isNotEmpty) {
      return existingUid;
    }

    if (_authInFlight != null) {
      return _authInFlight;
    }

    final completer = Completer<String?>();
    _authInFlight = completer.future;

    try {
      final authStateStream =
          _authStateStreamOverride?.call() ??
          auth?.authStateChanges().map((user) => user?.uid);
      if (authStateStream == null) {
        completer.complete(null);
      } else {
        final hydratedUid = await authStateStream.first.timeout(
          _authHydrationTimeout,
        );
        if (hydratedUid != null) {
          completer.complete(hydratedUid.isEmpty ? null : hydratedUid);
        } else if (!_allowAnonymousSignIn) {
          completer.complete(null);
        } else {
          final currentUid = _currentUidOverride != null
              ? _currentUidOverride()
              : auth?.currentUser?.uid;
          if (currentUid != null && currentUid.isNotEmpty) {
            completer.complete(currentUid);
          } else if (_signInAnonymouslyOverride != null) {
            completer.complete(await _signInAnonymouslyOverride());
          } else if (auth == null) {
            completer.complete(null);
          } else {
            final credential = await auth.signInAnonymously();
            final uid = credential.user?.uid;
            developer.log(
              'FirebaseService: Anonymous auth successful. UID: $uid',
            );
            completer.complete(uid);
          }
        }
      }
    } catch (e) {
      developer.log('FirebaseService: Auth hydration/sign-in error: $e');
      completer.complete(null);
    } finally {
      _authInFlight = null;
    }

    return completer.future;
  }

  DateTime _parseDateSafely(dynamic rawDate) {
    if (rawDate == null) return DateTime.now();
    if (rawDate is Timestamp) return rawDate.toDate();
    if (rawDate is String) return DateTime.tryParse(rawDate) ?? DateTime.now();
    if (rawDate is int) return DateTime.fromMillisecondsSinceEpoch(rawDate);
    return DateTime.now();
  }

  /// Retrieves the actual saved trip records from Firebase for the Trips tab.
  Future<List<TripRecord>> getTrips() async {
    final firestore = _firestore;
    if (firestore == null) return [];
    try {
      final uid = await ensureAnonymousAuth();
      if (uid == null || uid.isEmpty) {
        developer.log(
          'FirebaseService: Skipping getTrips because authenticated UID is null or empty.',
        );
        return [];
      }

      final cutoff = DateTime.now().subtract(const Duration(days: 30));
      final snapshot = await firestore
          .collection('trips')
          .where('userId', isEqualTo: uid)
          .where(
            'startedAt',
            isGreaterThanOrEqualTo: Timestamp.fromDate(cutoff),
          )
          .orderBy('startedAt', descending: true)
          .get();

      return snapshot.docs.map((doc) {
        final data = doc.data();
        return TripRecord(
          id: doc.id,
          destination: data['destination'] ?? 'Unknown',
          durationMinutes: data['estimatedTravelMinutes'] ?? 0,
          status: data['status'] ?? 'Unknown',
          timestamp: _parseDateSafely(data['completedAt'] ?? data['startedAt']),
          wasExtended: data['wasExtended'] as bool? ?? false,
        );
      }).toList();
    } catch (e) {
      developer.log('FirebaseService: Failed to fetch trips. Error: $e');
      return [];
    }
  }

  StreamController<List<TripRecord>>? _tripsController;
  StreamSubscription? _subTrips;
  StreamSubscription? _subEvents;

  List<TripRecord> _localTrips = [];
  List<TripRecord> _currentTrips = [];
  List<TripRecord> _currentEvents = [];

  int statusPriority(String status) {
    final s = status.trim().toLowerCase();
    if ([
      'arrived',
      'arrived safely',
      'completed',
      'cancelled',
      'expired',
      'timer expired',
      'arrival unconfirmed',
      'help_requested',
      'manual sos',
      'alert',
      'need help',
    ].contains(s)) {
      return 4; // Terminal outcome
    }
    if (['extended', 'trip extended'].contains(s)) {
      return 3; // Extension status
    }
    if (['timeout_warning', 'warning'].contains(s)) {
      return 2; // Warning status
    }
    return 1; // Active / Unknown
  }

  String resolveTripStatus(String statusA, String statusB) {
    final pA = statusPriority(statusA);
    final pB = statusPriority(statusB);
    return pA >= pB ? statusA : statusB;
  }

  List<TripRecord> combineTripsForTesting({
    required List<TripRecord> localTrips,
    required List<TripRecord> currentTrips,
    List<TripRecord> currentEvents = const [],
  }) {
    final map = <String, TripRecord>{};
    for (final t in localTrips) {
      final existing = map[t.id];
      if (existing == null) {
        map[t.id] = t;
      } else {
        final bool isExtended = t.wasExtended || existing.wasExtended;
        final String resolvedStatus = resolveTripStatus(
          existing.status,
          t.status,
        );
        final DateTime resolvedTimestamp =
            statusPriority(existing.status) >= statusPriority(t.status)
            ? existing.timestamp
            : t.timestamp;
        final String resolvedDestination =
            existing.destination.isNotEmpty && existing.destination != 'Unknown'
            ? existing.destination
            : t.destination;
        map[t.id] = TripRecord(
          id: t.id,
          destination: resolvedDestination,
          durationMinutes: t.durationMinutes > 0
              ? t.durationMinutes
              : existing.durationMinutes,
          status: resolvedStatus,
          timestamp: resolvedTimestamp,
          wasExtended: isExtended,
        );
      }
    }
    for (final t in currentTrips) {
      final existing = map[t.id];
      final bool isExtended = t.wasExtended || (existing?.wasExtended ?? false);
      final String resolvedStatus = existing != null
          ? resolveTripStatus(existing.status, t.status)
          : t.status;
      final DateTime resolvedTimestamp =
          (existing != null &&
              statusPriority(existing.status) > statusPriority(t.status))
          ? existing.timestamp
          : t.timestamp;
      final String resolvedDestination =
          (existing != null &&
              existing.destination.isNotEmpty &&
              existing.destination != 'Unknown')
          ? existing.destination
          : t.destination;
      map[t.id] = TripRecord(
        id: t.id,
        destination: resolvedDestination,
        durationMinutes: t.durationMinutes > 0
            ? t.durationMinutes
            : (existing?.durationMinutes ?? 0),
        status: resolvedStatus,
        timestamp: resolvedTimestamp,
        wasExtended: isExtended,
      );
    }
    for (final t in currentEvents) {
      final existing = map[t.id];
      final bool isExtended = t.wasExtended || (existing?.wasExtended ?? false);
      final String resolvedStatus = existing != null
          ? resolveTripStatus(existing.status, t.status)
          : t.status;
      map[t.id] = TripRecord(
        id: t.id,
        destination: (existing != null && existing.destination.isNotEmpty)
            ? existing.destination
            : t.destination,
        durationMinutes: t.durationMinutes > 0
            ? t.durationMinutes
            : (existing?.durationMinutes ?? 0),
        status: resolvedStatus,
        timestamp: t.timestamp,
        wasExtended: isExtended,
      );
    }

    final cutoff = DateTime.now().subtract(const Duration(days: 30));
    final combined = map.values
        .where((t) => !t.timestamp.isBefore(cutoff))
        .toList();

    combined.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    return combined;
  }

  void _emitCombinedTrips() {
    if (_tripsController == null || _tripsController!.isClosed) return;
    final combined = combineTripsForTesting(
      localTrips: _localTrips,
      currentTrips: _currentTrips,
      currentEvents: _currentEvents,
    );
    _tripsController!.add(combined);
  }

  Future<void> refreshLocalTrips() async {
    try {
      _localTrips = await const LocalStorageService().readTripHistory();
      final activeData = await const LocalStorageService().readActiveTrip();
      if (activeData != null && activeData['isActive'] == true) {
        final activeId = activeData['tripId'] as String? ?? '';
        if (activeId.isNotEmpty && activeData['startedAtMs'] != null) {
          _localTrips.add(
            TripRecord(
              id: activeId,
              destination: activeData['destination'] as String? ?? 'Unknown',
              durationMinutes:
                  (activeData['totalDurationSeconds'] as int? ?? 0) ~/ 60,
              status: 'active',
              timestamp: DateTime.fromMillisecondsSinceEpoch(
                activeData['startedAtMs'] as int,
              ),
            ),
          );
        }
      }
      _emitCombinedTrips();
    } catch (_) {}
  }

  Stream<List<TripRecord>> getTripsStream() {
    _tripsController ??= StreamController<List<TripRecord>>.broadcast(
      onListen: () async {
        await refreshLocalTrips();

        final firestore = _firestore;
        if (firestore == null) return;

        final uid = await ensureAnonymousAuth();
        if (uid == null || uid.isEmpty) {
          developer.log(
            'FirebaseService: No authenticated UID available. Serving local trip history only.',
          );
          return;
        }

        final cutoff = DateTime.now().subtract(const Duration(days: 30));
        final cutoffTimestamp = Timestamp.fromDate(cutoff);

        _subTrips = firestore
            .collection('trips')
            .where('userId', isEqualTo: uid)
            .where('startedAt', isGreaterThanOrEqualTo: cutoffTimestamp)
            .orderBy('startedAt', descending: true)
            .snapshots()
            .listen(
              (snapshot) {
                _currentTrips = snapshot.docs.map((doc) {
                  final data = doc.data();
                  return TripRecord(
                    id: doc.id,
                    destination: data['destination'] ?? 'Unknown',
                    durationMinutes: data['estimatedTravelMinutes'] ?? 0,
                    status: data['status'] ?? 'Unknown',
                    timestamp: _parseDateSafely(
                      data['completedAt'] ?? data['startedAt'],
                    ),
                    wasExtended: data['wasExtended'] as bool? ?? false,
                  );
                }).toList();
                _emitCombinedTrips();
              },
              onError: (e) {
                developer.log('FirebaseService trips error: $e');
              },
            );

        _subEvents = firestore
            .collection('emergency_events')
            .where('userId', isEqualTo: uid)
            .where('tripId', isEqualTo: '')
            .where('triggeredAt', isGreaterThanOrEqualTo: cutoffTimestamp)
            .orderBy('triggeredAt', descending: true)
            .snapshots()
            .listen(
              (snapshot) {
                _currentEvents = snapshot.docs.map((doc) {
                  final data = doc.data();
                  return TripRecord(
                    id: doc.id,
                    destination: 'Manual SOS',
                    durationMinutes: 0,
                    status: 'Alert',
                    timestamp: _parseDateSafely(data['triggeredAt']),
                    wasExtended: false,
                  );
                }).toList();
                _emitCombinedTrips();
              },
              onError: (e) {
                developer.log('FirebaseService emergency_events error: $e');
              },
            );
      },
      onCancel: () {
        _subTrips?.cancel();
        _subEvents?.cancel();
        _tripsController = null;
      },
    );

    return _tripsController!.stream;
  }

  /// Creates or updates a trip in Firebase with bounded auth and caller waits.
  ///
  /// When offline, Firestore `.set()` remains queued in local persistence and
  /// synchronizes when connectivity returns. This method bounds the caller's
  /// wait to [writeTimeout] (without cancelling the underlying write) and
  /// attaches `.then()` / `.catchError()` handlers directly to the write Future
  /// so delayed completion or rejection is always observed cleanly.
  Future<FirestoreWriteStatus> saveOrUpdateTrip({
    required String tripId,
    required String destination,
    required int estimatedTravelMinutes,
    required DateTime startedAt,
    DateTime? expectedArrivalAt,
    DateTime? completedAt,
    required String status,
    double? startLat,
    double? startLng,
    bool? wasExtended,
    Duration authTimeout = const Duration(seconds: 2),
    Duration writeTimeout = const Duration(seconds: 2),
  }) async {
    final firestore = _tripWriteOverride == null ? _firestore : null;
    if (_tripWriteOverride == null && firestore == null) {
      return FirestoreWriteStatus.skipped;
    }

    try {
      final uid = await ensureAnonymousAuth(timeout: authTimeout);
      if (uid == null || uid.isEmpty) {
        developer.log(
          'FirebaseService: Skipping saveOrUpdateTrip because authenticated UID is null or empty.',
        );
        return FirestoreWriteStatus.skipped;
      }

      final installId = _installationIdOverride != null
          ? await _installationIdOverride()
          : await const LocalStorageService().getOrCreateInstallationId();
      final safeMinutes = estimatedTravelMinutes > 0
          ? estimatedTravelMinutes
          : 1;
      final data = {
        'userId': uid,
        'installationId': installId,
        'destination': destination,
        'estimatedTravelMinutes': safeMinutes,
        'startedAt': Timestamp.fromDate(startedAt),
        if (expectedArrivalAt != null)
          'expectedArrivalAt': Timestamp.fromDate(expectedArrivalAt),
        if (completedAt != null) 'completedAt': Timestamp.fromDate(completedAt),
        'status': status,
        if (startLat != null) 'startLocationLat': startLat,
        if (startLng != null) 'startLocationLng': startLng,
        if (wasExtended != null) 'wasExtended': wasExtended,
      };

      final completer = Completer<FirestoreWriteStatus>();
      void completeOnce(FirestoreWriteStatus outcome) {
        if (!completer.isCompleted) {
          completer.complete(outcome);
        }
      }

      final Future<void> writeFuture = _tripWriteOverride != null
          ? _tripWriteOverride(tripId, data)
          : firestore!
                .collection('trips')
                .doc(tripId)
                .set(data, SetOptions(merge: true));

      // Attach handlers directly to the actual Firestore write Future so delayed
      // server acknowledgment or rejection is observed without unhandled errors.
      writeFuture
          .then((_) {
            developer.log(
              'FirebaseService: Saved/Updated trip $tripId ($status).',
            );
            _onTripWriteOutcome?.call(
              tripId,
              FirestoreWriteStatus.acknowledged,
              null,
            );
            completeOnce(FirestoreWriteStatus.acknowledged);
          })
          .catchError((Object e, StackTrace st) {
            debugPrint(
              '[LisKo-Firebase-Error] Failed to save trip $tripId ($status): $e',
            );
            developer.log(
              'FirebaseService: Failed to save trip. Error: $e',
              error: e,
              stackTrace: st,
            );
            _onTripWriteOutcome?.call(tripId, FirestoreWriteStatus.failed, e);
            completeOnce(FirestoreWriteStatus.failed);
          });

      return await completer.future.timeout(
        writeTimeout,
        onTimeout: () {
          developer.log(
            'FirebaseService: Trip $tripId ($status) write wait reached ${writeTimeout.inMilliseconds}ms ceiling; write remains queued/pending offline.',
          );
          _onTripWriteOutcome?.call(
            tripId,
            FirestoreWriteStatus.pendingOrTimedOut,
            null,
          );
          completeOnce(FirestoreWriteStatus.pendingOrTimedOut);
          return FirestoreWriteStatus.pendingOrTimedOut;
        },
      );
    } catch (e, st) {
      debugPrint(
        '[LisKo-Firebase-Error] Failed to save trip $tripId ($status): $e',
      );
      developer.log(
        'FirebaseService: Failed to save trip. Error: $e',
        error: e,
        stackTrace: st,
      );
      _onTripWriteOutcome?.call(tripId, FirestoreWriteStatus.failed, e);
      return FirestoreWriteStatus.failed;
    }
  }

  /// Builds a schema-compliant Firestore payload for `/emergency_events/{eventId}`.
  ///
  /// Includes both `latitude` and `longitude` when valid (explicitly preserving
  /// genuine `(0, 0)`), and omits BOTH fields when unavailable or invalid.
  @visibleForTesting
  Map<String, dynamic> buildEmergencyEventPayload({
    required String userId,
    required String installationId,
    required String deviceId,
    required String tripId,
    double? latitude,
    double? longitude,
    required String emergencyType,
    Timestamp? triggeredAt,
  }) {
    final coordValidation = validateCoordinates(latitude, longitude);
    return <String, dynamic>{
      'userId': userId,
      'installationId': installationId,
      'deviceId': deviceId,
      'tripId': tripId,
      if (coordValidation.isValid) 'latitude': coordValidation.latitude,
      if (coordValidation.isValid) 'longitude': coordValidation.longitude,
      'emergencyType': emergencyType, // e.g., 'SOS', 'TIMEOUT_ESCALATION'
      'triggeredAt': triggeredAt ?? Timestamp.fromDate(DateTime.now()),
      'status': 'active',
    };
  }

  /// Logs an emergency event to the 'emergency_events' collection.
  ///
  /// Coordinates are optional and nullable: valid coordinates (including `(0, 0)`)
  /// are stored, while unavailable or invalid coordinates are omitted completely
  /// (never substituted with `(0, 0)`).
  ///
  /// Submits the Firestore `.set()` write strictly ONCE (no manual retries) and
  /// confirms local persistence via bounded `Source.cache` polling or server ack
  /// up to [writeTimeout] without blocking offline teardown.
  Future<void> logEmergencyEvent({
    required String eventId,
    required String deviceId,
    required String tripId,
    double? latitude,
    double? longitude,
    required String emergencyType,
    Duration authTimeout = const Duration(seconds: 2),
    Duration writeTimeout = const Duration(seconds: 2),
  }) async {
    final firestore = _emergencyWriteOverride == null ? _firestore : null;
    if (_emergencyWriteOverride == null && firestore == null) return;

    try {
      final uid = await ensureAnonymousAuth(timeout: authTimeout);
      if (uid == null || uid.isEmpty) {
        developer.log(
          'FirebaseService: Skipping logEmergencyEvent because authenticated UID is null or empty.',
        );
        return;
      }

      final installId = _installationIdOverride != null
          ? await _installationIdOverride()
          : await const LocalStorageService().getOrCreateInstallationId();

      final payload = buildEmergencyEventPayload(
        userId: uid,
        installationId: installId,
        deviceId: deviceId,
        tripId: tripId,
        latitude: latitude,
        longitude: longitude,
        emergencyType: emergencyType,
      );

      final done = Completer<void>();
      void completeOnce() {
        if (!done.isCompleted) {
          done.complete();
        }
      }

      DocumentReference<Map<String, dynamic>>? docRef;
      final Future<void> writeFuture;
      if (_emergencyWriteOverride != null) {
        writeFuture = _emergencyWriteOverride(eventId, payload);
      } else {
        docRef = firestore!.collection('emergency_events').doc(eventId);
        writeFuture = docRef.set(payload);
      }

      // Attach explicit handlers so delayed server rejections (e.g. PERMISSION_DENIED)
      // after returning never surface as unhandled asynchronous errors.
      writeFuture
          .then((_) {
            developer.log(
              'FirebaseService: Successfully logged emergency event ($emergencyType) with ID: $eventId.',
            );
            completeOnce();
          })
          .catchError((Object e, StackTrace st) {
            debugPrint(
              '[LisKo-Firebase-Error] Failed to log emergency event ($emergencyType): $e',
            );
            developer.log(
              'FirebaseService: Failed to log emergency event to Firestore. Error: $e',
              error: e,
              stackTrace: st,
            );
            completeOnce();
          });

      // Bounded read-only Source.cache poll to confirm local SQLite commit when
      // offline without competing on FlutterFire's cachedThreadPool at T=0ms.
      Future<void> pollLocalCache() async {
        for (final delay in _cachePollDelays) {
          if (done.isCompleted) return;
          await Future<void>.delayed(delay);
          if (done.isCompleted) return;
          try {
            final bool existsInCache;
            if (_localCacheExistsOverride != null) {
              existsInCache = await _localCacheExistsOverride(eventId);
            } else if (docRef != null) {
              final snap = await docRef.get(
                const GetOptions(source: Source.cache),
              );
              existsInCache = snap.exists;
            } else {
              return;
            }
            if (existsInCache) {
              developer.log(
                'FirebaseService: Confirmed emergency event $eventId in local Firestore cache.',
              );
              completeOnce();
              return;
            }
          } catch (_) {
            // Source.cache throws 'unavailable' until LocalStore commits; continue polling.
          }
        }
      }

      unawaited(pollLocalCache());

      await done.future.timeout(
        writeTimeout,
        onTimeout: () {
          developer.log(
            'FirebaseService: Emergency event $eventId write wait reached ${writeTimeout.inMilliseconds}ms ceiling; releasing caller.',
          );
          completeOnce();
        },
      );
    } catch (e, st) {
      debugPrint(
        '[LisKo-Firebase-Error] Failed to log emergency event ($emergencyType): $e',
      );
      developer.log(
        'FirebaseService: Failed to log emergency event to Firestore. Error: $e',
        error: e,
        stackTrace: st,
      );
    }
  }

  String _generateSecureRandomHex(int bytes) {
    final random = Random.secure();
    final values = List<int>.generate(bytes, (_) => random.nextInt(256));
    return values
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
  }

  /// Creates a single-use authenticated deletion verification reference document in '/deletion_verifications/{refId}'.
  /// Uses CSPRNG (Random.secure()) with 128 bits of unpredictable entropy.
  /// Returns the generated reference string (e.g. 'REF-3F05B702050BEC13FC1A73CBC55A3CE0'), or null if creation fails.
  Future<String?> createDeletionVerificationReference() async {
    final firestore = _firestore;
    if (firestore == null) return null;

    try {
      final uid = await ensureAnonymousAuth();
      if (uid == null || uid.isEmpty) {
        developer.log(
          'FirebaseService: Skipping createDeletionVerificationReference because authenticated UID is null or empty.',
        );
        return null;
      }

      final now = DateTime.now();
      final randomHex = _generateSecureRandomHex(
        16,
      ); // 16 bytes = 128 bits entropy
      final refId = 'REF-$randomHex';
      final expiresAt = now.add(const Duration(hours: 24));

      await firestore.collection('deletion_verifications').doc(refId).set({
        'userId': uid,
        'referenceId': refId,
        'createdAt': FieldValue.serverTimestamp(),
        'expiresAt': Timestamp.fromDate(expiresAt),
        'status': 'pending',
      });

      developer.log(
        'FirebaseService: Successfully created deletion verification reference: $refId.',
      );
      return refId;
    } catch (e, st) {
      debugPrint(
        '[LisKo-Firebase-Error] Failed to create deletion verification reference: $e',
      );
      developer.log(
        'FirebaseService: Failed to create deletion verification reference. Error: $e',
        error: e,
        stackTrace: st,
      );
      return null;
    }
  }
}
