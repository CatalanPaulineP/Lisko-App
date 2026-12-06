import 'dart:async';
import 'dart:ui';
import 'package:firebase_core/firebase_core.dart' show Firebase;
import 'package:flutter/widgets.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:vibration/vibration.dart';

import '../firebase_options.dart';
import 'firebase_emulator_config.dart';
import 'firebase_service.dart';
import 'geofence_service.dart';
import 'local_storage_service.dart';
import 'location_service.dart';
import 'notification_service.dart';
import 'sms_alert_service.dart';

Future<void> initializeBackgroundService() async {
  debugPrint(
    '[LisKo-BG-Diag] initializeBackgroundService() configuring FlutterBackgroundService',
  );
  final service = FlutterBackgroundService();

  const AndroidNotificationChannel channel = AndroidNotificationChannel(
    'lisko_trip_channel',
    'Lisko Trip Monitoring',
    description: 'Ongoing background monitoring for your active travel.',
    importance: Importance.low,
  );

  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >()
      ?.createNotificationChannel(channel);

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      autoStart: false,
      isForegroundMode: true,
      notificationChannelId: 'lisko_trip_channel',
      initialNotificationTitle: 'Lisko Trip Active',
      initialNotificationContent: 'Monitoring your travel...',
      foregroundServiceNotificationId: 888,
    ),
    iosConfiguration: IosConfiguration(
      autoStart: false,
      onForeground: onStart,
      onBackground: onIosBackground,
    ),
  );
}

@pragma('vm:entry-point')
Future<bool> onIosBackground(ServiceInstance service) async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  return true;
}

Timer? _bgPeriodicTimer;
Timer? _bgSafetyCheckTimer;
Timer? _bgDeadlineTimer;
Timer? _bgVibrationPhaseTimer;
bool _isBgEscalating = false;

/// Lifecycle state of the background-owned notification Need Help countdown.
enum BgSosCountdownState { idle, countingDown, dispatching }

/// Outcome returned by background manual SOS dispatch.
class BgEmergencyDispatchResult {
  const BgEmergencyDispatchResult({
    required this.success,
    required this.sentList,
    this.permissionDenied = false,
    this.error,
  });

  final bool success;
  final List<String> sentList;
  final bool permissionDenied;
  final String? error;
}

/// Single-owner state machine managing the 5-second notification-triggered
/// Need Help countdown, explicit cancellation, commit-point enforcement, and
/// bounded-grace recovery inside the Background Service isolate.
class BackgroundSosCountdownController {
  BackgroundSosCountdownController({
    LocalStorageService? storage,
    DateTime Function()? nowProvider,
    String Function()? idGenerator,
    required void Function(String event, Map<String, dynamic> payload)
    emitEvent,
    required Future<void> Function() onBeforeCountdownStart,
    required Future<void> Function() onRestoreSafetyCheck,
    required Future<BgEmergencyDispatchResult> Function(
      Map<String, dynamic> snapshot,
      String countdownId,
    )
    executeManualSosDispatch,
    Future<void> Function()? onAfterDispatchComplete,
    Duration countdownDuration = const Duration(seconds: 5),
    Duration recoveryGraceWindow = const Duration(seconds: 15),
  }) : _storage = storage ?? const LocalStorageService(),
       _now = nowProvider ?? DateTime.now,
       _idGenerator = idGenerator ?? FirebaseService.generateEmergencyEventId,
       _emitEvent = emitEvent,
       _onBeforeCountdownStart = onBeforeCountdownStart,
       _onRestoreSafetyCheck = onRestoreSafetyCheck,
       _executeManualSosDispatch = executeManualSosDispatch,
       _onAfterDispatchComplete = onAfterDispatchComplete,
       _countdownDuration = countdownDuration,
       _recoveryGraceWindow = recoveryGraceWindow;

  final LocalStorageService _storage;
  final DateTime Function() _now;
  final String Function() _idGenerator;
  final void Function(String event, Map<String, dynamic> payload) _emitEvent;
  final Future<void> Function() _onBeforeCountdownStart;
  final Future<void> Function() _onRestoreSafetyCheck;
  final Future<BgEmergencyDispatchResult> Function(
    Map<String, dynamic> snapshot,
    String countdownId,
  )
  _executeManualSosDispatch;
  final Future<void> Function()? _onAfterDispatchComplete;
  final Duration _countdownDuration;
  final Duration _recoveryGraceWindow;

  Timer? _bgSosCountdownTimer;
  String? _activeSosCountdownId;
  int? _activeSosExpiresAtMs;
  Map<String, dynamic>? _activeTripSnapshot;
  bool _isRecoveringBgSos = false;
  bool _isDispatchingSos = false;
  bool _dispatchCommitted = false;
  String? _inFlightCancelId;

  BgSosCountdownState get state {
    if (_isDispatchingSos) return BgSosCountdownState.dispatching;
    if (_bgSosCountdownTimer != null && _activeSosCountdownId != null) {
      return BgSosCountdownState.countingDown;
    }
    return BgSosCountdownState.idle;
  }

  String? get activeCountdownId => _activeSosCountdownId;
  int? get activeExpiresAtMs => _activeSosExpiresAtMs;
  bool get isRecovering => _isRecoveringBgSos;
  bool get isDispatching => _isDispatchingSos;
  bool get isDispatchCommitted => _dispatchCommitted;
  bool get isBusy =>
      _isRecoveringBgSos ||
      _isDispatchingSos ||
      _bgSosCountdownTimer != null ||
      _activeSosCountdownId != null;

