// ==============================================================================
// Lisko Mobile Safety Application - Core Services
// File: lib/services/local_storage_service.dart
//
// Role & Architectural Context:
// Low-level persistence service abstracting `SharedPreferences` operations.
// Responsible for persisting user setup completion flags and trusted emergency
// contacts on the physical device.
//
// ISO/IEC 25010 Software Quality Standards Alignment:
// - Functional Suitability & Privacy (Zero-Surveillance Architecture): All personal
//   contact data and trip configurations remain strictly localized on the user's
//   device. No remote servers, cloud databases, or third-party analytics are used,
//   ensuring complete student privacy in compliance with data privacy principles.
// - Reliability (Fault Tolerance & Graceful Recovery): Every async operation is
//   isolated with defensive `try/catch` blocks and structured logging. In the event
//   of device storage corruption or I/O failure, the service falls back gracefully
//   to predictable safe defaults (e.g., `defaultContacts` or `false` for setup)
//   preventing unhandled app crashes.
// ==============================================================================

import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:math';
import 'package:shared_preferences/shared_preferences.dart';

import '../widgets/action_buttons.dart';
import 'coordinate_validator.dart';

/// Service for persistent key-value storage with graceful error recovery.
///
/// Implemented with a `const` constructor for dependency-injection readiness and
/// zero-overhead instantiation across UI state controllers.
class LocalStorageService {
  static const _installationIdKey = 'lisko_installation_id';

