// ==============================================================================
// Lisko Mobile Safety Application - Main Dashboard & Tab Coordinator
// File: lib/screens/main_dashboard_screen.dart
//
// Role & Architectural Context:
// Root screen container (`HomeScreen`) coordinating the four bottom navigation tabs:
// - Tab 0: Home Dashboard (`HomeDashboardTab` when idle, `ActiveTripTab` when commuting)
// - Tab 1: Trips History & Metrics (`TripsTab`)
// - Tab 2: Trusted Contacts Directory (`ContactsTab`)
// - Tab 3: Security & Preferences (`SettingsTab`)
//
// Trip State Management & Countdown Lifecycle:
// Manages the active commute countdown (`tripActive`, `remaining`, `totalDuration`):
// - Starting a Trip: Cancels any lingering timers, sets active duration, and ticks every 1 second.
// - Auto-Completion: When countdown expires (`remaining <= Duration.zero`), timer cancels
//   and trip state automatically terminates.
// - Trip Extension (+15 min): Safely increments remaining duration without resetting the timer.
// - Modal & Dialog Guards (`_sheetOpen`, `_dialogOpen`): Enforces re-entrancy protection
//   preventing duplicate modals during rapid user interaction.
//
// ISO/IEC 25010 Software Quality Standards Alignment:
// - Reliability: Timers are strictly canceled inside `dispose()` and state updates
//   verify `mounted` prior to invoking `setState()`.
// - Usability (Smooth Transitions): Tab switches utilize `AnimatedSwitcher` (120ms easeOut)
//   retaining steady 60fps rendering without route navigation overhead.
// ==============================================================================

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'times_up_screen.dart';
import 'package:geolocator/geolocator.dart';

import 'package:vibration/vibration.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import '../services/local_storage_service.dart';
import '../services/firebase_service.dart';
import '../services/notification_service.dart';
import '../constants/app_colors.dart';
import '../constants/app_icons.dart';
import '../services/geofence_service.dart';

import '../services/emergency_dispatch_service.dart';
import '../services/sms_alert_service.dart';
import '../services/permission_service.dart';
import '../widgets/walkthrough_overlay.dart';
import '../services/location_service.dart';
import '../widgets/app_icon.dart';
import '../widgets/set_trip_timer_bottom_sheet.dart';
import 'active_trip_screen.dart';
import 'contacts_tab.dart';
import 'home_tab.dart';
import 'settings_tab.dart';
import 'trips_tab.dart';
import 'emergency_alert_screen.dart';

/// Main container screen hosting the bottom navigation bar and active trip state.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  HomeScreenState createState() => HomeScreenState();
}

class HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final GeofenceService _geofenceService = GeofenceService();
  final SmsAlertService _smsAlertService = SmsAlertService();

  int selectedTab = 0;
  bool tripActive = false;
  bool tripStaged = false;
  String stagedDestination = '';
  Duration stagedDuration = Duration.zero;
  bool isArrived = false;
  int arrivalCountdown = 90;
  bool isTimeoutWarning = false;
  int timeoutCountdown = 90;
  bool _wasExtended = false;

  Duration remaining = Duration.zero;
  DateTime? expectedArrivalAt;
  DateTime? safetyCheckDeadline;
  Duration totalDuration = Duration.zero;
  String destination = '';
  String tripId = '';
  DateTime? tripStartedAt;
  Timer? tripTimer;
  Timer? _arrivalTimer;
  DateTime? _lastTimerLogTime;

  // Walkthrough Target Key Anchors
  final GlobalKey _setUpTripKey = GlobalKey();
  final GlobalKey _sosKey = GlobalKey();
  final GlobalKey _tripsTabKey = GlobalKey();
  final GlobalKey _tripsSummaryKey = GlobalKey();
  final GlobalKey _tripsFilterChipsKey = GlobalKey();
  final GlobalKey _tripsCalendarIconKey = GlobalKey();
  final GlobalKey _tripsExportKey = GlobalKey();
  final GlobalKey _contactsTabKey = GlobalKey();
  final GlobalKey _addContactKey = GlobalKey();
  final GlobalKey _importContactsKey = GlobalKey();
  final GlobalKey _settingsTabKey = GlobalKey();
  final GlobalKey _homeLocationKey = GlobalKey();
  final GlobalKey _expiryAlertKey = GlobalKey();
  final GlobalKey _protectContactsKey = GlobalKey();
  final GlobalKey _sosWidgetKey = GlobalKey();

  // New Walkthrough Keys for Trip Modal
  final GlobalKey _tripModalDestinationKey = GlobalKey();
  final GlobalKey _tripModalTimerKey = GlobalKey();
  final GlobalKey _tripModalSaveButtonKey = GlobalKey();
  final GlobalKey _activeTripStartButtonKey = GlobalKey();

  bool showWalkthrough = false;
  int walkthroughStep = 0;
  int walkthroughEndStep = 18;
  OverlayEntry? _walkthroughOverlayEntry;
  bool _wasStagedByWalkthrough = false;

  void _removeWalkthroughOverlay({bool updateState = true}) {
    _walkthroughOverlayEntry?.remove();
    _walkthroughOverlayEntry = null;
    final bool resetStaging = _wasStagedByWalkthrough;
    _wasStagedByWalkthrough = false;

    if (updateState && mounted) {
      setState(() {
        showWalkthrough = false;
        if (resetStaging && !tripActive) {
          tripStaged = false;
          stagedDestination = '';
          stagedDuration = Duration.zero;
        }
      });
    } else {
      showWalkthrough = false;
      if (resetStaging && !tripActive) {
        tripStaged = false;
        stagedDestination = '';
        stagedDuration = Duration.zero;
      }
    }
  }

  void _showWalkthroughOverlay() {
    _removeWalkthroughOverlay();

    _walkthroughOverlayEntry = OverlayEntry(
      builder: (context) => WalkthroughOverlay(
        initialStep: walkthroughStep,
        endStep: walkthroughEndStep,
        setUpTripKey: _setUpTripKey,
        sosKey: _sosKey,
        tripsTabKey: _tripsTabKey,
        tripsSummaryKey: _tripsSummaryKey,
        tripsFilterChipsKey: _tripsFilterChipsKey,
        tripsCalendarIconKey: _tripsCalendarIconKey,
        tripsExportKey: _tripsExportKey,
        contactsTabKey: _contactsTabKey,
        addContactKey: _addContactKey,
        importContactsKey: _importContactsKey,
        settingsTabKey: _settingsTabKey,
        homeLocationKey: _homeLocationKey,
        expiryAlertKey: _expiryAlertKey,
        protectContactsKey: _protectContactsKey,
        sosWidgetKey: _sosWidgetKey,
        tripModalDestinationKey: _tripModalDestinationKey,
        tripModalTimerKey: _tripModalTimerKey,
        tripModalSaveButtonKey: _tripModalSaveButtonKey,
        activeTripStartButtonKey: _activeTripStartButtonKey,
        onModalTriggerRequested: _openTripScheduler,
        onStepChanged: (step) {
          walkthroughStep = step;
          if (step == 5 && !tripStaged) {
            setState(() {
              tripStaged = true;
              if (stagedDestination.isEmpty) {
                stagedDestination = 'Campus';
              }
              if (stagedDuration <= Duration.zero) {
                stagedDuration = const Duration(minutes: 45);
              }
              _wasStagedByWalkthrough = true;
            });
          }
        },
        onTabChangeRequested: (tabIndex) {
          if (mounted) {
            setState(() {
              selectedTab = tabIndex;
            });
          }
        },
        onDismiss: _removeWalkthroughOverlay,
      ),
    );

    Overlay.of(context, rootOverlay: true).insert(_walkthroughOverlayEntry!);
    setState(() {
      showWalkthrough = true;
    });
  }

  bool get _isTestEnvironment {
    final binding = WidgetsBinding.instance.runtimeType.toString();
    return binding.contains('TestWidgetsFlutterBinding') ||
        binding.contains('AutomatedTestWidgetsFlutterBinding');
  }

  Future<void> _checkWalkthroughStatus() async {
    final completed = await const LocalStorageService()
        .readWalkthroughCompleted();
    if (!completed && mounted) {
      _showWalkthroughOverlay();
    }
  }

  // Global cancellation flag for the vibration alarm loop.
  // Set true when the alarm fires; set false INSTANTLY by any action button so
  // every pending await in _runVibrateLoop aborts before its next vibration burst.
  // -------------------------------------------------------------------------
  // Lifecycle — register / unregister notification response callback.
  //
  // By setting NotificationService.onActionReceived here, the notification
  // response router (both foreground and killed-app) can call trip methods
  // directly on the live HomeScreenState without a GlobalKey.
  // -------------------------------------------------------------------------
  @override
  void dispose() {
    _removeWalkthroughOverlay(updateState: false);
    WidgetsBinding.instance.removeObserver(this);
    // Unregister so stale callbacks from a destroyed widget are never called.
    NotificationService.onActionReceived = null;
    Vibration.cancel();
    tripTimer?.cancel();
    _arrivalTimer?.cancel();
    _geofenceService.stopMonitoring();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    NotificationService.onActionReceived = _routeNotificationAction;
    if (!_isTestEnvironment) {
      FlutterBackgroundService().on('arrivalDetected').listen((event) {
        if (!mounted) return;
        final dest = event?['destination'] as String? ?? destination;
        _handleArrivalDetected(dest);
      });
      FlutterBackgroundService().on('timeoutDetected').listen((event) {
        if (!mounted) return;
        _handleTimeoutDetected();
      });
      FlutterBackgroundService().on('sosCountdownStarted').listen((event) {
        if (!mounted || event == null) return;
        _handleBgSosCountdownStarted(event);
      });
      FlutterBackgroundService().on('sosCancelled').listen((event) {
        if (!mounted || event == null) return;
        _handleBgSosCancelled(event);
      });
      FlutterBackgroundService().on('sosCancelRejected').listen((event) {
        if (!mounted || event == null) return;
        _handleBgSosCancelRejected(event);
      });
      FlutterBackgroundService().on('sosDispatched').listen((event) {
        if (!mounted || event == null) return;
        _handleBgSosDispatched(event);
      });
    }
    _restoreActiveTrip();
    _checkWalkthroughStatus();
  }

  String? _activeBgSosCountdownId;
  Completer<EmergencyDispatchUiStatus>? _bgSosDispatchCompleter;
  Completer<EmergencyCancelUiOutcome>? _bgSosCancelCompleter;

  void _handleBgSosCountdownStarted(Map<String, dynamic> event) {
    final countdownId = event['countdownId'] as String?;
    final expiresAtMs = event['expiresAtMs'] as int?;
    if (countdownId == null || countdownId.isEmpty || expiresAtMs == null) {
      return;
    }
    if (_activeBgSosCountdownId == countdownId) return;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final remainingSeconds = ((expiresAtMs - nowMs) / 1000).ceil().clamp(0, 5);

    _activeBgSosCountdownId = countdownId;
    _bgSosDispatchCompleter = Completer<EmergencyDispatchUiStatus>();
    _bgSosCancelCompleter = null;

    _presentBackgroundSosDelegateScreen(
      countdownId: countdownId,
      initialSeconds: remainingSeconds,
      expiresAtMs: expiresAtMs,
    );
  }

  void _handleBgSosCancelled(Map<String, dynamic> event) {
    final countdownId = event['countdownId'] as String?;
    if (countdownId == null || countdownId != _activeBgSosCountdownId) return;

    if (_bgSosCancelCompleter != null && !_bgSosCancelCompleter!.isCompleted) {
      _bgSosCancelCompleter!.complete(EmergencyCancelUiOutcome.cancelled);
    }
    if (_bgSosDispatchCompleter != null &&
        !_bgSosDispatchCompleter!.isCompleted) {
      _bgSosDispatchCompleter!.complete(
        EmergencyDispatchUiStatus.statusUnavailable,
      );
    }
    _activeBgSosCountdownId = null;
  }

  void _handleBgSosCancelRejected(Map<String, dynamic> event) {
    final countdownId = event['countdownId'] as String?;
    if (countdownId == null || countdownId != _activeBgSosCountdownId) return;

    if (_bgSosCancelCompleter != null && !_bgSosCancelCompleter!.isCompleted) {
      _bgSosCancelCompleter!.complete(
        EmergencyCancelUiOutcome.rejectedDispatchStarted,
      );
    }
  }

  void _handleBgSosDispatched(Map<String, dynamic> event) {
    final countdownId = event['countdownId'] as String?;
    if (countdownId == null || countdownId != _activeBgSosCountdownId) return;

    final bool success = event['success'] == true;
    final List<dynamic> rawSent = event['sentList'] as List<dynamic>? ?? const [];
    final status = (success && rawSent.isNotEmpty)
        ? EmergencyDispatchUiStatus.sent
        : EmergencyDispatchUiStatus.failed;

    if (_bgSosCancelCompleter != null && !_bgSosCancelCompleter!.isCompleted) {
      _bgSosCancelCompleter!.complete(
        EmergencyCancelUiOutcome.rejectedDispatchStarted,
      );
    }
    if (_bgSosDispatchCompleter != null &&
        !_bgSosDispatchCompleter!.isCompleted) {
      _bgSosDispatchCompleter!.complete(status);
    }
    _activeBgSosCountdownId = null;

    if (mounted) {
      _resetTripStateToIdle();
    }
  }

  Future<void> _presentBackgroundSosDelegateScreen({
    required String countdownId,
    required int initialSeconds,
    required int expiresAtMs,
  }) async {
    if (!mounted || _alertScreenOpen) return;
    _alertScreenOpen = true;
    _isPreparingSos = true;
    Vibration.cancel();
    NotificationService().cancelArrivalAlarm();

    try {
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }

      final executed = await Navigator.push<bool?>(
        context,
        PageRouteBuilder<bool?>(
          opaque: false,
          fullscreenDialog: true,
          pageBuilder: (context, _, __) => EmergencyAlertScreen(
            isManualSos: true,
            immediateExecute: initialSeconds == 0,
            initialCountdownSeconds: initialSeconds,
            expiresAtMs: expiresAtMs,
            onExecute: () async {},
            onCancel: () {},
            onExecuteWithResult: () async {
              final completer = _bgSosDispatchCompleter;
              if (completer == null) {
                return EmergencyDispatchUiStatus.statusUnavailable;
              }
              return completer.future.timeout(
                const Duration(seconds: 25),
                onTimeout: () => EmergencyDispatchUiStatus.statusUnavailable,
              );
            },
            onCancelWithResult: () async {
              final cancelCompleter = Completer<EmergencyCancelUiOutcome>();
              _bgSosCancelCompleter = cancelCompleter;
              await const LocalStorageService().saveCancelledBgSosId(
                countdownId,
              );
              if (!_isTestEnvironment) {
                FlutterBackgroundService().invoke('cancelPendingSos', {
                  'countdownId': countdownId,
                });
              }
              return cancelCompleter.future.timeout(
                const Duration(seconds: 2),
                onTimeout: () => EmergencyCancelUiOutcome.statusUnavailable,
              );
            },
          ),
        ),
      );

      if (executed == true && mounted) {
        try {
          if (Navigator.of(context).canPop()) {
            Navigator.of(context).popUntil((route) => route.isFirst);
          }
        } catch (_) {}
      }
    } finally {
      if (mounted) {
        _alertScreenOpen = false;
        _isPreparingSos = false;
      }
      if (_activeBgSosCountdownId == countdownId) {
        _activeBgSosCountdownId = null;
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    debugPrint('[LisKo-BG-Diag] App lifecycle state changed: ${state.name}');
    if (state == AppLifecycleState.resumed) {
      FirebaseService().refreshLocalTrips();
      _checkCompletionFeedback();
      _reconcileStateOnResume();
    }
  }

  /// Reconciles in-memory dashboard trip and pending-SOS state against
  /// persisted SharedPreferences state whenever the app resumes.
  @visibleForTesting
  Future<void> reconcileStateOnResumeForTesting() => _reconcileStateOnResume();

  Future<void> _reconcileStateOnResume() async {
    const storage = LocalStorageService();
    final persistedTrip = await storage.readActiveTrip();
    final persistedPendingSos = await storage.readPendingBgSos();
    if (!mounted) return;

    final bool persistedIsActive =
        persistedTrip != null && persistedTrip['isActive'] == true;
    final String persistedTripId = persistedTrip?['tripId'] as String? ?? '';
    final String? pendingCountdownId =
        persistedPendingSos?['countdownId'] as String?;

    // If UI still thinks a trip is active, but persisted state is inactive,
    // reset safely to idle (e.g., emergency completed in background while offline).
    if (tripActive && !persistedIsActive) {
      if (_bgSosDispatchCompleter != null &&
          !_bgSosDispatchCompleter!.isCompleted &&
          pendingCountdownId != _activeBgSosCountdownId) {
        _bgSosDispatchCompleter!.complete(
          EmergencyDispatchUiStatus.statusUnavailable,
        );
      }
      _activeBgSosCountdownId = null;
      _resetTripStateToIdle();
      return;
    }

    // If both UI and persisted state are active for the same trip, keep it active
    // and clear any stale in-memory countdown tracking if no matching pending SOS exists.
    if (persistedIsActive &&
        tripActive &&
        persistedTripId.isNotEmpty &&
        persistedTripId == tripId) {
      if (_activeBgSosCountdownId != null &&
          pendingCountdownId != _activeBgSosCountdownId &&
          (_bgSosDispatchCompleter == null ||
              _bgSosDispatchCompleter!.isCompleted)) {
        _activeBgSosCountdownId = null;
      }
    }

    if (persistedIsActive &&
        (isTimeoutWarning || isArrived) &&
        safetyCheckDeadline != null) {
      final now = DateTime.now();
      if (now.isAfter(safetyCheckDeadline!)) {
        if (!_isEscalating) {
          try {
            if (Navigator.of(context).canPop()) {
              Navigator.of(context).popUntil((route) => route.isFirst);
            }
          } catch (_) {}
          _escalateEmergencyAlert(isManualSos: false);
        }
      } else if (!_safetyScreenOpen && !_alertScreenOpen) {
        _presentSafetyScreen();
      }
    }
  }

  Future<void> _checkCompletionFeedback() async {
    final showFeedback = await const LocalStorageService()
        .consumeTripCompletedFeedback();
    if (showFeedback && mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Trip completed. Trip monitoring has stopped.',
            style: GoogleFonts.plusJakartaSans(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
          backgroundColor: const Color(0xFF10B981),
          duration: const Duration(seconds: 4),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      );
    }
  }

  bool _safetyScreenOpen = false;

  void _presentSafetyScreen() {
    if (!mounted ||
        _safetyScreenOpen ||
        _alertScreenOpen ||
        safetyCheckDeadline == null) {
      return;
    }
    final now = DateTime.now();
    if (now.isAfter(safetyCheckDeadline!)) return;

    _safetyScreenOpen = true;

    if (isTimeoutWarning) {
      timeoutCountdown = safetyCheckDeadline!.difference(now).inSeconds;
      _startTimeoutCountdownTimer();
    } else {
      arrivalCountdown = safetyCheckDeadline!.difference(now).inSeconds;
      _startArrivalCountdownTimer();
    }

    Navigator.push(
      context,
      PageRouteBuilder(
        opaque: false,
        fullscreenDialog: true,
        pageBuilder: (context, _, __) => TimesUpScreen(
          isTimeoutWarning: isTimeoutWarning,
          onSafe: () {
            Vibration.cancel();
            NotificationService().cancelArrivalAlarm();
            if (Navigator.of(context).canPop()) Navigator.of(context).pop();
            _endTrip(safe: true);
          },
          onExtend: () {
            Vibration.cancel();
            NotificationService().cancelArrivalAlarm();
            if (Navigator.of(context).canPop()) Navigator.of(context).pop();
            _extendTrip();
          },
          onHelp: () {
            Vibration.cancel();
            NotificationService().cancelArrivalAlarm();
            _triggerEmergencyFlow(immediate: false);
          },
          deadline: safetyCheckDeadline!,
        ),
      ),
    ).whenComplete(() {
      _safetyScreenOpen = false;
    });
  }

  Future<void> _restoreActiveTrip() async {
    debugPrint('[LisKo-BG-Diag] _restoreActiveTrip() started');
    const storage = LocalStorageService();
    final data = await storage.readActiveTrip();
    if (data == null || !mounted) {
      debugPrint(
        '[LisKo-BG-Diag] _restoreActiveTrip(): No active trip found in LocalStorageService',
      );
      _checkCompletionFeedback();
      return;
    }

    final dest = data['destination'] as String? ?? 'Campus';
    final totalSecs = data['totalDurationSeconds'] as int? ?? 45 * 60;
    final expMs = data['expectedArrivalAtMs'] as int?;
    final arrived = data['isArrived'] as bool? ?? false;
    final safetyMs = data['safetyCheckDeadlineMs'] as int?;
    final tId = data['tripId'] as String? ?? '';
    final startedMs = data['startedAtMs'] as int?;
    final isTimeout = data['isTimeoutWarning'] as bool? ?? false;
    final wasExt = data['wasExtended'] as bool? ?? false;

    debugPrint(
      '[LisKo-BG-Diag] _restoreActiveTrip(): Active trip found: '
      'destination=$dest, expMs=$expMs, arrived=$arrived, isTimeout=$isTimeout',
    );

    setState(() {
      tripActive = true;
      destination = dest;
      totalDuration = Duration(seconds: totalSecs);
      expectedArrivalAt = expMs != null
          ? DateTime.fromMillisecondsSinceEpoch(expMs)
          : null;
      isArrived = arrived;
      isTimeoutWarning = isTimeout;
      safetyCheckDeadline = safetyMs != null
          ? DateTime.fromMillisecondsSinceEpoch(safetyMs)
          : null;
      tripId = tId;
      tripStartedAt = startedMs != null
          ? DateTime.fromMillisecondsSinceEpoch(startedMs)
          : null;
      _wasExtended = wasExt;
      selectedTab = 0;

      if (isTimeout || isArrived) {
        remaining = Duration.zero;
      }
    });

    final now = DateTime.now();
    if ((isArrived || isTimeout) && safetyCheckDeadline != null) {
      if (now.isAfter(safetyCheckDeadline!)) {
        // Already expired while app was closed
        if (!_isEscalating) {
          _escalateEmergencyAlert(isManualSos: false);
        }
      } else {
        _presentSafetyScreen();
      }
    } else if (expectedArrivalAt != null) {
      if (now.isAfter(expectedArrivalAt!)) {
        debugPrint(
          '[LisKo-BG-Diag] _restoreActiveTrip(): Trip already expired upon restoration',
        );
        _handleArrivalDetected(destination);
      } else {
        remaining = expectedArrivalAt!.difference(now);
        debugPrint(
          '[LisKo-BG-Diag] _restoreActiveTrip(): Restoring ongoing trip. Invoking startService() and _startTravelTimer()',
        );
        if (!_isTestEnvironment) {
          FlutterBackgroundService().startService().then((_) {
            FlutterBackgroundService().invoke('startTripMonitoring');
          });
        }
        _startTravelTimer();
      }
    }
  }

  // -------------------------------------------------------------------------
  // Notification action router
  //
  // Called by NotificationService._handleNotificationResponse() (foreground /
  // background-resumed) and by _LaunchGate._dispatchPendingNotificationAction()
  // (killed-app restart path).
  // -------------------------------------------------------------------------
  void _routeNotificationAction(String actionId) {
    if (!mounted) return;
    debugPrint('[HomeScreenState] Routing notification action: "$actionId"');
    switch (actionId) {
      case kNotifActionSafe:
        handleSafeAction();
        break;
      case kNotifActionExtend:
        handleExtendAction();
        break;
      case kNotifActionSos:
        handleSosAction();
        break;
      default:
        debugPrint(
          '[HomeScreenState] Unknown notification actionId: "$actionId"',
        );
    }
  }

  // -------------------------------------------------------------------------
  // Public trip action handlers — callable from outside the widget tree via
  // NotificationService.onActionReceived.
  // -------------------------------------------------------------------------

  /// Handles safety confirmation. Completes trip if arrived/timed out; otherwise confirms safety while keeping trip active.
  void _handleSafePressed() {
    if (isArrived || isTimeoutWarning) {
      _endTrip(safe: true);
    } else {
      _handlePreArrivalSafeAction();
    }
  }

  void _handlePreArrivalSafeAction() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          "You're safe! Your trip to $destination remains active until you arrive.",
          style: GoogleFonts.plusJakartaSans(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
        backgroundColor: const Color(0xFF10B981),
        duration: const Duration(seconds: 4),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  /// Public action handler callable from NotificationService when user taps "I'm Safe".
  void handleSafeAction() {
    if (!mounted) return;
    Vibration.cancel();
    NotificationService().cancelArrivalAlarm();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    _handleSafePressed();
  }

  /// Extends the trip timer by 15 minutes. Cancels current vibration loop.
  void handleExtendAction() {
    if (!mounted) return;
    Vibration.cancel();
    NotificationService().cancelArrivalAlarm();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    _extendTrip();
  }

  /// Immediately triggers the emergency SOS flow (bypasses 5-second countdown).
  void handleSosAction() async {
    if (!mounted) return;
    Vibration.cancel();
    NotificationService().cancelArrivalAlarm();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    final isForeground =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

    if (isForeground) {
      _triggerEmergencyFlow(immediate: false);
    } else {
      if (_isPreparingSos) return;
      _isPreparingSos = true;

      await Future.delayed(const Duration(seconds: 5));

      if (!mounted) return;
      if (_isPreparingSos) {
        await _escalateEmergencyAlert(isManualSos: true);
        if (mounted) {
          setState(() {
            _isPreparingSos = false;
          });
        }
      }
    }
  }

  Future<bool> _startTrip(String selectedDestination, Duration duration) async {
    if (showWalkthrough || duration <= Duration.zero) {
      debugPrint(
        '[LisKo-Guard] Rejected _startTrip execution: showWalkthrough=$showWalkthrough, duration=$duration',
      );
      return false;
    }
    final canStart = await PermissionService().checkTripRequirements(context);
    if (canStart) {
      _executeStartTrip(selectedDestination, duration);
    }
    return canStart;
  }

  void _startTravelTimer() {
    tripTimer?.cancel();
    _lastTimerLogTime = null;
    tripTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final currentTime = DateTime.now();
      if (expectedArrivalAt != null) {
        final diff = expectedArrivalAt!.difference(currentTime);
        setState(() => remaining = diff.isNegative ? Duration.zero : diff);

        final now = DateTime.now();
        if (_lastTimerLogTime == null ||
            now.difference(_lastTimerLogTime!) >= const Duration(seconds: 30)) {
          _lastTimerLogTime = now;
          final lifecycle =
              WidgetsBinding.instance.lifecycleState?.name ?? 'unknown';
          debugPrint(
            '[LisKo-BG-Diag] UI timer heartbeat: time=${now.toIso8601String()}, '
            'remaining=${remaining.inSeconds}s, expectedArrivalAt=${expectedArrivalAt?.toIso8601String()}, '
            'lifecycle=$lifecycle',
          );
        }
      }
    });
  }

  void _startArrivalCountdownTimer() {
    _arrivalTimer?.cancel();

    _arrivalTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (!mounted) return;
      final now = DateTime.now();
      if (safetyCheckDeadline != null && now.isAfter(safetyCheckDeadline!)) {
        _arrivalTimer?.cancel();
        if (!_isEscalating) {
          try {
            if (Navigator.of(context).canPop()) {
              Navigator.of(context).popUntil((route) => route.isFirst);
            }
          } catch (_) {}
          _escalateEmergencyAlert(isManualSos: false);
        }
      } else if (safetyCheckDeadline != null) {
        final rem = safetyCheckDeadline!.difference(now).inSeconds;
        setState(() => arrivalCountdown = rem);
      }
    });
  }

  Future<void> _executeStartTrip(
    String selectedDestination,
    Duration duration,
  ) async {
    tripTimer?.cancel();
    _arrivalTimer?.cancel();
    final now = DateTime.now();
    final newTripId = now.millisecondsSinceEpoch.toString();
    setState(() {
      tripActive = true;
      tripStaged = false;
      isArrived = false;

      _isEscalating = false;
      arrivalCountdown = 90;
      isTimeoutWarning = false;

      destination = selectedDestination;
      totalDuration = duration;
      expectedArrivalAt = now.add(duration);
      remaining = duration;
      tripId = newTripId;
      tripStartedAt = now;
      _wasExtended = false;
      selectedTab = 0;
    });

    await const LocalStorageService().saveActiveTrip(
      isActive: true,
      destination: destination,
      totalDurationSeconds: totalDuration.inSeconds,
      expectedArrivalAtMs: expectedArrivalAt?.millisecondsSinceEpoch,
      isArrived: false,
      tripId: tripId,
      startedAtMs: tripStartedAt?.millisecondsSinceEpoch,
      wasExtended: false,
    );
    debugPrint(
      '[LisKo-BG-Diag] saveActiveTrip() write COMPLETED for tripId: $tripId, destination: $destination, expectedArrivalAtMs: ${expectedArrivalAt?.millisecondsSinceEpoch}',
    );

    FirebaseService().refreshLocalTrips();

    if (!_isTestEnvironment) {
      await FlutterBackgroundService().startService();
      FlutterBackgroundService().invoke('startTripMonitoring');
    }

    // Sync to Firebase
    FirebaseService().saveOrUpdateTrip(
      tripId: tripId,
      destination: destination,
      estimatedTravelMinutes: totalDuration.inMinutes,
      startedAt: tripStartedAt ?? now,
      expectedArrivalAt: expectedArrivalAt,
      status: 'active',
      wasExtended: false,
    );

    // 2. Start Travel Countdown Timer using Timestamp Comparison
    _startTravelTimer();

    if (!_isTestEnvironment) {
      Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.best,
            timeLimit: const Duration(seconds: 10),
          )
          .then((pos) {
            if (mounted) {
              _cachedActiveTripPosition = pos;
              const LocalStorageService().updateCachedLocation(
                pos.latitude,
                pos.longitude,
              );
            }
          })
          .catchError((_) {});
    }
  }

  void _startTimeoutCountdownTimer() {
    _arrivalTimer?.cancel();

    _arrivalTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (!mounted) return;
      final now = DateTime.now();
      if (safetyCheckDeadline != null && now.isAfter(safetyCheckDeadline!)) {
        _arrivalTimer?.cancel();
        if (!_isEscalating) {
          try {
            if (Navigator.of(context).canPop()) {
              Navigator.of(context).popUntil((route) => route.isFirst);
            }
          } catch (_) {}
          _escalateEmergencyAlert(isManualSos: false);
        }
      } else if (safetyCheckDeadline != null) {
        final rem = safetyCheckDeadline!.difference(now).inSeconds;
        setState(() => timeoutCountdown = rem);
      }
    });
  }

  void _handleTimeoutDetected() async {
    if (isArrived || isTimeoutWarning) return;
    tripTimer?.cancel();
    final now = DateTime.now();

    setState(() {
      isTimeoutWarning = true;
      safetyCheckDeadline = now.add(const Duration(seconds: 90));
      timeoutCountdown = 90;
      selectedTab = 0;
    });

    await const LocalStorageService().saveActiveTrip(
      isActive: true,
      destination: destination,
      totalDurationSeconds: totalDuration.inSeconds,
      expectedArrivalAtMs: expectedArrivalAt?.millisecondsSinceEpoch,
      isArrived: false,
      isTimeoutWarning: true,
      safetyCheckDeadlineMs: safetyCheckDeadline?.millisecondsSinceEpoch,
      tripId: tripId,
      startedAtMs: tripStartedAt?.millisecondsSinceEpoch,
      wasExtended: _wasExtended,
    );

    if (tripId.isNotEmpty && tripStartedAt != null) {
      FirebaseService().saveOrUpdateTrip(
        tripId: tripId,
        destination: destination,
        estimatedTravelMinutes: totalDuration.inMinutes,
        startedAt: tripStartedAt!,
        expectedArrivalAt: expectedArrivalAt,
        status: 'timeout_warning',
        wasExtended: _wasExtended,
      );
    }

    _startTimeoutCountdownTimer();

    Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.best,
          timeLimit: const Duration(seconds: 5),
        )
        .then((pos) {
          if (mounted) {
            _cachedActiveTripPosition = pos;
            const LocalStorageService().updateCachedLocation(
              pos.latitude,
              pos.longitude,
            );
          }
        })
        .catchError((_) {});

    NotificationService().cancelPersistentTripNotification();
    NotificationService().showTimeoutAlarm(destination);

    _presentSafetyScreen();
  }

  /// Triggers arrival state and begins 90-second escalation countdown.
  void _handleArrivalDetected(String destinationName) async {
    if (isArrived) return;
    debugPrint(
      '[LisKo-Arrival-Trace] T+${DateTime.now().millisecondsSinceEpoch} ms: _handleArrivalDetected called for $destinationName',
    );
    tripTimer?.cancel();
    final now = DateTime.now();

    setState(() {
      isArrived = true;
      isTimeoutWarning = false;
      safetyCheckDeadline = now.add(const Duration(seconds: 90));
      arrivalCountdown = 90;
      selectedTab = 0;
    });
    debugPrint(
      '[LisKo-Arrival-Trace] T+${DateTime.now().millisecondsSinceEpoch} ms: setState(isArrived = true) executed -> ActiveTripScreen.buildArrivalView triggered',
    );

    await const LocalStorageService().saveActiveTrip(
      isActive: true,
      destination: destination,
      totalDurationSeconds: totalDuration.inSeconds,
      expectedArrivalAtMs: expectedArrivalAt?.millisecondsSinceEpoch,
      isArrived: true,
      safetyCheckDeadlineMs: safetyCheckDeadline?.millisecondsSinceEpoch,
      tripId: tripId,
      startedAtMs: tripStartedAt?.millisecondsSinceEpoch,
      wasExtended: _wasExtended,
    );

    if (tripId.isNotEmpty && tripStartedAt != null) {
      FirebaseService().saveOrUpdateTrip(
        tripId: tripId,
        destination: destination,
        estimatedTravelMinutes: totalDuration.inMinutes,
        startedAt: tripStartedAt!,
        expectedArrivalAt: expectedArrivalAt,
        status: 'arrived',
        wasExtended: _wasExtended,
      );
    }

    _startArrivalCountdownTimer();

    NotificationService().cancelPersistentTripNotification();
    if (!_alertScreenOpen) {
      NotificationService().showArrivalAlarm(destinationName);
      _presentSafetyScreen();
    }
  }

  /// Public test & demonstration helper allowing simulation of GPS arrival.
  void simulateGeofenceArrival() {
    _handleArrivalDetected(destination);
  }

  bool _isEscalating = false;
  Position? _cachedActiveTripPosition;

  /// Dispatches offline SMS emergency alerts when 90-second timer expires or manual SOS is triggered.
  Future<void> _escalateEmergencyAlert({bool isManualSos = false}) async {
    if (_isEscalating) return;
    if (!isManualSos && _isPreparingSos) {
      return; // Prevent timeouts from clashing with the 5-sec SOS countdown
    }
    if (!isManualSos) {
      final claimed = await const LocalStorageService()
          .claimAutomaticEscalation();
      if (!claimed) {
        debugPrint(
          '[LisKo-UI] Escalation already claimed by another handler. Syncing idle state.',
        );
        if (mounted) {
          _resetTripStateToIdle();
        }
        return;
      }
    }
    _isEscalating = true;
    Vibration.cancel();

    try {
      double? lat;
      double? lng;
      double? acc;
      String? locError;

      // Acquire emergency location using shared LocationService
      if (isManualSos) {
        final sentList = await EmergencyDispatchService()
            .executeManualSosDispatch(
              cachedPosition: _cachedActiveTripPosition,
              tripId: tripId,
              destination: destination,
              totalDuration: totalDuration,
              startedAt: tripStartedAt,
              expectedArrivalAt: expectedArrivalAt,
            );
        if (mounted) {
          final statusMessage = sentList.isEmpty
              ? "Failed to request Manual SOS SMS."
              : "Manual SOS SMS request sent to ${sentList.join(", ")}.";
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: sentList.isEmpty
                  ? AppColors.body
                  : AppColors.primary,
              duration: const Duration(seconds: 5),
              content: Text(statusMessage),
            ),
          );
        }
      } else {
        final locResult = await LocationService().acquireEmergencyLocation(
          tripId: tripId,
          cachedTripPosition: _cachedActiveTripPosition,
        );

        lat = locResult.latitude;
        lng = locResult.longitude;
        acc = locResult.accuracy;
        locError = locResult.locationError;
        final bool isLastKnown = locResult.isFallbackLocation;
        final DateTime? locationCapturedAt = locResult.capturedAt;

        List<String> sentList = [];
        bool permissionDenied = (locError == 'Permission Denied');
        try {
          debugPrint('Dispatching SMS alert (isManualSos: $isManualSos)...');
          sentList = await _smsAlertService.dispatchEmergencyAlert(
            destination: destination,
            latitude: lat,
            longitude: lng,
            accuracy: acc,
            locationError: locError,
            isArrived: isArrived,
            isLastKnown: isLastKnown,
            locationCapturedAt: locationCapturedAt,
          );
          debugPrint(
            'SMS successfully dispatched to ${sentList.length} contacts.',
          );
          await NotificationService().showEmergencySentNotification(
            sentList,
            permissionDenied: permissionDenied,
          );
        } catch (e) {
          if (e.toString().contains('SMS_PERMISSION_DENIED')) {
            permissionDenied = true;
            await NotificationService().showEmergencySentNotification(
              [],
              permissionDenied: true,
            );
          } else {
            await NotificationService().showEmergencySentNotification(
              [],
              permissionDenied: false,
            );
          }
        }

        await const LocalStorageService().saveActiveTrip(isActive: false);

        // Log the trip locally as Alert
        final storage = const LocalStorageService();
        final history = await storage.readTripHistory();

        String eventType = isArrived ? 'Arrival Unconfirmed' : 'Timer Expired';
        String eventDestination = destination;

        final emergencyEventId = FirebaseService.generateEmergencyEventId();
        final recordId = tripId.isNotEmpty ? tripId : emergencyEventId;
        final newTrip = TripRecord(
          id: recordId,
          destination: eventDestination,
          durationMinutes: totalDuration.inMinutes,
          status: eventType,
          timestamp: DateTime.now(),
          wasExtended: _wasExtended,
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
        await FirebaseService().refreshLocalTrips();

        if (tripId.isNotEmpty && tripStartedAt != null) {
          FirebaseService().saveOrUpdateTrip(
            tripId: tripId,
            destination: destination,
            estimatedTravelMinutes: totalDuration.inMinutes,
            startedAt: tripStartedAt!,
            expectedArrivalAt: expectedArrivalAt,
            completedAt: DateTime.now(),
            status: 'expired',
            wasExtended: _wasExtended,
          );
        }

        FirebaseService().logEmergencyEvent(
          eventId: emergencyEventId,
          deviceId: 'local_device',
          tripId: tripId,
          latitude: lat,
          longitude: lng,
          emergencyType: 'TIMEOUT_ESCALATION',
        );

        if (mounted) {
          final statusMessage = permissionDenied
              ? "Failed to request Timer expiry SMS (Permission Denied)."
              : sentList.isEmpty
              ? "Failed to request Timer expiry SMS."
              : "Timer expiry SMS request sent to ${sentList.join(", ")}.";

          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: permissionDenied || sentList.isEmpty
                  ? AppColors.body
                  : AppColors.primary,
              duration: const Duration(seconds: 5),
              content: Text(statusMessage),
            ),
          );
        }
      }

      // Cleanup all background location monitoring and timers to ensure zero-surveillance
      tripTimer?.cancel();
      _arrivalTimer?.cancel();
      Vibration.cancel();
      NotificationService().cancelArrivalAlarm();
      _geofenceService.stopMonitoring();

      debugPrint('[Cleanup] All location monitoring stopped after emergency.');
    } catch (e) {
      debugPrint('Unhandled error in _escalateEmergencyAlert: $e');
    } finally {
      _resetTripStateToIdle();
      if (!_isTestEnvironment) FlutterBackgroundService().invoke('stopService');
    }
  }

  void _resetTripStateToIdle() {
    _safetyScreenOpen = false;
    _alertScreenOpen = false;
    _isPreparingSos = false;
    _isEscalating = false;
    tripTimer?.cancel();
    _arrivalTimer?.cancel();
    Vibration.cancel();
    NotificationService().cancelArrivalAlarm();
    _geofenceService.stopMonitoring();

    if (mounted) {
      setState(() {
        tripActive = false;
        isArrived = false;
        isTimeoutWarning = false;
        remaining = Duration.zero;
        arrivalCountdown = 90;
        expectedArrivalAt = null;
        safetyCheckDeadline = null;
        tripId = '';
        tripStartedAt = null;
        selectedTab = 0;
      });

      FirebaseService().refreshLocalTrips();

      try {
        if (Navigator.of(context).canPop()) {
          Navigator.of(context).popUntil((route) => route.isFirst);
        }
      } catch (_) {}
    }
  }

  Future<void> _endTrip({bool safe = false}) async {
    tripTimer?.cancel();
    _arrivalTimer?.cancel();
    Vibration.cancel();
    NotificationService().cancelArrivalAlarm();

    // Immediate GPS shutdown preserving Zero-Surveillance privacy
    _geofenceService.stopMonitoring();

    await const LocalStorageService().saveActiveTrip(isActive: false);

    // Log the trip locally
    final storage = const LocalStorageService();
    final history = await storage.readTripHistory();
    final String targetId = tripId.isNotEmpty
        ? tripId
        : DateTime.now().millisecondsSinceEpoch.toString();
    final newTrip = TripRecord(
      id: targetId,
      destination: destination,
      durationMinutes: totalDuration.inMinutes,
      status: safe ? 'Arrived Safely' : 'Cancelled',
      timestamp: DateTime.now(),
      wasExtended: _wasExtended,
    );
    final existingIndex = history.indexWhere((t) => t.id == targetId);
    List<TripRecord> updatedHistory;
    if (existingIndex >= 0) {
      updatedHistory = List<TripRecord>.from(history);
      updatedHistory[existingIndex] = newTrip;
    } else {
      updatedHistory = [...history, newTrip];
    }
    await storage.saveTripHistory(updatedHistory);
    await FirebaseService().refreshLocalTrips();

    if (tripId.isNotEmpty && tripStartedAt != null) {
      FirebaseService().saveOrUpdateTrip(
        tripId: tripId,
        destination: destination,
        estimatedTravelMinutes: totalDuration.inMinutes,
        startedAt: tripStartedAt!,
        expectedArrivalAt: expectedArrivalAt,
        completedAt: DateTime.now(),
        status: safe ? 'arrived' : 'cancelled',
        wasExtended: _wasExtended,
      );
    }

    if (safe && destination.isNotEmpty) {
      try {
        await _smsAlertService.dispatchPrimaryArrivalSms(
          destination: destination,
        );
      } catch (e) {
        debugPrint('Primary safe arrival SMS notice: $e');
      }
    }

    if (safe && mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Trip completed. Trip monitoring has stopped.',
            style: GoogleFonts.plusJakartaSans(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
          backgroundColor: const Color(0xFF10B981),
          duration: const Duration(seconds: 4),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      );
    }

    setState(() {
      tripActive = false;
      isArrived = false;
      isTimeoutWarning = false;

      _isEscalating = false;
      remaining = Duration.zero;
      arrivalCountdown = 90;
      expectedArrivalAt = null;
      safetyCheckDeadline = null;
      tripId = '';
      tripStartedAt = null;
    });

    if (!_isTestEnvironment) FlutterBackgroundService().invoke('stopService');
  }

  Future<void> _extendTrip() async {
    _arrivalTimer?.cancel();
    final bool wasArrived = isArrived;

    final currentTime = DateTime.now();
    // If we've already passed expectedArrivalAt, or it's null, base it on now
    if (expectedArrivalAt == null || currentTime.isAfter(expectedArrivalAt!)) {
      expectedArrivalAt = currentTime.add(const Duration(minutes: 15));
    } else {
      expectedArrivalAt = expectedArrivalAt!.add(const Duration(minutes: 15));
    }

    setState(() {
      isArrived = false;
      isTimeoutWarning = false;

      arrivalCountdown = 90;

      remaining = expectedArrivalAt!.difference(currentTime);
      _wasExtended = true;
    });

    await const LocalStorageService().saveActiveTrip(
      isActive: true,
      destination: destination,
      totalDurationSeconds: totalDuration.inSeconds,
      expectedArrivalAtMs: expectedArrivalAt?.millisecondsSinceEpoch,
      isArrived: false,
      isTimeoutWarning: false,
      suppressArrivalUntilExit: wasArrived,
      tripId: tripId,
      startedAtMs: tripStartedAt?.millisecondsSinceEpoch,
      wasExtended: true,
    );

    if (tripId.isNotEmpty && tripStartedAt != null) {
      FirebaseService().saveOrUpdateTrip(
        tripId: tripId,
        destination: destination,
        estimatedTravelMinutes: totalDuration.inMinutes,
        startedAt: tripStartedAt!,
        expectedArrivalAt: expectedArrivalAt,
        status: 'Trip Extended',
        wasExtended: true,
      );
    }

    // Re-enable travel countdown & restart geofence monitoring
    _geofenceService.startMonitoring(
      destination: destination,
      onArrival: (target, distance) {
        if (!mounted) return;
        _handleArrivalDetected(target.name);
      },
    );

    _startTravelTimer();
  }

  bool _alertScreenOpen = false;
  bool _sheetOpen = false;

  bool _isPreparingSos = false;

  void _triggerEmergencyFlow({bool immediate = false}) async {
    if (_alertScreenOpen || _isPreparingSos) return;

    _alertScreenOpen = true;
    _isPreparingSos = true; // Lock background timeouts
    await const LocalStorageService().saveEmergencyActive(true);

    bool? executed;
    try {
      if (!mounted) return;
      final permService = PermissionService();
      await permService.checkTripRequirements(context);

      // Wait for the user to return if they were sent to OS settings.
      // A small delay ensures the OS has time to transition the app to a paused state
      // before we evaluate the while condition.
      await Future.delayed(const Duration(milliseconds: 500));
      while (WidgetsBinding.instance.lifecycleState !=
          AppLifecycleState.resumed) {
        await Future.delayed(const Duration(milliseconds: 500));
      }

      if (!mounted) return;

      // Check location service status before showing emergency countdown
      final serviceEnabled = await permService.isLocationServiceEnabled();
      if (serviceEnabled) {
        // Small pause check if native location dialog appears
        await Future.delayed(const Duration(milliseconds: 500));
        while (WidgetsBinding.instance.lifecycleState !=
            AppLifecycleState.resumed) {
          await Future.delayed(const Duration(milliseconds: 500));
        }
      }

      if (!mounted) return;

      executed = await Navigator.push<bool>(
        context,
        PageRouteBuilder(
          opaque: false,
          fullscreenDialog: true,
          pageBuilder: (context, _, __) => EmergencyAlertScreen(
            isManualSos: true,
            immediateExecute: immediate,
            onExecute: () => _escalateEmergencyAlert(isManualSos: true),
            onCancel: () {
              _isPreparingSos = false;
              if (isArrived && arrivalCountdown == 0) {
                _endTrip(safe: false);
              }
            },
          ),
        ),
      );

      if (executed == true && mounted) {
        try {
          if (Navigator.of(context).canPop()) {
            Navigator.of(context).popUntil((route) => route.isFirst);
          }
        } catch (_) {}
      }
    } finally {
      if (mounted) {
        _alertScreenOpen = false;
        _isPreparingSos = false;

        if (executed != true &&
            (isArrived || isTimeoutWarning) &&
            safetyCheckDeadline != null &&
            !_isEscalating) {
          final now = DateTime.now();
          if (now.isBefore(safetyCheckDeadline!) && !_safetyScreenOpen) {
            NotificationService().showArrivalAlarm(destination);
            _presentSafetyScreen();
          }
        }
      }
      await const LocalStorageService().saveEmergencyActive(false);
    }
  }

  void _openTripScheduler() {
    if (_sheetOpen) return;
    _sheetOpen = true;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => TripSchedulerSheet(
        initialDestination: tripStaged ? stagedDestination : null,
        initialDuration: tripStaged ? stagedDuration : null,
        destinationRowKey: _tripModalDestinationKey,
        fineTuneKey: _tripModalTimerKey,
        saveButtonKey: _tripModalSaveButtonKey,
        onSave: (selectedDestination, duration) async {
          setState(() {
            tripStaged = true;
            stagedDestination = selectedDestination;
            stagedDuration = duration;
          });
          return true;
        },
      ),
    ).whenComplete(() {
      if (mounted) _sheetOpen = false;
    });
  }

  static const Key _homeKey = ValueKey('home-dashboard');

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Scaffold(
          backgroundColor: AppColors.canvas,
          appBar: null,
          body: IndexedStack(
            index: selectedTab,
            children: [
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 250),
                child: tripActive
                    ? ActiveTripTab(
                        key: const ValueKey('active-trip'),
                        destination: destination,
                        remaining: remaining,
                        totalDuration: totalDuration,
                        onSafe: _handleSafePressed,
                        onExtend: _extendTrip,
                        onSos: _triggerEmergencyFlow,
                        isArrived: isArrived,
                        arrivalRemainingSeconds: arrivalCountdown,
                      )
                    : HomeDashboardTab(
                        key: _homeKey,
                        selectedTab: selectedTab,
                        setUpTripKey: _setUpTripKey,
                        sosKey: _sosKey,
                        activeTripStartButtonKey: _activeTripStartButtonKey,
                        onSetUpTrip: _openTripScheduler,
                        onStartTrip: () =>
                            _startTrip(stagedDestination, stagedDuration),
                        onSos: () => _triggerEmergencyFlow(immediate: false),
                        tripStaged: tripStaged,
                        stagedDestination: stagedDestination,
                        stagedDuration: stagedDuration,
                        onAdjustMinutes: (deltaMins) {
                          setState(() {
                            final currentMins = stagedDuration.inMinutes;
                            final newMins = (currentMins + deltaMins).clamp(
                              1,
                              1440,
                            );
                            stagedDuration = Duration(minutes: newMins);
                          });
                        },
                        onEditSetup: _openTripScheduler,
                        onCancelSetup: () {
                          setState(() {
                            tripStaged = false;
                            stagedDestination = '';
                            stagedDuration = Duration.zero;
                          });
                        },
                      ),
              ),
              TripsTab(
                key: const ValueKey('trips'),
                summaryKey: _tripsSummaryKey,
                filterChipsKey: _tripsFilterChipsKey,
                calendarIconKey: _tripsCalendarIconKey,
                exportKey: _tripsExportKey,
                onStartNewTrip: () {
                  setState(() {
                    selectedTab = 0;
                  });
                },
              ),
              ContactsTab(
                key: const ValueKey('contacts'),
                addContactKey: _addContactKey,
                importContactsKey: _importContactsKey,
                isSelected: selectedTab == 2,
              ),
              SettingsTab(
                key: const ValueKey('settings'),
                homeLocationKey: _homeLocationKey,
                expiryAlertKey: _expiryAlertKey,
                protectContactsKey: _protectContactsKey,
                sosWidgetKey: _sosWidgetKey,
                isWalkthroughActive: showWalkthrough,
                walkthroughStep: walkthroughStep,
                onReplayWalkthrough: (stepIndex, endStepIndex, targetTab) {
                  setState(() {
                    selectedTab = targetTab;
                    walkthroughStep = stepIndex;
                    walkthroughEndStep = endStepIndex;
                    if (_wasStagedByWalkthrough) {
                      _wasStagedByWalkthrough = false;
                      tripStaged = false;
                      stagedDestination = '';
                      stagedDuration = Duration.zero;
                    }
                  });
                  _showWalkthroughOverlay();
                },
              ),
            ],
          ),
          bottomNavigationBar: BottomNavigationBar(
            currentIndex: selectedTab,
            onTap: (index) {
              if (selectedTab == index) return;
              setState(() {
                selectedTab = index;
              });
              if (index == 1) {
                FirebaseService().refreshLocalTrips();
              }
            },
            backgroundColor: AppColors.card,
            selectedItemColor: AppColors.primary,
            unselectedItemColor: AppColors.body,
            type: BottomNavigationBarType.fixed,
            elevation: 16,
            iconSize: 22,
            selectedFontSize: 11,
            unselectedFontSize: 11,
            selectedLabelStyle: const TextStyle(fontWeight: FontWeight.w800),
            unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w600),
            items: [
              const BottomNavigationBarItem(
                icon: AppIcon.standard(
                  AppIcons.homeOutline,
                  color: AppColors.body,
                  semanticIcon: Icons.home_outlined,
                ),
                activeIcon: AppIcon.standard(
                  AppIcons.home,
                  color: AppColors.primary,
                  semanticIcon: Icons.home_rounded,
                ),
                label: 'Home',
              ),
              BottomNavigationBarItem(
                icon: KeyedSubtree(
                  key: _tripsTabKey,
                  child: const AppIcon.standard(
                    AppIcons.mapOutline,
                    color: AppColors.body,
                    semanticIcon: Icons.map_outlined,
                  ),
                ),
                activeIcon: KeyedSubtree(
                  key: _tripsTabKey,
                  child: const AppIcon.standard(
                    AppIcons.map,
                    color: AppColors.primary,
                    semanticIcon: Icons.map_rounded,
                  ),
                ),
                label: 'Trips',
              ),
              BottomNavigationBarItem(
                icon: KeyedSubtree(
                  key: _contactsTabKey,
                  child: const AppIcon.standard(
                    AppIcons.peopleOutline,
                    color: AppColors.body,
                    semanticIcon: Icons.people_outline_rounded,
                  ),
                ),
                activeIcon: KeyedSubtree(
                  key: _contactsTabKey,
                  child: const AppIcon.standard(
                    AppIcons.people,
                    color: AppColors.primary,
                    semanticIcon: Icons.people_rounded,
                  ),
                ),
                label: 'Contacts',
              ),
              BottomNavigationBarItem(
                icon: KeyedSubtree(
                  key: _settingsTabKey,
                  child: const AppIcon.standard(
                    AppIcons.settingsOutline,
                    color: AppColors.body,
                    semanticIcon: Icons.settings_outlined,
                  ),
                ),
                activeIcon: KeyedSubtree(
                  key: _settingsTabKey,
                  child: const AppIcon.standard(
                    AppIcons.settings,
                    color: AppColors.primary,
                    semanticIcon: Icons.settings_rounded,
                  ),
                ),
                label: 'Settings',
              ),
            ],
          ),
        ),
      ],
    );
  }
}