  /// Handles a genuine `kNotifActionSos` tap (`IDLE -> COUNTING_DOWN`).
  ///
  /// Rejects duplicate deliveries while recovering, counting down, or dispatching.
  /// Persists `pending_bg_sos_json` BEFORE starting the 5-second timer; if
  /// persistence fails, does NOT start the countdown and reports failure.
  Future<bool> startCountdownFromAction(
    Map<String, dynamic>? activeTrip,
  ) async {
    if (isBusy || _isBgEscalating) {
      debugPrint(
        '[LisKo-BG-SOS] Ignoring duplicate kNotifActionSos while busy (state=$state, recovering=$_isRecoveringBgSos).',
      );
      return false;
    }

    final countdownId = _idGenerator();
    final nowMs = _now().millisecondsSinceEpoch;
    final expiresAtMs = nowMs + _countdownDuration.inMilliseconds;

    final dest = activeTrip?['destination'] as String? ?? 'Need Help';
    final tId = activeTrip?['tripId'] as String? ?? '';
    final totalSecs = activeTrip?['totalDurationSeconds'] as int? ?? 0;
    final startedMs = activeTrip?['startedAtMs'] as int?;
    final expMs = activeTrip?['expectedArrivalAtMs'] as int?;

    final snapshot = <String, dynamic>{
      'countdownId': countdownId,
      'expiresAtMs': expiresAtMs,
      'createdAtMs': nowMs,
      'tripId': tId,
      'destination': dest,
      'totalDurationSeconds': totalSecs,
      'startedAtMs': startedMs,
      'expectedArrivalAtMs': expMs,
    };

    // Synchronously reserve active ID before awaiting persistence so concurrent
    // duplicate notification deliveries cannot overlap.
    _activeSosCountdownId = countdownId;
    _activeSosExpiresAtMs = expiresAtMs;
    _activeTripSnapshot = snapshot;

    final saved = await _storage.savePendingBgSos(
      countdownId: countdownId,
      expiresAtMs: expiresAtMs,
      createdAtMs: nowMs,
      tripId: tId,
      destination: dest,
      totalDurationSeconds: totalSecs,
      startedAtMs: startedMs,
      expectedArrivalAtMs: expMs,
    );

    if (!saved) {
      debugPrint(
        '[LisKo-BG-SOS] Failed to persist pending_bg_sos_json for $countdownId. Aborting countdown.',
      );
      _activeSosCountdownId = null;
      _activeSosExpiresAtMs = null;
      _activeTripSnapshot = null;
      _emitEvent('sosDispatched', {
        'countdownId': countdownId,
        'success': false,
        'sentList': <String>[],
        'permissionDenied': false,
        'error': 'Unable to persist emergency countdown state.',
      });
      return false;
    }

    // Check if an immediate cancel arrived while awaiting persistence.
    if (_inFlightCancelId == countdownId) {
      _inFlightCancelId = null;
      await _storage.clearPendingBgSos(expectedCountdownId: countdownId);
      _activeSosCountdownId = null;
      _activeSosExpiresAtMs = null;
      _activeTripSnapshot = null;
      _emitEvent('sosCancelled', {'countdownId': countdownId});
      return false;
    }

    await _onBeforeCountdownStart();

    _bgSosCountdownTimer?.cancel();
    _bgSosCountdownTimer = Timer(_countdownDuration, () {
      _onCountdownExpired(countdownId);
    });

    _emitEvent('sosCountdownStarted', {
      'countdownId': countdownId,
      'expiresAtMs': expiresAtMs,
      'seconds': _countdownDuration.inSeconds,
    });
    return true;
  }

  /// Handles `cancelPendingSos` from the UI.
  ///
  /// Only cancels the matching active countdown. Stale, mismatched, or repeated
  /// cancellations are harmless no-ops. Once dispatch has passed the commit point,
  /// cancellation is explicitly rejected via `sosCancelRejected`.
  Future<void> handleCancelRequest(String? countdownId) async {
    if (countdownId == null || countdownId.isEmpty) return;

    if (_activeSosCountdownId == null || countdownId != _activeSosCountdownId) {
      debugPrint(
        '[LisKo-BG-SOS] Ignoring stale/mismatched cancelPendingSos($countdownId); active=$_activeSosCountdownId.',
      );
      return;
    }

    if (_dispatchCommitted) {
      debugPrint(
        '[LisKo-BG-SOS] Rejecting cancelPendingSos($countdownId): dispatch already committed.',
      );
      _emitEvent('sosCancelRejected', {'countdownId': countdownId});
      return;
    }

    if (_isDispatchingSos) {
      // Pre-commit window (between expiry and final pre-SMS check): record
      // cancellation so the pre-SMS check aborts cleanly and emits sosCancelled.
      _inFlightCancelId = countdownId;
      return;
    }

    if (_bgSosCountdownTimer == null) {
      // Persistence in-flight before timer started.
      _inFlightCancelId = countdownId;
      return;
    }

    // Active COUNTING_DOWN with matching countdownId.
    _bgSosCountdownTimer?.cancel();
    _bgSosCountdownTimer = null;

    await _storage.clearPendingBgSos(expectedCountdownId: countdownId);
    _activeSosCountdownId = null;
    _activeSosExpiresAtMs = null;
    _activeTripSnapshot = null;
    _inFlightCancelId = null;

    _emitEvent('sosCancelled', {'countdownId': countdownId});
    await _onRestoreSafetyCheck();
  }

  /// Aborts any active in-memory countdown and clears persisted pending state
  /// when the service is explicitly stopped (e.g., user tapped "I'm Safe" or ended trip).
  Future<void> abortForServiceStop() async {
    final activeId = _activeSosCountdownId;
    _bgSosCountdownTimer?.cancel();
    _bgSosCountdownTimer = null;
    if (activeId != null && !_dispatchCommitted) {
      await _storage.clearPendingBgSos(expectedCountdownId: activeId);
    }
    if (!_isDispatchingSos) {
      _activeSosCountdownId = null;
      _activeSosExpiresAtMs = null;
      _activeTripSnapshot = null;
      _inFlightCancelId = null;
    }
  }

  /// Bounded-grace recovery executed at the start of `_checkAndResumeActiveTripInBackground()`.
  ///
  /// Sets `_isRecoveringBgSos = true` synchronously before the first `await` and
  /// clears it in `finally`. Returns `true` if recovery took ownership of the
  /// service lifecycle (resumed countdown or executed grace-window dispatch).
  Future<bool> recoverPendingSosIfAny({
    Map<String, dynamic>? activeTripOverride,
  }) async {
    _isRecoveringBgSos = true;
    try {
      final pending = await _storage.readPendingBgSos();
      if (pending == null) return false;

      final countdownId = pending['countdownId'] as String? ?? '';
      final expiresAtMs = pending['expiresAtMs'] as int?;
      final pendingTripId = pending['tripId'] as String? ?? '';

      if (countdownId.isEmpty || expiresAtMs == null) {
        await _storage.clearPendingBgSos();
        return false;
      }

      // Always reload and check cancellation tombstone before recovering.
      final cancelledId = await _storage.readCancelledBgSosId();
      if (cancelledId == countdownId) {
        await _storage.clearPendingBgSos(expectedCountdownId: countdownId);
        _emitEvent('sosCancelled', {'countdownId': countdownId});
        return false;
      }

      // Never recover a request if its trip has already ended or changed.
      final activeTrip = activeTripOverride ?? await _storage.readActiveTrip();
      final tripIsValid =
          activeTrip != null &&
          activeTrip['isActive'] == true &&
          (pendingTripId.isEmpty || activeTrip['tripId'] == pendingTripId);
      if (!tripIsValid) {
        await _storage.clearPendingBgSos(expectedCountdownId: countdownId);
        return false;
      }

      final nowMs = _now().millisecondsSinceEpoch;
      final graceDeadlineMs = expiresAtMs + _recoveryGraceWindow.inMilliseconds;

      if (nowMs < expiresAtMs) {
        // Resume remaining countdown using original expiry timestamp.
        final remainingMs = expiresAtMs - nowMs;
        _activeSosCountdownId = countdownId;
        _activeSosExpiresAtMs = expiresAtMs;
        _activeTripSnapshot = pending;

        await _onBeforeCountdownStart();

        _bgSosCountdownTimer?.cancel();
        _bgSosCountdownTimer = Timer(Duration(milliseconds: remainingMs), () {
          _onCountdownExpired(countdownId);
        });

        _emitEvent('sosCountdownStarted', {
          'countdownId': countdownId,
          'expiresAtMs': expiresAtMs,
          'seconds': (remainingMs / 1000).ceil(),
        });
        return true;
      }

      if (nowMs <= graceDeadlineMs) {
        // Within 15-second bounded grace window: run the exact commit-point
        // dispatch sequence (reload cancel check -> delete pending -> final
        // cancel check -> commit -> single dispatch).
        _activeSosCountdownId = countdownId;
        _activeSosExpiresAtMs = expiresAtMs;
        _activeTripSnapshot = pending;
        await _onCountdownExpired(countdownId);
        return true;
      }

      // Expired beyond bounded grace window: discard stale request without dispatch.
      debugPrint(
        '[LisKo-BG-SOS] Discarding stale pending_bg_sos_json ($countdownId) expired beyond grace window.',
      );
      await _storage.clearPendingBgSos(expectedCountdownId: countdownId);
      return false;
    } finally {
      _isRecoveringBgSos = false;
    }
  }