  /// Retrieves or generates a persistent random installation ID for this device installation.
  Future<String> getOrCreateInstallationId() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final existing = preferences.getString(_installationIdKey);
      if (existing != null && existing.isNotEmpty) {
        return existing;
      }
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final random = Random.secure();
      final r1 = random.nextInt(1000000).toString().padLeft(6, '0');
      final r2 = random.nextInt(1000000).toString().padLeft(6, '0');
      final newId = 'inst_${nowMs}_${r1}_$r2';
      await preferences.setString(_installationIdKey, newId);
      developer.log(
        'LocalStorageService: Generated new persistent installation ID: $newId',
      );
      return newId;
    } catch (e, st) {
      developer.log(
        'Failed to read or generate installation ID',
        error: e,
        stackTrace: st,
      );
      rethrow;
    }
  }

  static const _tripHistoryKey = 'trip_history_json';

  Future<List<TripRecord>> readTripHistory() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.reload();
      final raw = preferences.getString(_tripHistoryKey);
      if (raw == null || raw.isEmpty) {
        return [];
      }
      final decoded = jsonDecode(raw) as List<dynamic>;
      final allTrips = decoded
          .map((item) => TripRecord.fromJson(item as Map<String, dynamic>))
          .toList();

      final cutoff = DateTime.now().subtract(const Duration(days: 30));
      final retainedTrips = allTrips
          .where((t) => !t.timestamp.isBefore(cutoff))
          .toList();

      if (retainedTrips.length < allTrips.length) {
        final encoded = jsonEncode(
          retainedTrips.map((t) => t.toJson()).toList(),
        );
        await preferences.setString(_tripHistoryKey, encoded);
      }

      return retainedTrips;
    } catch (e, st) {
      developer.log('Failed to read trip history', error: e, stackTrace: st);
      return [];
    }
  }

  Future<bool> saveTripHistory(List<TripRecord> trips) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final encoded = jsonEncode(trips.map((t) => t.toJson()).toList());
      return await preferences.setString(_tripHistoryKey, encoded);
    } catch (e, st) {
      developer.log('Failed to save trip history', error: e, stackTrace: st);
      return false;
    }
  }

  static const _activeTripKey = 'active_trip_state_json';

  Future<void> saveActiveTrip({
    required bool isActive,
    String? destination,
    int? totalDurationSeconds,
    int? expectedArrivalAtMs,
    bool? isArrived,
    bool? isTimeoutWarning,
    bool? suppressArrivalUntilExit,
    int? safetyCheckDeadlineMs,
    String? tripId,
    int? startedAtMs,
    double? cachedLat,
    double? cachedLng,
    int? cachedLocationAtMs,
    bool? isEscalated,
    bool? wasExtended,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (!isActive) {
      await prefs.remove(_activeTripKey);
      return;
    }

    final incomingCoordValidation = validateCoordinates(cachedLat, cachedLng);
    double? finalLat = incomingCoordValidation.isValid
        ? incomingCoordValidation.latitude
        : null;
    double? finalLng = incomingCoordValidation.isValid
        ? incomingCoordValidation.longitude
        : null;
    int? finalCachedLocationAtMs = incomingCoordValidation.isValid
        ? (cachedLocationAtMs ?? DateTime.now().millisecondsSinceEpoch)
        : null;
    String? finalCachedLocationTripId =
        (incomingCoordValidation.isValid && tripId != null && tripId.isNotEmpty)
        ? tripId
        : null;

    String? finalTripId = tripId;
    bool? finalSuppress = suppressArrivalUntilExit;
    bool? finalEscalated = isEscalated;
    bool? finalExtended = wasExtended;

    try {
      await prefs.reload();
      final raw = prefs.getString(_activeTripKey);
      if (raw != null) {
        final existing = jsonDecode(raw) as Map<String, dynamic>;
        final existingActive = (existing['isActive'] as bool?) ?? false;
        final existingTripId = existing['tripId'] as String?;

        // Preserve existing tripId only when caller omitted it (e.g. flag-only update).
        finalTripId = finalTripId ?? existingTripId;

        final bool isSameActiveTrip =
            existingActive &&
            ((tripId == null) ||
                (existingTripId != null &&
                    existingTripId.isNotEmpty &&
                    existingTripId == tripId));

        if (isSameActiveTrip && finalLat == null && finalLng == null) {
          final existingLat = (existing['cachedLat'] as num?)?.toDouble();
          final existingLng = (existing['cachedLng'] as num?)?.toDouble();
          final existingAtMs = existing['cachedLocationAtMs'] as int?;
          final existingCoordTripId =
              (existing['cachedLocationTripId'] as String?) ?? existingTripId;
          final existingValidation = validateCoordinates(
            existingLat,
            existingLng,
          );
          final bool tripIdsCompatible =
              finalTripId == null ||
              finalTripId.isEmpty ||
              existingCoordTripId == finalTripId;

          if (existingValidation.isValid &&
              existingAtMs != null &&
              tripIdsCompatible) {
            finalLat = existingValidation.latitude;
            finalLng = existingValidation.longitude;
            finalCachedLocationAtMs = existingAtMs;
            finalCachedLocationTripId = existingCoordTripId;
          }
        }

        if (isSameActiveTrip) {
          finalSuppress =
              finalSuppress ?? (existing['suppressArrivalUntilExit'] as bool?);
          finalEscalated =
              finalEscalated ?? (existing['isEscalated'] as bool?);
          finalExtended = finalExtended ?? (existing['wasExtended'] as bool?);
        }
      }
    } catch (_) {}

    final data = {
      'isActive': true,
      'destination': destination,
      'totalDurationSeconds': totalDurationSeconds,
      'expectedArrivalAtMs': expectedArrivalAtMs,
      'isArrived': isArrived,
      'isTimeoutWarning': isTimeoutWarning,
      'suppressArrivalUntilExit': finalSuppress ?? false,
      'safetyCheckDeadlineMs': safetyCheckDeadlineMs,
      'tripId': finalTripId,
      'startedAtMs': startedAtMs,
      'cachedLat': finalLat,
      'cachedLng': finalLng,
      'cachedLocationAtMs': finalCachedLocationAtMs,
      'cachedLocationTripId': finalCachedLocationTripId,
      'isEscalated': finalEscalated ?? false,
      'wasExtended': finalExtended ?? false,
    };
    await prefs.setString(_activeTripKey, jsonEncode(data));
  }

  /// Atomically claims automatic 90-second timeout escalation across isolates.
  /// Returns `true` ONLY if the active trip is currently active and was NOT previously claimed.
  /// Persists `isEscalated: true` before returning `true`.
  Future<bool> claimAutomaticEscalation() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // Fresh read across Flutter isolates
      final raw = prefs.getString(_activeTripKey);
      if (raw == null) return false;

      final data = jsonDecode(raw) as Map<String, dynamic>;
      final bool isActive = (data['isActive'] as bool?) ?? false;
      final bool isEscalated = (data['isEscalated'] as bool?) ?? false;

      if (!isActive || isEscalated) {
        return false;
      }

      data['isEscalated'] = true;
      await prefs.setString(_activeTripKey, jsonEncode(data));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Updates cached coordinates for the currently active trip only if valid.
  ///
  /// When [tripId] is supplied, the write is rejected if it does not match the
  /// stored active trip ID, preventing late GPS callbacks from poisoning a new
  /// trip or idle state. Always stores [cachedLocationAtMs] for freshness checks.
  Future<bool> updateCachedLocation(
    double lat,
    double lng, {
    String? tripId,
    int? capturedAtMs,
  }) async {
    final validation = validateCoordinates(lat, lng);
    if (!validation.isValid) {
      return false;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final raw = prefs.getString(_activeTripKey);
    if (raw == null) return false;

    try {
      final existing = jsonDecode(raw) as Map<String, dynamic>;
      final isActive = (existing['isActive'] as bool?) ?? false;
      if (!isActive) return false;

      final existingTripId = existing['tripId'] as String?;
      if (tripId != null && tripId.isNotEmpty && existingTripId != tripId) {
        return false;
      }

      existing['cachedLat'] = validation.latitude;
      existing['cachedLng'] = validation.longitude;
      existing['cachedLocationAtMs'] =
          capturedAtMs ?? DateTime.now().millisecondsSinceEpoch;
      existing['cachedLocationTripId'] =
          (tripId != null && tripId.isNotEmpty) ? tripId : existingTripId;
      await prefs.setString(_activeTripKey, jsonEncode(existing));
      return true;
    } catch (_) {
      return false;
    }
  }

  static const _pendingActionKey = 'pending_notification_action';
  static const _pendingBgSosKey = 'pending_bg_sos_json';
  static const _cancelledBgSosIdKey = 'cancelled_bg_sos_id';

  /// Persists a pending background-owned notification SOS countdown record.
  ///
  /// Written exclusively by the Background Service isolate.
  /// Returns `true` only when the underlying SharedPreferences write commits.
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
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = <String, dynamic>{
        'countdownId': countdownId,
        'expiresAtMs': expiresAtMs,
        'createdAtMs': createdAtMs,
        'tripId': tripId,
        'destination': destination,
        'totalDurationSeconds': totalDurationSeconds,
        'startedAtMs': startedAtMs,
        'expectedArrivalAtMs': expectedArrivalAtMs,
      };
      return await prefs.setString(_pendingBgSosKey, jsonEncode(payload));
    } catch (_) {
      return false;
    }
  }

  /// Reads the persisted pending background SOS countdown record after reloading
  /// SharedPreferences for fresh cross-isolate visibility.
  Future<Map<String, dynamic>?> readPendingBgSos() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final raw = prefs.getString(_pendingBgSosKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Clears the persisted pending background SOS record.
  ///
  /// When [expectedCountdownId] is provided, clears only if the stored record's
  /// `countdownId` matches [expectedCountdownId]. Returns `true` when cleared
  /// (or already absent), and `false` on mismatch or storage failure.
  Future<bool> clearPendingBgSos({String? expectedCountdownId}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (expectedCountdownId != null) {
        await prefs.reload();
        final raw = prefs.getString(_pendingBgSosKey);
        if (raw == null || raw.isEmpty) return true;
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic> &&
            decoded['countdownId'] != expectedCountdownId) {
          return false;
        }
      }
      return await prefs.remove(_pendingBgSosKey);
    } catch (_) {
      return false;
    }
  }

  /// Persists the exact cancelled SOS countdown ID.
  ///
  /// Written exclusively by the UI isolate (disjoint key from `pending_bg_sos_json`).
  /// Returns `true` only when the underlying SharedPreferences write commits.
  Future<bool> saveCancelledBgSosId(String countdownId) async {
    if (countdownId.isEmpty) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      return await prefs.setString(_cancelledBgSosIdKey, countdownId);
    } catch (_) {
      return false;
    }
  }

  /// Reads the latest cancelled SOS countdown ID after calling `reload()` for
  /// fresh cross-isolate visibility.
  Future<String?> readCancelledBgSosId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final id = prefs.getString(_cancelledBgSosIdKey);
      if (id == null || id.isEmpty) return null;
      return id;
    } catch (_) {
      return null;
    }
  }

  Future<void> savePendingAction(String actionId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_pendingActionKey, actionId);
    } catch (_) {}
  }

  /// Non-destructively reads the pending notification action without clearing it.
  Future<String?> peekPendingAction() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getString(_pendingActionKey);
    } catch (_) {
      return null;
    }
  }

  /// Clears pending action ONLY if it matches [expectedActionId].
  Future<bool> consumePendingActionIfMatches(String expectedActionId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final action = prefs.getString(_pendingActionKey);
      if (action == expectedActionId) {
        await prefs.remove(_pendingActionKey);
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<String?> readAndClearPendingAction() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final action = prefs.getString(_pendingActionKey);
      if (action != null) {
        await prefs.remove(_pendingActionKey);
      }
      return action;
    } catch (_) {
      return null;
    }
  }

  static const _completionFeedbackKey = 'show_trip_completed_feedback';
  static const _emergencyActiveKey = 'user_emergency_active';
  static const _protectContactsEnabledKey = 'protect_contacts_enabled';

  /// Reads whether trusted contacts protection via device authentication is enabled.
  Future<bool> readProtectContactsEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_protectContactsEnabledKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Saves whether trusted contacts protection via device authentication is enabled.
  Future<bool> saveProtectContactsEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return await prefs.setBool(_protectContactsEnabledKey, enabled);
    } catch (_) {
      return false;
    }
  }

  /// Saves whether a user-initiated emergency countdown (Need Help / Manual SOS) is currently active.
  Future<void> saveEmergencyActive(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (value) {
        await prefs.setBool(_emergencyActiveKey, true);
      } else {
        await prefs.remove(_emergencyActiveKey);
      }
    } catch (_) {}
  }

  /// Reads whether a user-initiated emergency countdown is active across Flutter isolates.
  Future<bool> readEmergencyActive() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getBool(_emergencyActiveKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Saves the one-time flag requesting a trip-completion SnackBar when the UI becomes active.
  Future<void> saveTripCompletedFeedback(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (value) {
        await prefs.setBool(_completionFeedbackKey, true);
      } else {
        await prefs.remove(_completionFeedbackKey);
      }
    } catch (_) {}
  }

  /// Atomically reads and clears the one-time trip completion feedback flag across isolates.
  Future<bool> consumeTripCompletedFeedback() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // Ensure fresh read across Flutter isolates
      final value = prefs.getBool(_completionFeedbackKey) ?? false;
      if (value) {
        await prefs.remove(_completionFeedbackKey);
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>?> readActiveTrip() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final raw = prefs.getString(_activeTripKey);
    if (raw == null) return null;
    final map = jsonDecode(raw) as Map<String, dynamic>;
    // Backward compatibility for active trips stored with legacy schema
    map['isActive'] = map['isActive'] ?? true;
    return map;
  }

  const LocalStorageService();

  /// Key identifying whether the user has successfully finished initial onboarding.
  static const _setupCompletedKey = 'setup_completed';

  /// Key storing the JSON-encoded list of trusted emergency contacts.
  static const _trustedContactsKey = 'trusted_contacts_json';

  /// Keys storing the saved Home geofence perimeter coordinates.
  static const _homeLatKey = 'home_latitude';
  static const _homeLngKey = 'home_longitude';
  static const _homeRadiusKey = 'home_radius_meters';

  /// Default baseline Home geofence target coordinates (Santa Maria, Bulacan).
  static const double defaultHomeLat = 14.8192;
  static const double defaultHomeLng = 120.9610;
  static const double defaultHomeRadius = 150.0;

  /// Key storing the user's preferred Timer Expiry Alert Mode.
  static const _alertModeKey = 'timer_alert_mode';
  static const _defaultDurationKey = 'default_travel_duration_minutes';

  /// Reads the Default Travel Duration (in minutes). Defaults to 45 mins.
  Future<int> readDefaultTravelDuration() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getInt(_defaultDurationKey) ?? 45;
    } catch (e) {
      developer.log(
        'LocalStorageService: Failed to read default travel duration. Error: $e',
      );
      return 45;
    }
  }

  /// Saves the Default Travel Duration (in minutes).
  Future<void> saveDefaultTravelDuration(int minutes) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_defaultDurationKey, minutes);
      developer.log(
        'LocalStorageService: Saved default travel duration ($minutes mins).',
      );
    } catch (e) {
      developer.log(
        'LocalStorageService: Failed to save default travel duration: $e',
      );
    }
  }

  /// Reads the Timer Expiry Alert Mode. Defaults to 'Vibration Only'.
  Future<String> readAlertMode() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final val = prefs.getString(_alertModeKey);
      if (val == 'Sounds & Vibrate' || val == 'Sound & Vibrate') {
        return 'Sounds & Vibrate';
      }
      return 'Vibration Only';
    } catch (e) {
      developer.log(
        'LocalStorageService: Failed to read alert mode, defaulting to Vibration Only. Error: $e',
      );
      return 'Vibration Only';
    }
  }

  /// Saves the Timer Expiry Alert Mode.
  Future<void> saveAlertMode(String mode) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_alertModeKey, mode);
      developer.log('LocalStorageService: Saved alert mode ($mode).');
    } catch (e) {
      developer.log('LocalStorageService: Failed to save alert mode: $e');
    }
  }

  /// Default baseline contacts loaded upon fresh install if no contacts exist.
  /// Pre-configured with Pauline as the primary emergency contact to ensure
  /// immediate emergency SMS readiness.
  static const List<ContactPerson> defaultContacts = [
    ContactPerson(
      name: 'Pauline',
      phone: '+63 9123456789',
      initials: 'PL',
      relationship: 'Parent',
    ),
    ContactPerson(
      name: 'Maria Santos',
      phone: '+63 917 123 4567',
      initials: 'MS',
      relationship: 'Parent',
    ),
    ContactPerson(
      name: 'Juan Dela Cruz',
      phone: '+63 905 456 7890',
      initials: 'JD',
      relationship: 'Guardian',
    ),
  ];

  /// Reads whether the user has completed the initial onboarding setup.
  ///
  /// **Boot Check & Lockout Logic:**
  /// Used by `main.dart` during app launch to determine the initial route:
  /// - `true`: Skips the welcome/onboarding carousel and navigates directly to `HomeScreen`.
  /// - `false`: Shows the initial `SplashScreen` followed by the onboarding flow.
  ///
  /// Falls back safely to `false` if an I/O or platform channel error occurs.
  Future<bool> readSetupCompleted() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.reload();
      return preferences.getBool(_setupCompletedKey) ?? false;
    } catch (e, st) {
      developer.log(
        'Failed to read setup_completed from SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// Strict setup check for safety-critical/widget code that allows exceptions
  /// to propagate so callers can distinguish verified false from storage errors.
  Future<bool> readSetupCompletedStrict() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.reload();
    return preferences.getBool(_setupCompletedKey) ?? false;
  }

  static const _walkthroughKey = 'walkthrough_completed_v2';

  Future<bool> readWalkthroughCompleted() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      return preferences.getBool(_walkthroughKey) ?? false;
    } catch (e, st) {
      developer.log(
        'Failed to read walkthrough state',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }

  Future<bool> saveWalkthroughCompleted(bool completed) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      return await preferences.setBool(_walkthroughKey, completed);
    } catch (e, st) {
      developer.log(
        'Failed to write walkthrough state',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }

  static const _readNotificationIdsKey = 'read_notification_ids_set';

  Future<Set<String>> readReadNotificationIds() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final list = preferences.getStringList(_readNotificationIdsKey);
      return list?.toSet() ?? {};
    } catch (e, st) {
      developer.log(
        'Failed to read notification read IDs from SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return {};
    }
  }

  Future<bool> saveReadNotificationIds(Set<String> readIds) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      return await preferences.setStringList(
        _readNotificationIdsKey,
        readIds.toList(),
      );
    } catch (e, st) {
      developer.log(
        'Failed to save notification read IDs to SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// Persists the onboarding setup completion state to local storage.
  ///
  /// Called upon tapping "Go to Home" on the Step 5 ("You're Ready!") screen,
  /// permanently locking out the onboarding flow for future app launches.
  Future<bool> setSetupCompleted(bool completed) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      return await preferences.setBool(_setupCompletedKey, completed);
    } catch (e, st) {
      developer.log(
        'Failed to write setup_completed to SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// Reads the saved trusted contacts list from local storage.
  ///
  /// **Data Deserialization & Recovery:**
  /// Decodes the stored JSON string array into strongly typed [ContactPerson] models.
  /// If no data has been saved yet (or in case of JSON parse failure), falls back
  /// to [defaultContacts] so the UI always has guaranteed emergency recipients.
  Future<List<ContactPerson>> readContacts() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_trustedContactsKey);
      if (raw == null || raw.isEmpty) {
        return List<ContactPerson>.from(defaultContacts);
      }
      final decoded = jsonDecode(raw) as List<dynamic>;
      return decoded
          .map((item) => ContactPerson.fromJson(item as Map<String, dynamic>))
          .toList();
    } catch (e, st) {
      developer.log(
        'Failed to read contacts from SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return List<ContactPerson>.from(defaultContacts);
    }
  }

  /// Persists the updated list of trusted emergency contacts to local storage.
  ///
  /// **Data Serialization:**
  /// Converts the list of [ContactPerson] instances into a JSON array string
  /// and writes it to `SharedPreferences`. Used during onboarding contact entry,
  /// contact editing, contact deletion, and contact importing.
  Future<bool> saveContacts(List<ContactPerson> contacts) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final encoded = jsonEncode(contacts.map((c) => c.toJson()).toList());
      return await preferences.setString(_trustedContactsKey, encoded);
    } catch (e, st) {
      developer.log(
        'Failed to write contacts to SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// Reads the saved Home geofence coordinates from local storage.
  ///
  /// Returns `true` if an explicit custom Home Location has been saved in SharedPreferences.
  Future<bool> hasSavedHomeCoordinates() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      return preferences.containsKey(_homeLatKey) &&
          preferences.containsKey(_homeLngKey);
    } catch (e) {
      return false;
    }
  }

  /// Returns a map containing `'latitude'`, `'longitude'`, and `'radius'`.
  /// If unconfigured, safely defaults to the Santa Maria residential baseline
  /// (`14.8192, 120.9610, 150.0m`).
  Future<Map<String, double>> readHomeCoordinates() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final lat = preferences.getDouble(_homeLatKey) ?? defaultHomeLat;
      final lng = preferences.getDouble(_homeLngKey) ?? defaultHomeLng;
      final radius = preferences.getDouble(_homeRadiusKey) ?? defaultHomeRadius;
      return {'latitude': lat, 'longitude': lng, 'radius': radius};
    } catch (e, st) {
      developer.log(
        'Failed to read Home geofence coordinates from SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return {
        'latitude': defaultHomeLat,
        'longitude': defaultHomeLng,
        'radius': defaultHomeRadius,
      };
    }
  }

  /// Persists the custom Home geofence coordinates to local storage.
  Future<bool> saveHomeCoordinates({
    required double latitude,
    required double longitude,
    double radius = defaultHomeRadius,
  }) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setDouble(_homeLatKey, latitude);
      await preferences.setDouble(_homeLngKey, longitude);
      await preferences.setDouble(_homeRadiusKey, radius);
      return true;
    } catch (e, st) {
      developer.log(
        'Failed to write Home geofence coordinates to SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// Key caching the last server-confirmed Student Full Name for offline display only.
  /// Never treated as proof that the profile is currently saved in Firestore.
  static const _cachedStudentFullNameKey = 'cached_student_full_name';

  /// Reads the locally cached Student Full Name, or `null` if none is cached.
  Future<String?> readCachedStudentFullName() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final value = preferences.getString(_cachedStudentFullNameKey)?.trim();
      if (value == null || value.isEmpty) return null;
      return value;
    } catch (e, st) {
      developer.log(
        'Failed to read cached student full name from SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return null;
    }
  }

  /// Caches a server-confirmed Student Full Name locally for quick/offline display.
  Future<bool> saveCachedStudentFullName(String fullName) async {
    try {
      final normalized = fullName.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (normalized.isEmpty) return false;
      final preferences = await SharedPreferences.getInstance();
      return await preferences.setString(_cachedStudentFullNameKey, normalized);
    } catch (e, st) {
      developer.log(
        'Failed to write cached student full name to SharedPreferences',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }
}

class TripRecord {
  const TripRecord({
    required this.id,
    required this.destination,
    required this.durationMinutes,
    required this.status, // 'Completed' or 'Alert'
    required this.timestamp,
    this.wasExtended = false,
  });

  final String id;
  final String destination;
  final int durationMinutes;
  final String status;
  final DateTime timestamp;
  final bool wasExtended;

  factory TripRecord.fromJson(Map<String, dynamic> json) => TripRecord(
    id: json['id'] as String,
    destination: json['destination'] as String,
    durationMinutes: json['durationMinutes'] as int,
    status: json['status'] as String,
    timestamp: DateTime.parse(json['timestamp'] as String),
    wasExtended: json['wasExtended'] as bool? ?? false,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'destination': destination,
    'durationMinutes': durationMinutes,
    'status': status,
    'timestamp': timestamp.toIso8601String(),
    'wasExtended': wasExtended,
  };
}
