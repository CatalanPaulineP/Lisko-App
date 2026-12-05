// ==============================================================================
// Lisko Mobile Safety Application - Shared Emergency Dispatch Service
// File: lib/services/emergency_dispatch_service.dart
//
// Role & Architectural Context:
// Centralized, shared execution service for Manual SOS emergency escalation.
// Encapsulates location acquisition, offline SMS alert dispatch, local history
// persistence, and Cloud Firestore emergency logging. Reused by both in-app Manual SOS
// (`HomeScreenState`) and the dedicated Home Screen SOS Widget (`SosEmergencyActivity`).
// ==============================================================================

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'firebase_service.dart';
import 'local_storage_service.dart';
import 'location_service.dart';
import 'notification_service.dart';
import 'sms_alert_service.dart';

/// Shared service executing the authoritative Manual SOS emergency escalation protocol.
class EmergencyDispatchService {
  EmergencyDispatchService({
    LocationService? locationService,
    SmsAlertService? smsAlertService,
    LocalStorageService? storageService,
    FirebaseService? firebaseService,
    NotificationService? notificationService,
    String Function()? eventIdGenerator,
  }) : _locationService = locationService ?? LocationService(),
       _smsAlertService = smsAlertService ?? SmsAlertService(),
       _storage = storageService ?? const LocalStorageService(),
       _firebaseService = firebaseService ?? FirebaseService(),
       _notificationService = notificationService ?? NotificationService(),
       _eventIdGenerator =
           eventIdGenerator ?? FirebaseService.generateEmergencyEventId;

  final LocationService _locationService;
  final SmsAlertService _smsAlertService;
  final LocalStorageService _storage;
  final FirebaseService _firebaseService;
  final NotificationService _notificationService;
  final String Function() _eventIdGenerator;

  /// Executes the exact Manual SOS emergency escalation flow:
  /// 1. Acquires emergency GPS location via [LocationService].
  /// 2. Dispatches offline SMS to trusted contacts via [SmsAlertService].
  /// 3. Displays emergency notification via [NotificationService].
  /// 4. Saves/upserts trip history record locally via [LocalStorageService].
  /// 5. Logs emergency event in Cloud Firestore via [FirebaseService] using a unique event ID.
  Future<List<String>> executeManualSosDispatch({
    Position? cachedPosition,
    String? tripId,
    String? destination,
    Duration? totalDuration,
    DateTime? startedAt,
    DateTime? expectedArrivalAt,
  }) async {
    final activeTripId = (tripId != null && tripId.isNotEmpty) ? tripId : '';

    // Acquire emergency location using shared LocationService
    final locResult = await _locationService.acquireEmergencyLocation(
      tripId: activeTripId,
      cachedTripPosition: cachedPosition,
    );

    final double? lat = locResult.latitude;
    final double? lng = locResult.longitude;
    final double? acc = locResult.accuracy;
    final String? locError = locResult.locationError;
    final bool isLastKnown = locResult.isFallbackLocation;
    final DateTime? locationCapturedAt = locResult.capturedAt;

    List<String> sentList = [];
    bool permissionDenied = (locError == 'Permission Denied');

    try {
      debugPrint('[EmergencyDispatchService] Dispatching Manual SOS alert...');
      sentList = await _smsAlertService.sendManualSos(
        latitude: lat,
        longitude: lng,
        accuracy: acc,
        locationError: locError,
        isLastKnown: isLastKnown,
        locationCapturedAt: locationCapturedAt,
      );
      debugPrint(
        '[EmergencyDispatchService] SMS successfully dispatched to ${sentList.length} contacts.',
      );
      await _notificationService.showEmergencySentNotification(
        sentList,
        permissionDenied: permissionDenied,
        isManualSos: true,
      );
    } catch (e) {
      if (e.toString().contains('SMS_PERMISSION_DENIED')) {
        permissionDenied = true;
        await _notificationService.showEmergencySentNotification(
          [],
          permissionDenied: true,
          isManualSos: true,
        );
      } else {
        await _notificationService.showEmergencySentNotification(
          [],
          permissionDenied: false,
          isManualSos: true,
        );
      }
    }

    await _storage.saveActiveTrip(isActive: false);

    final emergencyEventId = _eventIdGenerator();
    final eventDestination =
        (activeTripId.isEmpty) ? 'Manual SOS' : (destination ?? 'Campus');
    final eventType = (activeTripId.isEmpty) ? 'Manual SOS' : 'Need Help';
    final recordId = activeTripId.isNotEmpty ? activeTripId : emergencyEventId;

    // Upsert local trip history so active trips do not duplicate history rows,
    // while idle SOS events remain distinct records keyed by their event ID.
    final history = await _storage.readTripHistory();
    final newTrip = TripRecord(
      id: recordId,
      destination: eventDestination,
      durationMinutes: totalDuration?.inMinutes ?? 0,
      status: eventType,
      timestamp: DateTime.now(),
    );
    final existingIndex = history.indexWhere((t) => t.id == recordId);
    final List<TripRecord> updatedHistory;
    if (existingIndex >= 0) {
      updatedHistory = List<TripRecord>.from(history);
      updatedHistory[existingIndex] = newTrip;
    } else {
      updatedHistory = [...history, newTrip];
    }
    await _storage.saveTripHistory(updatedHistory);
    _firebaseService.refreshLocalTrips();

    if (activeTripId.isNotEmpty && startedAt != null) {
      _firebaseService.saveOrUpdateTrip(
        tripId: activeTripId,
        destination: eventDestination,
        estimatedTravelMinutes: totalDuration?.inMinutes ?? 0,
        startedAt: startedAt,
        expectedArrivalAt: expectedArrivalAt,
        completedAt: DateTime.now(),
        status: 'help_requested',
      );
    }

    try {
      await _firebaseService.logEmergencyEvent(
        eventId: emergencyEventId,
        deviceId: 'local_device',
        tripId: activeTripId,
        latitude: lat,
        longitude: lng,
        emergencyType: 'SOS',
      );
    } catch (e) {
      debugPrint(
        '[EmergencyDispatchService] Bounded emergency event log notice: $e',
      );
    }

    return sentList;
  }
}