  /// Countdown expiration and commit-point dispatch sequence.
  Future<void> _onCountdownExpired(String countdownId) async {
    if (_activeSosCountdownId != countdownId || _isDispatchingSos) return;

    // 1. Enter DISPATCHING synchronously in the Background Service isolate.
    _bgSosCountdownTimer?.cancel();
    _bgSosCountdownTimer = null;
    _isDispatchingSos = true;
    _isBgEscalating = true;

    final snapshot = _activeTripSnapshot ?? <String, dynamic>{};
    bool shouldRunPostDispatchCleanup = false;

    try {
      // 2-3. Reload SharedPreferences and check exact cancellation ID.
      final cancelledId = await _storage.readCancelledBgSosId();
      if (cancelledId == countdownId || _inFlightCancelId == countdownId) {
        await _storage.clearPendingBgSos(expectedCountdownId: countdownId);
        _emitEvent('sosCancelled', {'countdownId': countdownId});
        await _onRestoreSafetyCheck();
        return;
      }

      // 5. Delete the matching pending record and await success BEFORE SMS.
      final deleted = await _storage.clearPendingBgSos(
        expectedCountdownId: countdownId,
      );
      if (!deleted) {
        debugPrint(
          '[LisKo-BG-SOS] Failed to delete pending_bg_sos_json for $countdownId before SMS. Aborting to prevent duplicate dispatch.',
        );
        _emitEvent('sosDispatched', {
          'countdownId': countdownId,
          'success': false,
          'sentList': <String>[],
          'permissionDenied': false,
          'error': 'Unable to clear pending emergency state before dispatch.',
        });
        return;
      }

      // 6. Final cancellation reload/check immediately before invoking SMS.
      final finalCancelledId = await _storage.readCancelledBgSosId();
      if (finalCancelledId == countdownId || _inFlightCancelId == countdownId) {
        _emitEvent('sosCancelled', {'countdownId': countdownId});
        await _onRestoreSafetyCheck();
        return;
      }

      // 7. POINT OF NO RETURN (COMMIT POINT): synchronously commit dispatch.
      _dispatchCommitted = true;

      // 9. Invoke manual emergency SMS dispatch exactly once.
      BgEmergencyDispatchResult result;
      try {
        result = await _executeManualSosDispatch(snapshot, countdownId);
      } catch (e) {
        result = BgEmergencyDispatchResult(
          success: false,
          sentList: const [],
          permissionDenied: e.toString().contains('SMS_PERMISSION_DENIED'),
          error: e.toString(),
        );
      }

      _emitEvent('sosDispatched', {
        'countdownId': countdownId,
        'success': result.success,
        'sentList': result.sentList,
        'permissionDenied': result.permissionDenied,
        'error': result.error,
      });
      shouldRunPostDispatchCleanup = true;
    } finally {
      _dispatchCommitted = false;
      _isDispatchingSos = false;
      _isBgEscalating = false;
      _activeSosCountdownId = null;
      _activeSosExpiresAtMs = null;
      _activeTripSnapshot = null;
      _inFlightCancelId = null;
    }

    if (shouldRunPostDispatchCleanup && _onAfterDispatchComplete != null) {
      await _onAfterDispatchComplete();
    }
  }
}

BackgroundSosCountdownController? _bgSosController;

BackgroundSosCountdownController _ensureBgSosController(
  ServiceInstance service,
) {
  return _bgSosController ??= BackgroundSosCountdownController(
    emitEvent: (event, payload) => service.invoke(event, payload),
    onBeforeCountdownStart: () async {
      _bgSafetyCheckTimer?.cancel();
      _cancelBackgroundSafetyVibration('kNotifActionSos');
      await NotificationService().cancelArrivalAlarm();
    },
    onRestoreSafetyCheck: () async {
      await _restoreSafetyCheckIfStillRequired(service);
    },
    executeManualSosDispatch: (snapshot, countdownId) async {
      return _executeBackgroundEmergencyEscalation(
        service: service,
        destination: snapshot['destination'] as String? ?? 'Need Help',
        tripId: snapshot['tripId'] as String? ?? '',
        totalDurationSeconds: snapshot['totalDurationSeconds'] as int? ?? 0,
        startedAtMs: snapshot['startedAtMs'] as int?,
        expectedArrivalAtMs: snapshot['expectedArrivalAtMs'] as int?,
        isManualSos: true,
        alreadyClaimedEscalationLock: true,
        stopServiceOnComplete: false,
      );
    },
    onAfterDispatchComplete: () async {
      service.stopSelf();
    },
  );
}

/// Restores the 90-second safety-check timer/alarm if the active trip is still
/// in a safety-check window and has not yet expired, without altering its
/// persisted `safetyCheckDeadlineMs`.
Future<void> _restoreSafetyCheckIfStillRequired(ServiceInstance service) async {
  final activeTrip = await const LocalStorageService().readActiveTrip();
  if (activeTrip == null || activeTrip['isActive'] != true) return;

  final int? safetyMs = activeTrip['safetyCheckDeadlineMs'] as int?;
  if (safetyMs == null) return;

  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final dest = activeTrip['destination'] as String? ?? 'Campus';
  final tId = activeTrip['tripId'] as String? ?? '';
  final totalSecs = activeTrip['totalDurationSeconds'] as int? ?? 45 * 60;
  final startedMs = activeTrip['startedAtMs'] as int?;
  final expMs = activeTrip['expectedArrivalAtMs'] as int?;

  if (nowMs >= safetyMs) {
    await _executeBackgroundEmergencyEscalation(
      service: service,
      destination: dest,
      tripId: tId,
      totalDurationSeconds: totalSecs,
      startedAtMs: startedMs,
      expectedArrivalAtMs: expMs,
      isManualSos: false,
    );
    return;
  }

  final remainingWindowSecs = ((safetyMs - nowMs) / 1000).ceil();
  await NotificationService().showTimeoutAlarm(dest);
  _scheduleNextVibrationPhase(safetyMs);
  _bgSafetyCheckTimer?.cancel();
  _bgSafetyCheckTimer = Timer(Duration(seconds: remainingWindowSecs), () async {
    await _executeBackgroundEmergencyEscalation(
      service: service,
      destination: dest,
      tripId: tId,
      totalDurationSeconds: totalSecs,
      startedAtMs: startedMs,
      expectedArrivalAtMs: expMs,
      isManualSos: false,
    );
  });
}

/// Cancels active background safety vibration and phase timers.
void _cancelBackgroundSafetyVibration(String reason) {
  _bgVibrationPhaseTimer?.cancel();
  _bgVibrationPhaseTimer = null;
  Vibration.cancel();
  debugPrint('[LisKo-BG-Diag] Safety vibration cancelled reason=$reason');
}

/// Generates the haptic pulse pattern (2s on, 2s off) for a given active duration in milliseconds.
List<int> _buildPulsePattern(int activeDurationMs) {
  final List<int> pattern = [0];
  int remaining = activeDurationMs;
  while (remaining > 0) {
    final pulseOn = remaining >= 2000 ? 2000 : remaining;
    pattern.add(pulseOn);
    remaining -= pulseOn;
    if (remaining > 0) {
      final pulseOff = remaining >= 2000 ? 2000 : remaining;
      pattern.add(pulseOff);
      remaining -= pulseOff;
    }
  }
  return pattern;
}

/// Schedules and executes timestamp-based vibration phases for the 90-second safety window.
void _scheduleNextVibrationPhase(int safetyDeadlineMs) {
  _bgVibrationPhaseTimer?.cancel();

  final nowMs = DateTime.now().millisecondsSinceEpoch;
  if (nowMs >= safetyDeadlineMs) {
    Vibration.cancel();
    return;
  }

  final remainingWindowMs = safetyDeadlineMs - nowMs;
  final elapsedMs = 90000 - remainingWindowMs;
  final currentElapsed = elapsedMs < 0 ? 0 : elapsedMs;

  int phaseRemainingMs = 0;
  bool isVibratingPhase = false;
  String phaseName = '';

  if (currentElapsed < 20000) {
    // Phase 1 Active: 0s - 20s
    isVibratingPhase = true;
    phaseRemainingMs = 20000 - currentElapsed;
    phaseName = 'Phase 1 Active (0-20s)';
  } else if (currentElapsed < 30000) {
    // Phase 1 Silent: 20s - 30s
    isVibratingPhase = false;
    phaseRemainingMs = 30000 - currentElapsed;
    phaseName = 'Phase 1 Silent (20-30s)';
  } else if (currentElapsed < 50000) {
    // Phase 2 Active: 30s - 50s
    isVibratingPhase = true;
    phaseRemainingMs = 50000 - currentElapsed;
    phaseName = 'Phase 2 Active (30-50s)';
  } else if (currentElapsed < 60000) {
    // Phase 2 Silent: 50s - 60s
    isVibratingPhase = false;
    phaseRemainingMs = 60000 - currentElapsed;
    phaseName = 'Phase 2 Silent (50-60s)';
  } else if (currentElapsed < 80000) {
    // Phase 3 Active: 60s - 80s
    isVibratingPhase = true;
    phaseRemainingMs = 80000 - currentElapsed;
    phaseName = 'Phase 3 Active (60-80s)';
  } else {
    // Phase 3 Silent: 80s - 90s
    isVibratingPhase = false;
    phaseRemainingMs = safetyDeadlineMs - nowMs;
    phaseName = 'Phase 3 Silent (80-90s)';
  }

  debugPrint(
    '[LisKo-BG-Diag] Safety vibration restore elapsed=${currentElapsed}ms phase=$phaseName remainingMs=$phaseRemainingMs',
  );

  if (isVibratingPhase && phaseRemainingMs > 0) {
    debugPrint(
      '[LisKo-BG-Diag] Safety vibration ACTIVE remainingMs=$phaseRemainingMs',
    );
    final pattern = _buildPulsePattern(phaseRemainingMs);
    Vibration.vibrate(pattern: pattern);
  } else {
    debugPrint(
      '[LisKo-BG-Diag] Safety vibration SILENT remainingMs=$phaseRemainingMs',
    );
    Vibration.cancel();
  }

  _bgVibrationPhaseTimer = Timer(Duration(milliseconds: phaseRemainingMs), () {
    _scheduleNextVibrationPhase(safetyDeadlineMs);
  });
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  debugPrint('[LisKo-BG-Diag] BackgroundService onStart() entered');

  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
      debugPrint(
        '[LisKo-BG-Diag] Firebase initialized in BackgroundService isolate',
      );
    }
    await FirebaseEmulatorConfig.configureIfEnabled();
    final firebaseService = FirebaseService()
      ..configureAuthPolicy(allowSignIn: false);
    await firebaseService.ensureAnonymousAuth();
  } catch (e) {
    debugPrint(
      '[LisKo-BG-Diag] Firebase initialization notice in BackgroundService isolate: $e',
    );
  }

  try {
    await NotificationService().initializeForBackgroundService();
  } catch (e) {
    debugPrint(
      '[LisKo-BG-Diag] NotificationService background init notice: $e',
    );
  }

  final sosController = _ensureBgSosController(service);

  service.on('stopService').listen((event) async {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService received stopService event, stopping monitoring and calling stopSelf()',
    );
    await sosController.abortForServiceStop();
    _bgPeriodicTimer?.cancel();
    _bgSafetyCheckTimer?.cancel();
    _bgDeadlineTimer?.cancel();
    _cancelBackgroundSafetyVibration('stopService');
    debugPrint('[LisKo-BG-Diag] Deadline timer cancelled reason=end');
    GeofenceService().stopMonitoring();
    await NotificationService().cancelPersistentTripNotification();
    service.stopSelf();
  });

  service.on('startTripMonitoring').listen((event) async {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService received startTripMonitoring event: $event',
    );
    await _checkAndResumeActiveTripInBackground(service);
  });

  service.on('notificationAction').listen((event) async {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService received notificationAction event: $event',
    );
    final actionId = event?['actionId'] as String? ?? '';
    await _handleBackgroundNotificationAction(service, actionId);
  });

  service.on('cancelPendingSos').listen((event) async {
    final countdownId = event?['countdownId'] as String?;
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService received cancelPendingSos event: countdownId=$countdownId',
    );
    await sosController.handleCancelRequest(countdownId);
  });

  service.on('updateNotification').listen((event) {
    if (event == null) return;
    final title = event['title'] as String?;
    final content = event['content'] as String?;
    final expMs = event['expectedArrivalAtMs'] as int?;
    if (title != null && content != null) {
      _showNotification888(
        title: title,
        content: content,
        expectedArrivalAtMs: expMs,
      );
    }
  });

  // Execute autonomous background restore check on entry (handles START_STICKY process death restarts)
  await _checkAndResumeActiveTripInBackground(service);
}

void _showNotification888({
  required String title,
  required String content,
  int? expectedArrivalAtMs,
}) {
  debugPrint(
    '[LisKo-BG-Diag] Notification 888 native countdown target=$expectedArrivalAtMs',
  );
  final plugin = FlutterLocalNotificationsPlugin();
  plugin.show(
    id: 888,
    title: title,
    body: content,
    notificationDetails: NotificationDetails(
      android: AndroidNotificationDetails(
        'lisko_trip_channel',
        'Lisko Trip Monitoring',
        icon: 'ic_bg_service_small',
        ongoing: true,
        autoCancel: false,
        showWhen: expectedArrivalAtMs != null,
        when: expectedArrivalAtMs,
        usesChronometer: expectedArrivalAtMs != null,
        chronometerCountDown: expectedArrivalAtMs != null,
        importance: Importance.low,
        priority: Priority.low,
        visibility: NotificationVisibility.public,
        category: AndroidNotificationCategory.status,
      ),
    ),
  );
}

Future<void> _handleBackgroundNotificationAction(
  ServiceInstance service,
  String actionId,
) async {
  if (actionId == kNotifActionSafe) {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService handling kNotifActionSafe ("I\'m Safe")',
    );
    await _ensureBgSosController(service).abortForServiceStop();
    _bgPeriodicTimer?.cancel();
    _bgSafetyCheckTimer?.cancel();
    _bgDeadlineTimer?.cancel();
    _cancelBackgroundSafetyVibration('kNotifActionSafe');
    debugPrint('[LisKo-BG-Diag] Deadline timer cancelled reason=safe_action');
    GeofenceService().stopMonitoring();

    // Read active trip state BEFORE marking inactive
    final activeTrip = await const LocalStorageService().readActiveTrip();
    final String dest = activeTrip?['destination'] as String? ?? '';
    final String tId = activeTrip?['tripId'] as String? ?? '';
    final int totalSecs = activeTrip?['totalDurationSeconds'] as int? ?? 0;
    final int? startedMs = activeTrip?['startedAtMs'] as int?;
    final int? expectedMs = activeTrip?['expectedArrivalAtMs'] as int?;
    final bool isArrived = activeTrip?['isArrived'] as bool? ?? false;
    final bool isTimeoutWarning =
        activeTrip?['isTimeoutWarning'] as bool? ?? false;
    final bool wasExt = activeTrip?['wasExtended'] as bool? ?? false;

    // Immediate local safety shutdown
    await const LocalStorageService().saveActiveTrip(isActive: false);
    await NotificationService().cancelPersistentTripNotification();
    await NotificationService().cancelArrivalAlarm();

    // Perform safe-arrival completion work if trip was in an active safety check state
    if (isArrived || isTimeoutWarning) {
      try {
        final storage = const LocalStorageService();
        final history = await storage.readTripHistory();
        history.add(
          TripRecord(
            id: tId.isNotEmpty
                ? tId
                : DateTime.now().millisecondsSinceEpoch.toString(),
            destination: dest,
            durationMinutes: totalSecs ~/ 60,
            status: 'Arrived Safely',
            timestamp: startedMs != null
                ? DateTime.fromMillisecondsSinceEpoch(startedMs)
                : DateTime.now(),
            wasExtended: wasExt,
          ),
        );
        await storage.saveTripHistory(history);

        if (tId.isNotEmpty && startedMs != null) {
          await FirebaseService().saveOrUpdateTrip(
            tripId: tId,
            destination: dest,
            estimatedTravelMinutes: totalSecs ~/ 60,
            startedAt: DateTime.fromMillisecondsSinceEpoch(startedMs),
            expectedArrivalAt: expectedMs != null
                ? DateTime.fromMillisecondsSinceEpoch(expectedMs)
                : null,
            completedAt: DateTime.now(),
            status: 'arrived',
            wasExtended: wasExt,
          );
        }

        if (dest.isNotEmpty) {
          try {
            await SmsAlertService().dispatchPrimaryArrivalSms(
              destination: dest,
            );
          } catch (e) {
            debugPrint('[LisKo-BG-Diag] Primary safe arrival SMS notice: $e');
          }
        }

        await const LocalStorageService().saveTripCompletedFeedback(true);
      } catch (e) {
        debugPrint(
          '[LisKo-BG-Diag] Error completing safe arrival in background: $e',
        );
      }
    }

    await const LocalStorageService().consumePendingActionIfMatches(actionId);
    service.stopSelf();
  } else if (actionId == kNotifActionExtend) {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService handling kNotifActionExtend ("+15 min")',
    );
    _bgSafetyCheckTimer?.cancel();
    _cancelBackgroundSafetyVibration('kNotifActionExtend');
    await NotificationService().cancelArrivalAlarm();
    await _checkAndResumeActiveTripInBackground(service);
  } else if (actionId == kNotifActionSos) {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService handling kNotifActionSos ("Need Help") via 5s countdown',
    );
    final activeTrip = await const LocalStorageService().readActiveTrip();
    await _ensureBgSosController(service).startCountdownFromAction(activeTrip);
  }
}

Future<void> _checkAndResumeActiveTripInBackground(
  ServiceInstance service,
) async {
  debugPrint(
    '[LisKo-BG-Diag] BackgroundService _checkAndResumeActiveTripInBackground() executing',
  );

  final sosController = _ensureBgSosController(service);

  // Bounded-grace recovery for any interrupted background SOS countdown.
  // recoverPendingSosIfAny() sets _isRecoveringBgSos = true synchronously
  // before the very first await and clears it in finally.
  final recoveredSos = await sosController.recoverPendingSosIfAny();
  if (recoveredSos) {
    return;
  }

  // Process any pending persisted action first
  final pendingAction = await const LocalStorageService()
      .readAndClearPendingAction();
  if (pendingAction != null && pendingAction.isNotEmpty) {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService: Found pending notification action "$pendingAction"',
    );
    await _handleBackgroundNotificationAction(service, pendingAction);
    if (pendingAction == kNotifActionSafe || pendingAction == kNotifActionSos) {
      return;
    }
  }

  final activeTrip = await const LocalStorageService().readActiveTrip();

  if (activeTrip == null) {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService: No active trip record found in LocalStorageService (null). Stopping monitoring.',
    );
    _bgPeriodicTimer?.cancel();
    _bgSafetyCheckTimer?.cancel();
    GeofenceService().stopMonitoring();
    await NotificationService().cancelPersistentTripNotification();
    service.stopSelf();
    return;
  }

  if (activeTrip['isActive'] != true) {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService: Active trip record marked inactive in LocalStorageService. Stopping monitoring.',
    );
    _bgPeriodicTimer?.cancel();
    _bgSafetyCheckTimer?.cancel();
    GeofenceService().stopMonitoring();
    await NotificationService().cancelPersistentTripNotification();
    service.stopSelf();
    return;
  }

  final String destination = activeTrip['destination'] as String? ?? 'Campus';
  final int? expMs = activeTrip['expectedArrivalAtMs'] as int?;
  final int? safetyMs = activeTrip['safetyCheckDeadlineMs'] as int?;
  final bool isArrived = activeTrip['isArrived'] as bool? ?? false;
  final bool isTimeout = activeTrip['isTimeoutWarning'] as bool? ?? false;
  final bool suppressArrivalUntilExit =
      activeTrip['suppressArrivalUntilExit'] as bool? ?? false;
  final String tripId = activeTrip['tripId'] as String? ?? '';
  final int totalSecs = activeTrip['totalDurationSeconds'] as int? ?? 45 * 60;
  final int? startedMs = activeTrip['startedAtMs'] as int?;

  final now = DateTime.now();
  final nowMs = now.millisecondsSinceEpoch;

  debugPrint(
    '[LisKo-BG-Diag] BackgroundService restoring trip: destination=$destination, '
    'expMs=$expMs, safetyMs=$safetyMs, isArrived=$isArrived, isTimeout=$isTimeout, '
    'suppressArrivalUntilExit=$suppressArrivalUntilExit, tripId=$tripId',
  );

  // CASE 4: Safety check active and expired (now >= safetyCheckDeadlineMs) -> Catch-up Emergency Escalation
  if (safetyMs != null && nowMs >= safetyMs && !_isBgEscalating) {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService: Catch-up 90s safety check expired while closed. Escalating emergency alert.',
    );
    await _executeBackgroundEmergencyEscalation(
      service: service,
      destination: destination,
      tripId: tripId,
      totalDurationSeconds: totalSecs,
      startedAtMs: startedMs,
      expectedArrivalAtMs: expMs,
      isManualSos: false,
    );
    return;
  }

  // CASE 3: Safety check active and window still open (now < safetyCheckDeadlineMs) -> Restore 90s response window
  if (safetyMs != null && nowMs < safetyMs) {
    final remainingWindowSecs = ((safetyMs - nowMs) / 1000).ceil();
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService: Catch-up 90s safety check active with $remainingWindowSecs s remaining.',
    );
    await NotificationService().showTimeoutAlarm(destination);

    _scheduleNextVibrationPhase(safetyMs);

    _bgSafetyCheckTimer?.cancel();
    _bgSafetyCheckTimer = Timer(
      Duration(seconds: remainingWindowSecs),
      () async {
        await _executeBackgroundEmergencyEscalation(
          service: service,
          destination: destination,
          tripId: tripId,
          totalDurationSeconds: totalSecs,
          startedAtMs: startedMs,
          expectedArrivalAtMs: expMs,
          isManualSos: false,
        );
      },
    );
    return;
  }

  // CASE 2: Trip active and now >= expectedArrivalAtMs without safety check -> Catch-up Timeout
  if (expMs != null && nowMs >= expMs && !isArrived && !isTimeout) {
    debugPrint(
      '[LisKo-BG-Diag] BackgroundService: Catch-up Trip deadline expired while closed. Entering 90s timeout safety check.',
    );
    await _handleBackgroundTimeoutDetected(
      service: service,
      destination: destination,
      tripId: tripId,
      totalDurationSeconds: totalSecs,
      startedAtMs: startedMs,
      expectedArrivalAtMs: expMs,
    );
    return;
  }

  // CASE 1: Trip active and ongoing (now < expectedArrivalAtMs, not arrived/timeout) -> Continuous Monitoring
  if (expMs != null && nowMs < expMs && !isArrived && !isTimeout) {
    _showNotification888(
      title: 'Lisko: Active Travel Timer',
      content: 'Heading to $destination',
      expectedArrivalAtMs: expMs,
    );

    // Start GPS Location Stream in Background Isolate
    await GeofenceService().startMonitoring(
      destination: destination,
      suppressArrivalUntilExit: suppressArrivalUntilExit,
      onArrival: (target, distance) async {
        debugPrint(
          '[LisKo-BG-Diag] BackgroundService: Geofence arrival detected at ${distance.toStringAsFixed(1)}m from ${target.name}',
        );
        await _handleBackgroundArrivalDetected(
          service: service,
          destination: target.name,
          tripId: tripId,
          totalDurationSeconds: totalSecs,
          startedAtMs: startedMs,
          expectedArrivalAtMs: expMs,
        );
      },
    );

    // Schedule exact one-shot deadline timer for remaining duration
    final remainingMs = expMs - nowMs;
    if (remainingMs > 0) {
      _bgDeadlineTimer?.cancel();
      debugPrint(
        '[LisKo-BG-Diag] Deadline timer scheduled expMs=$expMs remainingMs=$remainingMs',
      );
      _bgDeadlineTimer = Timer(Duration(milliseconds: remainingMs), () async {
        debugPrint('[LisKo-BG-Diag] Deadline timer fired');
        await _handleBackgroundTimeoutDetected(
          service: service,
          destination: destination,
          tripId: tripId,
          totalDurationSeconds: totalSecs,
          startedAtMs: startedMs,
          expectedArrivalAtMs: expMs,
        );
      });
    }

    // Secondary 30-second periodic timer fallback to catch missed timers or state recovery
    _bgPeriodicTimer?.cancel();
    _bgPeriodicTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      final currentNow = DateTime.now();
      final currentMs = currentNow.millisecondsSinceEpoch;

      if (currentMs >= expMs) {
        _bgPeriodicTimer?.cancel();
        debugPrint(
          '[LisKo-BG-Diag] BackgroundService: Periodic deadline check expired. Entering timeout.',
        );
        await _handleBackgroundTimeoutDetected(
          service: service,
          destination: destination,
          tripId: tripId,
          totalDurationSeconds: totalSecs,
          startedAtMs: startedMs,
          expectedArrivalAtMs: expMs,
        );
      }
    });
  }
}

Future<void> _handleBackgroundArrivalDetected({
  required ServiceInstance service,
  required String destination,
  required String tripId,
  required int totalDurationSeconds,
  int? startedAtMs,
  int? expectedArrivalAtMs,
}) async {
  final current = await const LocalStorageService().readActiveTrip();
  if (current == null || current['isArrived'] == true) return;

  _bgDeadlineTimer?.cancel();
  debugPrint('[LisKo-BG-Diag] Deadline timer cancelled reason=arrival');

  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final safetyDeadlineMs = nowMs + 90000;

  await const LocalStorageService().saveActiveTrip(
    isActive: true,
    destination: destination,
    totalDurationSeconds: totalDurationSeconds,
    expectedArrivalAtMs: expectedArrivalAtMs,
    isArrived: true,
    isTimeoutWarning: false,
    safetyCheckDeadlineMs: safetyDeadlineMs,
    tripId: tripId,
    startedAtMs: startedAtMs,
  );

  service.invoke('arrivalDetected', {'destination': destination});

  final bool isUserEmergency = await const LocalStorageService()
      .readEmergencyActive();
  if (isUserEmergency) {
    debugPrint(
      '[LisKo-BG-Diag] Arrival detected while user-initiated emergency is active. Suppressing arrival alarm vibration.',
    );
    return;
  }

  await NotificationService().showArrivalAlarm(destination);
  _scheduleNextVibrationPhase(safetyDeadlineMs);

  _bgSafetyCheckTimer?.cancel();
  _bgSafetyCheckTimer = Timer(const Duration(seconds: 90), () async {
    await _executeBackgroundEmergencyEscalation(
      service: service,
      destination: destination,
      tripId: tripId,
      totalDurationSeconds: totalDurationSeconds,
      startedAtMs: startedAtMs,
      expectedArrivalAtMs: expectedArrivalAtMs,
      isManualSos: false,
    );
  });
}

Future<void> _handleBackgroundTimeoutDetected({
  required ServiceInstance service,
  required String destination,
  required String tripId,
  required int totalDurationSeconds,
  int? startedAtMs,
  int? expectedArrivalAtMs,
}) async {
  final current = await const LocalStorageService().readActiveTrip();
  if (current == null || current['isActive'] != true) {
    debugPrint(
      '[LisKo-BG-Diag] Timeout validation rejected reason=no_active_trip',
    );
    return;
  }
  if (current['isArrived'] == true) {
    debugPrint(
      '[LisKo-BG-Diag] Timeout validation rejected reason=already_arrived',
    );
    return;
  }
  if (current['isTimeoutWarning'] == true) {
    debugPrint(
      '[LisKo-BG-Diag] Timeout validation rejected reason=already_in_timeout_warning',
    );
    return;
  }
  if (expectedArrivalAtMs != null && current['expectedArrivalAtMs'] != null) {
    final storedExp = current['expectedArrivalAtMs'] as int;
    if (storedExp != expectedArrivalAtMs) {
      debugPrint(
        '[LisKo-BG-Diag] Timeout validation rejected reason=expectedArrivalAtMs_mismatch (storedExp=$storedExp != expectedArrivalAtMs=$expectedArrivalAtMs)',
      );
      return;
    }
  }

  debugPrint('[LisKo-BG-Diag] Timeout validation accepted');

  _bgDeadlineTimer?.cancel();
  _bgPeriodicTimer?.cancel();

  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final safetyDeadlineMs = nowMs + 90000;

  await const LocalStorageService().saveActiveTrip(
    isActive: true,
    destination: destination,
    totalDurationSeconds: totalDurationSeconds,
    expectedArrivalAtMs: expectedArrivalAtMs,
    isArrived: false,
    isTimeoutWarning: true,
    safetyCheckDeadlineMs: safetyDeadlineMs,
    tripId: tripId,
    startedAtMs: startedAtMs,
  );

  await NotificationService().showTimeoutAlarm(destination);
  service.invoke('timeoutDetected', {'destination': destination});

  _scheduleNextVibrationPhase(safetyDeadlineMs);

  _bgSafetyCheckTimer?.cancel();
  _bgSafetyCheckTimer = Timer(const Duration(seconds: 90), () async {
    await _executeBackgroundEmergencyEscalation(
      service: service,
      destination: destination,
      tripId: tripId,
      totalDurationSeconds: totalDurationSeconds,
      startedAtMs: startedAtMs,
      expectedArrivalAtMs: expectedArrivalAtMs,
      isManualSos: false,
    );
  });
}

Future<BgEmergencyDispatchResult> _executeBackgroundEmergencyEscalation({
  required ServiceInstance service,
  required String destination,
  required String tripId,
  required int totalDurationSeconds,
  int? startedAtMs,
  int? expectedArrivalAtMs,
  required bool isManualSos,
  bool alreadyClaimedEscalationLock = false,
  bool stopServiceOnComplete = true,
}) async {
  // Synchronous re-entrant guard acquired BEFORE any await
  if (!alreadyClaimedEscalationLock) {
    if (_isBgEscalating) {
      return const BgEmergencyDispatchResult(
        success: false,
        sentList: [],
        error: 'Escalation already in progress.',
      );
    }
    _isBgEscalating = true;
  }
  _cancelBackgroundSafetyVibration('escalation');

  List<String> sentList = [];
  bool permissionDenied = false;
  String? dispatchError;

  try {
    // Non-destructive peek at pending notification action
    final pendingAction = await const LocalStorageService().peekPendingAction();

    // Abort automatic escalation if user selected "I'm Safe" or "+15 MIN"
    // Do NOT erase pendingAction so the SAFE or EXTEND handler can take full ownership.
    if (!isManualSos && pendingAction == kNotifActionSafe) {
      debugPrint(
        '[LisKo-BG-Diag] Escalation aborted: Pending "I\'m Safe" action detected.',
      );
      return const BgEmergencyDispatchResult(
        success: false,
        sentList: [],
        error: 'Aborted: pending safe action.',
      );
    }
    if (!isManualSos && pendingAction == kNotifActionExtend) {
      debugPrint(
        '[LisKo-BG-Diag] Escalation aborted: Pending "+15 MIN" action detected.',
      );
      return const BgEmergencyDispatchResult(
        success: false,
        sentList: [],
        error: 'Aborted: pending extend action.',
      );
    }

    final bool effectiveIsManualSos =
        isManualSos || (pendingAction == kNotifActionSos);
    if (pendingAction == kNotifActionSos) {
      await const LocalStorageService().consumePendingActionIfMatches(
        kNotifActionSos,
      );
    }

    // Immediate pre-SMS fresh state verification
    final freshTrip = await const LocalStorageService().readActiveTrip();
    if (freshTrip == null || freshTrip['isActive'] != true) {
      debugPrint(
        '[LisKo-BG-Diag] Pre-SMS verification failed: trip is no longer active. Aborting escalation.',
      );
      return const BgEmergencyDispatchResult(
        success: false,
        sentList: [],
        error: 'Trip is no longer active.',
      );
    }
    if (!effectiveIsManualSos &&
        freshTrip['isArrived'] != true &&
        freshTrip['isTimeoutWarning'] != true) {
      debugPrint(
        '[LisKo-BG-Diag] Pre-SMS verification failed: safety check is no longer active. Aborting escalation.',
      );
      return const BgEmergencyDispatchResult(
        success: false,
        sentList: [],
        error: 'Safety check is no longer active.',
      );
    }

    if (!effectiveIsManualSos) {
      final claimed = await const LocalStorageService()
          .claimAutomaticEscalation();
      if (!claimed) {
        debugPrint(
          '[LisKo-BG-Diag] BackgroundService: Escalation already claimed by another handler. Skipping duplicate dispatch.',
        );
        return const BgEmergencyDispatchResult(
          success: false,
          sentList: [],
          error: 'Escalation already claimed.',
        );
      }
    }

    debugPrint(
      '[LisKo-BG-Diag] BackgroundService executing emergency SMS escalation (manual=$effectiveIsManualSos).',
    );

    final locResult = await LocationService().acquireEmergencyLocation(
      tripId: tripId,
      allowPositionStream: false,
    );

    final double? lat = locResult.latitude;
    final double? lng = locResult.longitude;
    final double? acc = locResult.accuracy;
    final String? locationError = locResult.locationError;
    final bool isLastKnown = locResult.isFallbackLocation;
    final DateTime? locationCapturedAt = locResult.capturedAt;

    final bool freshIsArrived = (freshTrip['isArrived'] as bool?) ?? false;
    final bool wasExt = (freshTrip['wasExtended'] as bool?) ?? false;

    permissionDenied = (locationError == 'Permission Denied');

    // Isolated SMS dispatch block
    try {
      if (effectiveIsManualSos) {
        sentList = await SmsAlertService().sendManualSos(
          latitude: lat,
          longitude: lng,
          accuracy: acc,
          locationError: locationError,
          isLastKnown: isLastKnown,
          locationCapturedAt: locationCapturedAt,
        );
      } else {
        sentList = await SmsAlertService().dispatchEmergencyAlert(
          destination: destination,
          latitude: lat,
          longitude: lng,
          accuracy: acc,
          locationError: locationError,
          isArrived: freshIsArrived,
          isLastKnown: isLastKnown,
          locationCapturedAt: locationCapturedAt,
        );
      }
      await NotificationService().showEmergencySentNotification(
        sentList,
        permissionDenied: permissionDenied,
        isManualSos: effectiveIsManualSos,
      );
    } catch (e) {
      dispatchError = e.toString();
      if (dispatchError.contains('SMS_PERMISSION_DENIED')) {
        permissionDenied = true;
      }
      try {
        await NotificationService().showEmergencySentNotification(
          const [],
          permissionDenied: permissionDenied,
          isManualSos: effectiveIsManualSos,
        );
      } catch (_) {}
    }

    final storage = const LocalStorageService();
    final emergencyEventId = FirebaseService.generateEmergencyEventId();

    await finalizeBackgroundEmergencyPostSms(
      storage: storage,
      firebaseService: FirebaseService(),
      emergencyEventId: emergencyEventId,
      tripId: tripId,
      destination: destination,
      totalDurationSeconds: totalDurationSeconds,
      startedAtMs: startedAtMs,
      expectedArrivalAtMs: expectedArrivalAtMs,
      effectiveIsManualSos: effectiveIsManualSos,
      freshIsArrived: freshIsArrived,
      wasExtended: wasExt,
      latitude: lat,
      longitude: lng,
      onLocalCleanup: () async {
        _bgPeriodicTimer?.cancel();
        _bgSafetyCheckTimer?.cancel();
        GeofenceService().stopMonitoring();
        await NotificationService().cancelPersistentTripNotification();
        await NotificationService().cancelArrivalAlarm();
      },
    );

    return BgEmergencyDispatchResult(
      success: sentList.isNotEmpty,
      sentList: sentList,
      permissionDenied: permissionDenied,
      error: sentList.isEmpty
          ? (dispatchError ?? 'No trusted contacts received emergency SMS.')
          : null,
    );
  } catch (e) {
    debugPrint('[LisKo-BG-Diag] Background emergency escalation error: $e');
    return BgEmergencyDispatchResult(
      success: false,
      sentList: sentList,
      permissionDenied: permissionDenied,
      error: e.toString(),
    );
  } finally {
    if (!alreadyClaimedEscalationLock) {
      _isBgEscalating = false;
    }
    if (stopServiceOnComplete) {
      service.stopSelf();
    }
  }
}

/// Executes post-SMS emergency finalization in strict offline-safe order:
/// 1. Local emergency history persistence.
/// 2. Local active-trip deactivation (`saveActiveTrip(isActive: false)`), which
///    also prevents `claimAutomaticEscalation()` from firing a second timeout SMS.
/// 3. Local timer, geofence, and notification cleanup.
/// 4. Bounded Firestore `saveOrUpdateTrip()` and `logEmergencyEvent()` writes
///    (queued offline without blocking dispatch result emission or teardown).
@visibleForTesting
Future<void> finalizeBackgroundEmergencyPostSms({
  required LocalStorageService storage,
  required FirebaseService firebaseService,
  required String emergencyEventId,
  required String tripId,
  required String destination,
  required int totalDurationSeconds,
  required int? startedAtMs,
  required int? expectedArrivalAtMs,
  required bool effectiveIsManualSos,
  required bool freshIsArrived,
  required bool wasExtended,
  required double? latitude,
  required double? longitude,
  required Future<void> Function() onLocalCleanup,
  Duration firestoreWriteTimeout = const Duration(seconds: 2),
}) async {
  final String recordId = tripId.isNotEmpty ? tripId : emergencyEventId;

  // 1. Local emergency history persistence (offline-first, never blocked by Firebase)
  try {
    final history = await storage.readTripHistory();
    final String historyStatus = effectiveIsManualSos
        ? 'Need Help'
        : (freshIsArrived ? 'Arrival Unconfirmed' : 'Timer Expired');

    final newTrip = TripRecord(
      id: recordId,
      destination: destination,
      durationMinutes: totalDurationSeconds ~/ 60,
      status: historyStatus,
      timestamp: DateTime.now(),
      wasExtended: wasExtended,
    );
    final existingIndex = history.indexWhere((t) => t.id == recordId);
    List<TripRecord> updatedHistory;
    if (existingIndex >= 0) {
      updatedHistory = List<TripRecord>.from(history);
      updatedHistory[existingIndex] = newTrip;
    } else {
      updatedHistory = [...history, newTrip];
    }
    await storage.saveTripHistory(updatedHistory);
  } catch (e) {
    debugPrint('[LisKo-BG-Diag] Local history save error: $e');
  }

  // 2. Mark local trip inactive immediately so claimAutomaticEscalation()
  //    returns false and UI resume sees the completed trip even when offline.
  try {
    await storage.saveActiveTrip(isActive: false);
  } catch (e) {
    debugPrint('[LisKo-BG-Diag] Local active trip deactivation error: $e');
  }

  // 3. Local timer, geofence, and notification cleanup (independent of Firebase)
  try {
    await onLocalCleanup();
  } catch (e) {
    debugPrint('[LisKo-BG-Diag] Cleanup error: $e');
  }

  // 4. Bounded Firestore writes (remain queued for offline sync when timed out)
  try {
    if (tripId.isNotEmpty && startedAtMs != null) {
      await firebaseService.saveOrUpdateTrip(
        tripId: tripId,
        destination: destination,
        estimatedTravelMinutes: totalDurationSeconds ~/ 60,
        startedAt: DateTime.fromMillisecondsSinceEpoch(startedAtMs),
        expectedArrivalAt: expectedArrivalAtMs != null
            ? DateTime.fromMillisecondsSinceEpoch(expectedArrivalAtMs)
            : null,
        completedAt: DateTime.now(),
        status: effectiveIsManualSos ? 'help_requested' : 'expired',
        wasExtended: wasExtended,
        authTimeout: firestoreWriteTimeout,
        writeTimeout: firestoreWriteTimeout,
      );
    }

    await firebaseService.logEmergencyEvent(
      eventId: emergencyEventId,
      deviceId: 'local_device',
      tripId: tripId,
      latitude: latitude,
      longitude: longitude,
      emergencyType: effectiveIsManualSos ? 'SOS' : 'TIMEOUT_ESCALATION',
      authTimeout: firestoreWriteTimeout,
      writeTimeout: firestoreWriteTimeout,
    );
  } catch (e) {
    debugPrint('[LisKo-BG-Diag] Firestore emergency log error: $e');
  }
}
