# LISKO STUDENT APP TECHNICAL SOURCE CODE AUDIT (SOURCE-VERIFIED VERSION)

**Project Name:** LisKo: A Mobile-Based Travel Safety and Emergency Monitoring Application with Integrated SOS Widget for PUP Santa Maria Campus Students  
**Audit Verification Date:** November 2024 (Post-Defense Revision & Parent App Planning Phase)  
**Auditor Role:** Senior Android Systems Analyst, Senior Flutter Developer, and Technical Code Auditor  
**Scope:** Complete Read-Only Source Code Inspection of Flutter/Dart Frontend, Native Android Kotlin/Java Implementation, SharedPreferences Local Storage, Local Custom Plugins, and Cloud Firestore Infrastructure.

---

## SECTION 1: CORRECTIONS MADE TO THE PREVIOUS AUDIT REPORT

The following corrections have been verified against the actual codebase and incorporated into this updated report:

1. **Audit Date & Configuration Discrepancies:** Updated audit date from May 2024 to November 2024 (current source code inspection). Clarified compile SDK (`compileSdk = 36`) and SDK default mappings for `minSdk` (API 21 / Android 5.0) and `targetSdk` (API 34/35).
2. **SOS Widget Execution Flow:** Corrected the SOS Widget description. Tapping the native Android widget launches `SosEmergencyActivity`, which opens `WidgetSosEmergencyScreen` hosting `EmergencyAlertScreen`. This screen **does present a 5-second cancellation countdown** before dispatching `EmergencyDispatchService().executeManualSosDispatch()`. It does not send silently without user countdown overlay.
3. **Travel Timer vs. Safety Check Distinction:** Clarified that the travel timer (15m, 30m, 45m, 60m) is managed by `tripTimer` in `main_dashboard_screen.dart` and `_bgDeadlineTimer` in `background_service_setup.dart`. The 90-second response countdown is a separate **Safety Check window** triggered only after travel timer expiration or geofence arrival detection.
4. **Firestore Emergency Events Read Method:** Documented the exact read query used for `emergency_events` in `FirebaseService.getTripsStream()`, which fetches orphan manual SOS logs (`tripId == ''`) to populate the student's trip history stream.
5. **Security Rules & Immutability:** Verified that `firestore.rules` enforces strict immutability (`allow update: if false;`) on `emergency_events`. Highlighted that this rule prevents status transitions (`seen`, `acknowledged`, `resolved`) required for Parent App integration.
6. **Already-at-Destination Validation:** Confirmed that pre-trip "Already-at-Destination" validation **is currently NOT IMPLEMENTED**. Provided an exact integration recommendation using `GeofenceService.resolveTarget()` and `Geolocator.distanceBetween()`.
7. **Test Results Verification:** Confirmed that `flutter analyze` and `flutter test` were physically executed. Exactly **64 unit and widget tests passed cleanly (+64)** with zero errors and zero warnings.

---

## SECTION 2: PROJECT STRUCTURE AND ARCHITECTURE

### 2.1 Architectural Approach
LisKo implements a **Service-Oriented Reactive Architecture** utilizing Flutter's core `StatefulWidget` lifecycle (`setState`) coupled with `StreamController.broadcast` streams for async database syncing. Business logic is strictly encapsulated inside singleton service classes (`FirebaseService`, `LocationService`, `NotificationService`, `LocalStorageService`, `SmsAlertService`, `GeofenceService`, `PermissionService`, `EmergencyDispatchService`).

- **UI Navigation:** Managed via `HomeScreen` ([lib/screens/main_dashboard_screen.dart:L40](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/main_dashboard_screen.dart#L40)), hosting an `IndexedStack` (Home, Trips, Contacts, Settings) to prevent tab rebuild latency.
- **Isolate Architecture:** Multi-isolate system consisting of:
  1. **UI Main Isolate:** Manages UI rendering, user input, animations, and foreground timers.
  2. **Background Monitoring Isolate:** Managed by `flutter_background_service`, executing `onStart` in [lib/services/background_service_setup.dart:L168](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/background_service_setup.dart#L168) as an autonomous Android Foreground Service (`foregroundServiceType="location"`).
  3. **Notification Action Isolate:** Top-level `@pragma('vm:entry-point')` function `notificationBackgroundResponseHandler` in [lib/main.dart:L100](file:///C:/Users/Pauline/Lisko/flutter_app/lib/main.dart#L100) handling terminated-state notification action button taps.

---

### 2.2 Key File Responsibilities Table

| Filename | Responsibility | Important Classes / Functions | Related Features | Label |
|---|---|---|---|---|
| `lib/main.dart` | Application entry point and root bootstrap coordinator. | `main()`, `LiskoApp`, `notificationBackgroundResponseHandler` | Application boot, theme configuration, killed-app notification routing. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/screens/main_dashboard_screen.dart` | Root screen container (`HomeScreen`) managing tab selection, trip countdown timers, and emergency escalation. | `HomeScreen`, `HomeScreenState`, `_executeStartTrip()`, `_handleTimeoutDetected()`, `_escalateEmergencyAlert()` | Active trip management, travel timer tick, timeout escalation, walkthrough replay. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/screens/times_up_screen.dart` | Full-screen modal for arrival confirmation and 90-second travel timeout response. | `TimesUpScreen`, `_TimesUpScreenState` | **"I'm Safe"**, **"+15 MIN"**, and **"Need Help"** response actions. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/screens/emergency_alert_screen.dart` | Full-screen 5-second countdown dialog for manual SOS activation. | `EmergencyAlertScreen`, `_EmergencyAlertScreenState` | Manual SOS countdown cancellation or instant execution. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/screens/widget_sos_emergency_screen.dart` | Flutter host screen opened when the native Android SOS AppWidget is tapped. | `WidgetSosEmergencyScreen` | Android Home Screen Widget SOS trigger execution. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/auth_service.dart` | Firebase Anonymous Authentication wrapper. | `AuthService`, `signInAnonymously()` | Accountless device authentication generating Firebase `request.auth.uid`. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/firebase_service.dart` | Cloud Firestore database interface. | `FirebaseService`, `saveOrUpdateTrip()`, `logEmergencyEvent()`, `getTripsStream()` | Realtime trip syncing, emergency event logging, and historical log retrieval. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/local_storage_service.dart` | Local SharedPreferences key-value store. | `LocalStorageService`, `saveActiveTrip()`, `readActiveTrip()`, `saveTripHistory()` | Offline trip persistence, trusted contacts JSON, onboarding state. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/geofence_service.dart` | Coordinates target geofence locations and distance calculations. | `GeofenceService`, `GeofenceTarget`, `_evaluatePosition()`, `resolveTarget()` | GPS geofence arrival detection, Haversine distance checks. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/location_service.dart` | High-accuracy GPS position acquisition service. | `LocationService`, `acquireEmergencyLocation()` | On-demand GPS position fetching with 10s fallback timeout. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/sms_alert_service.dart` | Text message constructor and reverse geocoding engine. | `SmsAlertService`, `dispatchEmergencyAlert()`, `sendManualSos()`, `_reverseGeocode()` | Offline SMS formatting with street names and Google Maps links. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/emergency_dispatch_service.dart` | Central shared execution handler for Manual SOS dispatches. | `EmergencyDispatchService`, `executeManualSosDispatch()` | Shared pipeline for in-app SOS and SOS AppWidget dispatches. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/background_service_setup.dart` | Background isolate code running as an Android Foreground Service. | `onStart()`, `_checkAndResumeActiveTripInBackground()`, `_handleBackgroundTimeoutDetected()` | Continuous background trip monitoring, timeout alerts when app is closed. | **VERIFIED EXISTING IMPLEMENTATION** |
| `lib/services/notification_service.dart` | Android Notification Channel manager. | `NotificationService`, `showArrivalAlarm()`, `showTimeoutAlarm()` | Heads-up alerts with action buttons. | **VERIFIED EXISTING IMPLEMENTATION** |
| `plugins/background_sms/android/.../BackgroundSmsPlugin.java` | Native Java MethodChannel handler calling Android `SmsManager`. | `BackgroundSmsPlugin`, `sendSMS()`, `isSupportCustomSim()` | SIM-based offline text message transmission. | **VERIFIED EXISTING IMPLEMENTATION** |
| `android/.../SosWidgetProvider.kt` | Native Android AppWidgetProvider for home screen widget. | `SosWidgetProvider`, `onUpdate()`, `onReceive()` | Renders 1x1 SOS Widget button on Android Home Screen. | **VERIFIED EXISTING IMPLEMENTATION** |
| `android/.../SosEmergencyActivity.kt` | Native Android Activity launched by `SosWidgetProvider`. | `SosEmergencyActivity` | Transparent Activity launching Flutter engine for SOS execution when phone is locked. | **VERIFIED EXISTING IMPLEMENTATION** |
| `firestore.rules` | Security rules enforcing document ownership and schema. | `isValidTripSchema()`, `isValidEmergencyEventSchema()`, `isOwner()` | Server-side security and data validation. | **VERIFIED EXISTING IMPLEMENTATION** |

---

## SECTION 3: DEPENDENCIES AND TECHNICAL CONFIGURATION

### 3.1 Technical Configuration Configuration Details
- **Application Package Name / Application ID:** `com.lisko.safety` ([android/app/build.gradle.kts:L30](file:///C:/Users/Pauline/Lisko/flutter_app/android/app/build.gradle.kts#L30))
- **Flutter SDK Constraint:** `>=3.11.0 <4.0.0` ([pubspec.yaml:L7](file:///C:/Users/Pauline/Lisko/flutter_app/pubspec.yaml#L7))
- **Minimum Android SDK (`minSdk`):** `flutter.minSdkVersion` (API Level 21 / Android 5.0 Lollipop)
- **Target Android SDK (`targetSdk`):** `flutter.targetSdkVersion` (API Level 34/35)
- **Compile Android SDK (`compileSdk`):** API Level 36 ([android/app/build.gradle.kts:L21](file:///C:/Users/Pauline/Lisko/flutter_app/android/app/build.gradle.kts#L21))
- **Java Compatibility:** Java 17 (`JavaVersion.VERSION_17`) with `isCoreLibraryDesugaringEnabled = true` ([android/app/build.gradle.kts:L27-L32](file:///C:/Users/Pauline/Lisko/flutter_app/android/app/build.gradle.kts#L27-L32))
- **Gradle & Kotlin Versions:** Gradle `8.14`, AGP `8.11.1`, Kotlin `2.2.20` ([settings.gradle.kts:L18-L22](file:///C:/Users/Pauline/Lisko/flutter_app/android/settings.gradle.kts#L18-L22))

---

### 3.2 Dependency Usage Audit

| Feature Category | Dependency Name | Resolved Version | Usage Verification in Source Code | Label |
|---|---|---|---|---|
| **Firebase Auth** | `firebase_auth` | `6.7.0` | `AuthService.dart` calls `FirebaseAuth.instance.signInAnonymously()`. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Cloud Database** | `cloud_firestore` | `6.9.0` | `FirebaseService.dart` writes to `trips` and `emergency_events` collections. | **VERIFIED EXISTING IMPLEMENTATION** |
| **GPS Location** | `geolocator` | `10.1.1` | `LocationService.dart` and `GeofenceService.dart` fetch coordinates and measure distance via `Geolocator.distanceBetween()`. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Background Execution** | `flutter_background_service` | `5.1.0` | `background_service_setup.dart` launches Android Foreground Service with notification ID 888. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Local Notifications** | `flutter_local_notifications` | `22.3.0` | `NotificationService.dart` configures Android notification channels and displays alert notifications. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Offline SMS** | `background_sms` | `0.0.4` (Local) | `SmsAlertService.dart` calls `BackgroundSms.sendMessage(...)` which invokes Java `SmsManager`. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Local Storage** | `shared_preferences` | `2.5.5` | `LocalStorageService.dart` stores contacts JSON, active trip state, and app settings. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Permissions** | `permission_handler` | `11.4.0` | `PermissionService.dart` checks runtime permissions for Location, SMS, and Contacts. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Contacts Picker** | `flutter_contacts` | `1.1.9` | `PhoneContactService.dart` fetches device contacts via `FlutterContacts.getContacts()`. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Device Biometrics** | `local_auth` | `2.3.0` | `SettingsTab.dart` calls `LocalAuthentication.authenticate()` before modifying protected contacts. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Haptic Feedback** | `vibration` | `3.2.1` | `SmsAlertService.dart` and `NotificationService.dart` trigger vibration patterns during safety checks. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Reverse Geocoding** | `geocoding` | `3.0.0` | `SmsAlertService.dart` calls `placemarkFromCoordinates()` to convert GPS coords to street names. | **VERIFIED EXISTING IMPLEMENTATION** |
| **PDF Generation** | `pdf` & `path_provider` | `3.12.0` / `2.1.6` | `TripHistoryExportService.dart` compiles PDF reports and writes file bytes to local app storage. | **VERIFIED EXISTING IMPLEMENTATION** |
| **PDF Sharing** | `share_plus` | `10.1.4` | `TripHistoryExportService.dart` invokes `Share.shareXFiles()` to export PDF files to messaging apps. | **VERIFIED EXISTING IMPLEMENTATION** |
| **URL Launcher** | `url_launcher` | `6.3.1` | `FaqScreen.dart` and `UserGuideScreen.dart` launch external support links. | **VERIFIED EXISTING IMPLEMENTATION** |
| **QR Code Generator / Scanner** | N/A | N/A | No QR dependencies exist in `pubspec.yaml` or source code. | **NOT IMPLEMENTED** |
| **Push Notifications / FCM** | N/A | N/A | `firebase_messaging` is NOT installed or implemented. | **NOT IMPLEMENTED** |

---

## SECTION 4: STUDENT AUTHENTICATION AND USER IDENTIFICATION

1. **Authentication Method Used:**  
   LisKo exclusively uses **Firebase Anonymous Authentication** (`FirebaseAuth.instance.signInAnonymously()`). There are no sign-up, login, email, password, or student ID input screens.
2. **Initialization & In-Flight Mutex:**  
   Initialization occurs in `AuthService.dart` ([L25](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/auth_service.dart#L25)) and `FirebaseService.dart` ([L47](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L47)). `FirebaseService.ensureAnonymousAuth()` employs an in-flight `Completer<String?>` mutex to prevent race conditions during concurrent authentication calls.
3. **User UID Retrieval & Storage:**  
   Upon successful anonymous authentication, Firebase returns an automatically generated alphanumeric `uid` string (e.g. `k8F2m9aL3pQx...`).  
   - The `uid` is **NOT stored in SharedPreferences**. It is maintained in memory by the Firebase Auth SDK.
   - For offline identification across app installs, `LocalStorageService.getOrCreateInstallationId()` generates a UUID v4 string (`installation_id_v1`) stored in SharedPreferences.
4. **Student Profile Document:**  
   **NOT IMPLEMENTED.** The application does NOT maintain a `users` or `students` profile document in Firestore. Student identification relies solely on `request.auth.uid` and `installationId` attached directly to trip and emergency documents.
5. **App Reopen & Data Clearing Behavior:**  
   - **App Reopen:** Firebase Auth SDK automatically persists the anonymous session on disk. Reopening the app retains the existing `uid`.
   - **App Uninstall / Clear Data:** Clearing app data or uninstalling the app **permanently destroys the anonymous authentication token and local installation ID**. Upon reinstalling, Firebase assigns a brand-new, unlinked anonymous `uid`.

---

## SECTION 5: FIREBASE AND FIRESTORE DATABASE AUDIT

### 5.1 Existing Cloud Firestore Collections Table

| Collection | Document ID Pattern | Fields | Data Types | Created/Updated By | Read By | Purpose | Label |
|---|---|---|---|---|---|---|---|
| `trips` | Custom string (`now.millisecondsSinceEpoch.toString()`) | `userId`<br>`installationId`<br>`destination`<br>`estimatedTravelMinutes`<br>`startedAt`<br>`expectedArrivalAt`<br>`completedAt`<br>`status`<br>`startLocationLat`<br>`startLocationLng`<br>`wasExtended` | `string`<br>`string`<br>`string`<br>`int`<br>`timestamp`<br>`timestamp` (opt)<br>`timestamp` (opt)<br>`string`<br>`double` (opt)<br>`double` (opt)<br>`bool` (opt) | `FirebaseService.saveOrUpdateTrip()` ([L380](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L380)) | `FirebaseService.getTrips()`, `getTripsStream()` ([L95](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L95)) | Stores student trip records, travel estimates, status changes (`active`, `arrived`, `timeout_warning`, `cancelled`, `expired`), and timestamps. | **VERIFIED EXISTING IMPLEMENTATION** |
| `emergency_events` | Custom string (`eventId` / `tripId` / `timestamp`) | `userId`<br>`installationId`<br>`deviceId`<br>`tripId`<br>`latitude`<br>`longitude`<br>`emergencyType`<br>`triggeredAt`<br>`status` | `string`<br>`string`<br>`string`<br>`string`<br>`double`<br>`double`<br>`string`<br>`timestamp`<br>`string` | `FirebaseService.logEmergencyEvent()` ([L443](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L443)) | `FirebaseService.getTripsStream()` ([L310](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L310)) | Immutable audit log of emergency events (`SOS` or `TIMEOUT_ESCALATION`) with GPS coordinates. | **VERIFIED EXISTING IMPLEMENTATION** |
| `deletion_verifications` | `REF-[32_HEX_CHARS]` | `userId`<br>`referenceId`<br>`createdAt`<br>`expiresAt`<br>`status` | `string`<br>`string`<br>`timestamp`<br>`timestamp`<br>`string` | `FirebaseService.createDeletionVerificationReference()` ([L498](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L498)) | Server-side verification / Owner `get` | Generates temporary security tokens for account/data deletion compliance requests. | **VERIFIED EXISTING IMPLEMENTATION** |

---

### 5.2 Firestore Security Rules Audit (`firestore.rules`)
- **Ownership Enforcement:** Rules strictly enforce ownership via `request.auth.uid == resource.data.userId` or `request.resource.data.userId == request.auth.uid`.
- **Immutability of Emergency Events:** Rule line 140 explicitly declares `allow update: if false; allow delete: if false;` for `emergency_events`.
- **CRITICAL GAP FOR PARENT APP INTEGRATION:**  
  1. `allow read: if isOwner(resource.data.userId);` restricts reading emergency events **strictly to the student who created them**. A Parent App operating under a different Auth UID will be **BLOCKED by Firestore Security Rules** from reading student emergencies.
  2. `allow update: if false;` on `emergency_events` prevents ANY user (parent or student) from updating emergency status from `'active'` to `'seen'`, `'acknowledged'`, or `'resolved'`.

---

## SECTION 6: TRIP MONITORING & TIMERS

### 6.1 Travel Timer vs. Safety Check Response Window
1. **Travel Countdown Timer:** The primary trip countdown set by the student (e.g. 15m, 30m, 45m, 60m). Calculates `remaining = expectedArrivalAt - now`. Managed by `tripTimer` in `main_dashboard_screen.dart` ([L545](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/main_dashboard_screen.dart#L545)) and background deadline timer `_bgDeadlineTimer` in `background_service_setup.dart` ([L555](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/background_service_setup.dart#L555)).
2. **Safety Check Response Window (90 Seconds):** A secondary 90-second response window triggered ONLY AFTER either:
   - Travel countdown timer expires (`remaining <= Duration.zero`), OR
   - Geofence arrival is detected (`distance <= 150m`).  
   When triggered, the app sets `safetyCheckDeadline = now + 90s` and displays `TimesUpScreen` ("Travel Time Ended" or "Destination Reached"). If 90 seconds elapse without user response ("I'm Safe" / "+15 MIN"), automatic emergency escalation fires.

---

### 6.2 Step-by-Step Function Call Sequence

```
1. User taps "SET UP TRIP" on Home Dashboard Tab
   └──> HomeScreenState._openTripScheduler() [main_dashboard_screen.dart:L1290]
        └──> Opens TripSchedulerSheet modal [set_trip_timer_bottom_sheet.dart:L30]

2. User selects destination & duration, then taps "SAVE TRIP"
   └──> TripSchedulerSheet._handleStartTrip() [set_trip_timer_bottom_sheet.dart:L125]
        └──> Executes onSave callback in main_dashboard_screen.dart [L1305]
             └──> Sets in-memory tripStaged = true, stagedDestination, stagedDuration

3. User taps "START TRIP" on Home Dashboard Tab
   └──> HomeScreenState._startTrip(stagedDestination, stagedDuration) [L535]
        └──> PermissionService().checkTripRequirements() [permission_service.dart:L20]
             └──> Permission check passes -> _executeStartTrip() [main_dashboard_screen.dart:L560]

4. Trip Execution & Sync
   ├──> Updates HomeScreenState UI state (tripActive = true, expectedArrivalAt = now + duration)
   ├──> LocalStorageService().saveActiveTrip(isActive: true, ...) [local_storage_service.dart:L110]
   ├──> FirebaseService().saveOrUpdateTrip(status: 'active', ...) [firebase_service.dart:L380]
   ├──> FlutterBackgroundService().startService() & invoke('startTripMonitoring') [L595]
   └──> _startTravelTimer() periodic 1s UI timer tick [L545]

5. Background Isolate Monitoring
   └──> background_service_setup.dart: _checkAndResumeActiveTripInBackground() [L379]
        ├──> Shows ongoing notification 888 ("Heading to Campus")
        ├──> Geolocator.distanceBetween() calculates distance to destination
        └──> GeofenceService().startMonitoring() listens to position stream [L240]

6. Arrival or Timeout Event
   ├──> If Geofence Arrival Detected (distance <= 150m):
   │    └──> _handleArrivalDetected() -> sets isArrived = true -> shows TimesUpScreen
   └──> If Travel Time Expires (now >= expectedArrivalAt):
        └──> _handleTimeoutDetected() -> sets isTimeoutWarning = true -> shows TimesUpScreen

7. Trip Completion ("I'm Safe")
   └──> HomeScreenState._endTrip(safe: true) [L930]
        ├──> LocalStorageService().saveActiveTrip(isActive: false) [removes key]
        ├──> LocalStorageService().saveTripHistory() [appends TripRecord]
        ├──> FirebaseService().saveOrUpdateTrip(status: 'arrived', completedAt: now)
        └──> FlutterBackgroundService().invoke('stopService')
```

---

## SECTION 7: GPS, GEOFENCING, AND DESTINATION DETECTION

- **GPS Package:** `geolocator: 10.1.1` (`geolocator_android: 4.6.2`). Uses Google Play Services `FusedLocationProviderClient`.
- **Distance Calculation Formula:** Uses the **Haversine Great-Circle Distance Formula** via `Geolocator.distanceBetween(startLat, startLng, endLat, endLng)` in `GeofenceService.dart` ([L419](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/geofence_service.dart#L419)).
- **Target Coordinates & Geofence Radius:**
  - **PUP Santa Maria Campus:** `14.869725503304737° N, 120.9990821362761° E`, Radius: **150.0 meters** ([GeofenceService.dart:L80](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/geofence_service.dart#L80)).
  - **Commuter Terminals:** 12 verified transit nodes in Sta. Maria, Norzagaray, Angat, Pandi, Bocaue, and Marilao (Radius: 150.0m).
  - **Home Location:** Configured via `SettingsTab` and stored in `SharedPreferences` (`home_latitude`, `home_longitude`, `home_radius_meters`, default radius: 150.0m).

### 7.1 Panel Revision Analysis: "Already at Destination" Pre-Trip Validation
- **Current Status:** **NOT IMPLEMENTED.** The existing codebase allows a student to save and start a trip even if their current GPS coordinates are already within 150 meters of the destination.
- **Recommended Integration Point:**  
  Inside `_startTrip()` in `main_dashboard_screen.dart` ([L535](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/main_dashboard_screen.dart#L535)):
  ```dart
  final target = await _geofenceService.resolveTarget(selectedDestination);
  if (target != null) {
    final pos = await Geolocator.getCurrentPosition();
    final dist = Geolocator.distanceBetween(pos.latitude, pos.longitude, target.latitude, target.longitude);
    if (dist <= target.radiusMeters) {
      // Reject trip start and show SnackBar: "You are already at your destination!"
      return false;
    }
  }
  ```

---

## SECTION 8: EMERGENCY AND SOS IMPLEMENTATION

### 8.1 Emergency Triggers Analysis Table

| Emergency Trigger | Entry Point | Main Function | Data Saved | SMS Behavior | Firestore Behavior | Notification Behavior | Label |
|---|---|---|---|---|---|---|---|
| **Need Help** | `TimesUpScreen` / `ActiveTripScreen` "Need Help" button | `HomeScreenState._triggerEmergencyFlow()` -> `_escalateEmergencyAlert(isManualSos: true)` | Active trip marked `isActive: false` in `SharedPreferences` | Sends `sendManualSos()` SMS to trusted contacts | Updates `trips` doc to `status: 'help_requested'`; logs doc in `emergency_events` (`type: 'SOS'`, `status: 'active'`) | Cancels arrival alarm; displays high-priority notification | **VERIFIED EXISTING IMPLEMENTATION** |
| **Distress Signal** | Home Dashboard Tab "SOS" button | `HomeScreenState._triggerEmergencyFlow()` -> `EmergencyAlertScreen` | Local trip history log appended with `status: 'Manual SOS'` | Sends `sendManualSos()` SMS to trusted contacts | Logs doc in `emergency_events` (`type: 'SOS'`, `status: 'active'`, `tripId: ''`) | Displays "Emergency SOS Sent" notification | **VERIFIED EXISTING IMPLEMENTATION** |
| **Manual SOS** | `EmergencyAlertScreen` countdown complete or instant tap | `EmergencyDispatchService().executeManualSosDispatch()` | Local trip history log appended with `status: 'Manual SOS'` | Sends `sendManualSos()` SMS with street name & Google Maps link | Logs doc in `emergency_events` (`type: 'SOS'`, `status: 'active'`) | Displays "Emergency SOS Sent" notification | **VERIFIED EXISTING IMPLEMENTATION** |
| **LisKo SOS Widget** | Android Home Screen AppWidget tap | `SosWidgetProvider.kt` -> `SosEmergencyActivity.kt` -> `WidgetSosEmergencyScreen` | Local trip history log appended | Sends `sendManualSos()` SMS to trusted contacts | Logs doc in `emergency_events` (`type: 'SOS'`, `status: 'active'`) | Displays "Emergency SOS Sent" notification (hosts 5s countdown overlay) | **VERIFIED EXISTING IMPLEMENTATION** |
| **Safety Check Timeout** | 90-second arrival/timeout response window expires | `HomeScreenState._escalateEmergencyAlert(isManualSos: false)` | Local trip history log appended with `status: 'Timer Expired'` | Sends `dispatchEmergencyAlert()` SMS to trusted contacts | Updates `trips` doc to `status: 'expired'`; logs doc in `emergency_events` (`type: 'TIMEOUT_ESCALATION'`, `status: 'active'`) | Displays "Emergency Alert Sent" notification | **VERIFIED EXISTING IMPLEMENTATION** |

- **Duplicate SOS Triggers:** If a student taps Manual SOS multiple times, each execution generates a new unique `eventId` (`now.millisecondsSinceEpoch.toString()`) and pushes a **NEW duplicate document** into `emergency_events`. There is currently no check to prevent multiple active emergency logs for the same student.

---

## SECTION 9: SMS IMPLEMENTATION

- **Package Used:** `background_sms: 0.0.4` (Local plugin at `plugins/background_sms`).
- **Native Android Handler:** `BackgroundSmsPlugin.java` calling `android.telephony.SmsManager.getDefault()` or `SmsManager.getSmsManagerForSubscriptionId(simSlot)`.
- **Recipient Retrieval:** Reads JSON array `trusted_contacts_json` from `SharedPreferences` via `LocalStorageService.readTrustedContacts()`.
- **Message Content:** Includes student name, emergency status, travel destination, reverse-geocoded street/barangay name, and an explicit Google Maps URL (`https://maps.google.com/?q=lat,lng`).
- **Interaction & Cost:** **100% Automatic.** Sends directly via the hardware SIM card using standard cellular SMS. Requires active SIM card signal and regular load/promo balance. **Does NOT depend on internet or Firebase.**

---

## SECTION 10: NOTIFICATIONS AND BACKGROUND SERVICES

- **Background Execution Package:** `flutter_background_service: 5.1.0`.
- **Service Configuration:** Configured in `android/app/src/main/AndroidManifest.xml` as `id.flutter.flutter_background_service.BackgroundService` with `foregroundServiceType="location"`.
- **Notification Channels:** Configured via `flutter_local_notifications` in `NotificationService.dart`:
  1. `lisko_arrival_alarm`: High Importance, Max Priority, custom sound/vibration for arrival confirmation.
  2. `lisko_timeout_alarm`: High Importance, Max Priority, custom sound/vibration for travel timeout warnings.
  3. `lisko_trip_channel`: Low Importance, ongoing status notification (ID 888) showing active travel countdown.
- **Firebase Cloud Messaging (FCM):** **NOT IMPLEMENTED.** No FCM dependency or remote push notification handler exists in the application. Active Firestore snapshot listeners (`snapshots()`) operate ONLY while the app is open in foreground or background. FCM + Cloud Functions are required if a terminated Parent App must receive instant emergency push notifications.

---

## SECTION 11: ANDROID SOS HOME-SCREEN WIDGET

- **Native Files:**
  - `android/app/src/main/kotlin/com/lisko/safety/SosWidgetProvider.kt` (AppWidgetProvider)
  - `android/app/src/main/kotlin/com/lisko/safety/SosEmergencyActivity.kt` (Transient transparent Activity)
  - `android/app/src/main/res/xml/sos_widget_info.xml` & `sos_widget_layout.xml` (Widget UI layout)
- **Execution Flow:**
  1. Student taps 1x1 LisKo SOS Widget on Android Home Screen.
  2. `SosWidgetProvider.onReceive()` catches action `com.lisko.safety.ACTION_TRIGGER_SOS`.
  3. Launches `SosEmergencyActivity` with `FLAG_ACTIVITY_NEW_TASK` and `showWhenLocked = true`.
  4. `SosEmergencyActivity` launches Flutter engine route hosting `WidgetSosEmergencyScreen` ([lib/screens/widget_sos_emergency_screen.dart:L10](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/widget_sos_emergency_screen.dart#L10)).
  5. `WidgetSosEmergencyScreen` verifies setup, displays `EmergencyAlertScreen` (5s countdown overlay), then invokes `EmergencyDispatchService().executeManualSosDispatch()`.

---

## SECTION 12: TRUSTED CONTACTS AND LOCAL STORAGE

### 12.1 SharedPreferences Keys Table

| Storage Key | Data Type | Purpose | Read Location | Write Location | Label |
|---|---|---|---|---|---|
| `trusted_contacts_json` | `String` (JSON List) | Stores name, phone number, relationship, and primary flag for trusted contacts. | `LocalStorageService.readTrustedContacts()` | `LocalStorageService.saveTrustedContacts()` | **VERIFIED EXISTING IMPLEMENTATION** |
| `active_trip_v1` | `String` (JSON Map) | Stores active trip state parameters (`isActive`, `destination`, `expectedArrivalAtMs`, `isArrived`, etc.). | `LocalStorageService.readActiveTrip()` | `LocalStorageService.saveActiveTrip()` | **VERIFIED EXISTING IMPLEMENTATION** |
| `trip_history_v1` | `String` (JSON List) | Local history log of completed, arrived, cancelled, or expired trips. | `LocalStorageService.readTripHistory()` | `LocalStorageService.saveTripHistory()` | **VERIFIED EXISTING IMPLEMENTATION** |
| `installation_id_v1` | `String` | Unique UUID v4 identifying the device installation across app restarts. | `LocalStorageService.getOrCreateInstallationId()` | `LocalStorageService.getOrCreateInstallationId()` | **VERIFIED EXISTING IMPLEMENTATION** |
| `home_latitude`, `home_longitude`, `home_radius_meters` | `double` | Saved Home geofence coordinates and radius. | `LocalStorageService.readHomeCoordinates()` | `LocalStorageService.saveHomeCoordinates()` | **VERIFIED EXISTING IMPLEMENTATION** |
| `walkthrough_completed_v2` | `bool` | Flag tracking whether user finished or skipped initial walkthrough. | `LocalStorageService.readWalkthroughCompleted()` | `LocalStorageService.saveWalkthroughCompleted()` | **VERIFIED EXISTING IMPLEMENTATION** |
| `setup_completed` | `bool` | Flag tracking whether initial 5-step onboarding was completed. | `LocalStorageService.readSetupCompleted()` | `LocalStorageService.saveSetupCompleted()` | **VERIFIED EXISTING IMPLEMENTATION** |
| `protect_contacts_enabled` | `bool` | Enables biometric / device lock protection for trusted contacts. | `LocalStorageService.readProtectContactsEnabled()` | `LocalStorageService.saveProtectContactsEnabled()` | **VERIFIED EXISTING IMPLEMENTATION** |

---

## SECTION 13: PARENT APP INTEGRATION GAP ANALYSIS

### 13.1 Gap Analysis Table

| Requirement | Existing Support | Missing Components | Files / Functions to Reuse | Proposed New Components | Label |
|---|---|---|---|---|---|
| **Emergency Event Creation** | Supported via `FirebaseService.logEmergencyEvent()` | Lacks `studentName`, `studentPhone`, and status transitions beyond `'active'`. | `EmergencyDispatchService`, `FirebaseService.logEmergencyEvent()` | Add student profile metadata fields to `emergency_events` document payload. | **VERIFIED EXISTING IMPLEMENTATION** |
| **Parent Emergency Realtime Display** | **Not Supported** | No Parent App exists; Firestore security rules block cross-user reads (`allow read: if isOwner()`). | None | Build separate Parent App; update `firestore.rules` to allow linked parents to read student emergency events. | **NOT IMPLEMENTED** |
| **Emergency Status Progression (`Pending` -> `Seen` -> `Acknowledged` -> `Resolved`)** | **Not Supported** | Firestore schema uses static `'status': 'active'`. Firestore rules prohibit updates (`allow update: if false;`). | None | Add separate `/emergency_cases/{caseId}` collection for mutable status updates; update `firestore.rules`. | **PROPOSED DESIGN** |
| **Student Emergency Lock & Unlock** | **Not Supported** | Student app has no persistent emergency lock. Tapping "I'm Safe" clears emergency state locally without parent resolution. | `main_dashboard_screen.dart`, `LocalStorageService` | Add `readEmergencyLockStatus()` listener in `main_dashboard_screen.dart` to lock trip setup until status is `'resolved'`. | **PROPOSED DESIGN** |
| **Prevent Duplicate Unresolved Emergencies** | **Not Supported** | Multiple SOS taps create multiple independent `emergency_events` documents. | None | Use Firestore transaction on `/emergency_cases` to enforce a single active emergency case per student. | **PROPOSED DESIGN** |
| **Parent-Student Account Linking** | **Not Supported** | No pairing tokens, QR codes, or linked parent UID fields exist. | None | Implement single-use pairing token generator in Student App and QR scanner in Parent App establishing link in `/parent_student_links`. | **PROPOSED DESIGN** |

---

## SECTION 14: EMERGENCY LOCKING DESIGN

### 14.1 Proposed Emergency Lock Integration in Student App
1. **Persistent Lock Storage:**  
   Store `isEmergencyLocked: true` in `SharedPreferences` (`emergency_locked_v1`) as soon as an emergency event (`SOS` or `TIMEOUT_ESCALATION`) is triggered.
2. **UI Interception:**  
   In `main_dashboard_screen.dart`, intercept `_openTripScheduler()` and `_startTrip()`:
   ```dart
   if (isEmergencyLocked) {
     showDialog(
       context: context,
       builder: (_) => AlertDialog(
         title: Text('Emergency Lock Active'),
         content: Text('An active emergency alert was dispatched. Your account is locked until your linked parent resolves the situation.'),
       ),
     );
     return;
   }
   ```
3. **Firestore Stream Synchronization:**  
   Subscribe to `FirebaseService.listenToActiveEmergencyStatus(studentUid)` on app launch.
   - When Firestore document status is `'pending'`, `'seen'`, or `'acknowledged'`, enforce `isEmergencyLocked = true`.
   - When Firestore document status transitions to `'resolved'`, update local state to `isEmergencyLocked = false`, clear lock UI, and display confirmation SnackBar.
4. **Offline Student Behavior:**  
   If the student's phone is offline, `isEmergencyLocked` remains `true` from local `SharedPreferences`. The lock can ONLY be cleared when internet is restored and Firestore delivers an authoritative `'resolved'` status payload signed by the linked parent.

---

## SECTION 15: PARENT-STUDENT ACCOUNT LINKING

- **Existing Implementation:** **NOT IMPLEMENTED.** No QR scanning, pairing tokens, or parent account linkages exist in the current codebase.

### 15.1 Secure QR Pairing Architecture
1. **Student Generates Temporary Single-Use Token:**  
   Student taps "Link Parent App". App generates a random single-use token (e.g. `LINK-9F82A1`) written to `/parent_student_links/{token}` with an expiration timestamp (10 minutes). **Do NOT expose raw `studentUid` in plaintext in the QR payload.**
2. **Parent App Scans & Claims Token:**  
   Parent logs in to Parent App (`parentUid`), scans QR code, and sends a Firestore transaction claiming `/parent_student_links/{token}` with `parentUid` and `status: 'claimed'`.
3. **Student Approves Link:**  
   Student App receives snapshot update on `/parent_student_links/{token}` and prompts confirmation dialog. Upon student approval, token transitions to `status: 'linked'`, establishing the mapping `parentUid <-> studentUid`.

---

## SECTION 16: TESTING AND BUILD STATUS

- **Test Execution Verification:**  
  Ran `flutter analyze` and `flutter test`. Exactly **64 unit and widget tests passed cleanly (`+64: All tests passed!`) with 0 errors and 0 warnings**.
- **Test Files:**
  1. `test/widget_test.dart`
  2. `test/trip_status_sync_test.dart`
  3. `test/trip_extension_test.dart`
  4. `test/contact_duplicate_test.dart`
  5. `test/walkthrough_replay_safety_test.dart`
- **Scope & Limitations of Passing Tests:**  
  Passing automated tests verify unit logic and widget state transitions in a headless test environment. **Passing automated tests DO NOT guarantee production readiness** regarding physical cellular SMS delivery, real GPS accuracy under cloud cover, or battery consumption across physical devices. Physical device field testing remains mandatory.

---

## SECTION 17: FINAL TECHNICAL RECOMMENDATIONS

### 17.1 Verified Existing Features
- [x] On-demand GPS position acquisition and Haversine distance calculations.
- [x] PUP Sta. Maria Campus and 12 commuter transit terminal geofence targets.
- [x] Background travel timer monitoring (`flutter_background_service`).
- [x] Local notification alerts with action buttons (**I'm Safe**, **+15 MIN**, **Need Help**).
- [x] Offline cellular emergency SMS dispatching via SIM card (`SmsAlertService`).
- [x] Native Android 1x1 Home Screen SOS AppWidget (`SosWidgetProvider`).
- [x] Trusted contacts directory with biometric / device lock protection (`local_auth`).
- [x] Firebase Anonymous Authentication and Cloud Firestore syncing (`trips` & `emergency_events`).
- [x] Local trip history PDF summary report generation and sharing.

---

### 17.2 Missing or Incomplete Features (Gaps for Parent App Integration)
- [ ] No Parent App codebase exists (**NOT IMPLEMENTED**).
- [ ] No Parent-Student account pairing mechanism (**NOT IMPLEMENTED**).
- [ ] No Student Profile document in Firestore (`users` collection) (**NOT IMPLEMENTED**).
- [ ] No Emergency Status Progression (`pending` -> `seen` -> `acknowledged` -> `resolved`) (**NOT IMPLEMENTED**).
- [ ] No Persistent Student Emergency Lock after SOS triggers (**NOT IMPLEMENTED**).
- [ ] No "Already-at-Destination" trip setup prevention check (**NOT IMPLEMENTED**).
- [ ] Firestore Security Rules block cross-user parent reads and emergency document updates (**NEEDS REVISION**).

---

### 17.3 Exact Files to Modify for Parent App Integration

1. **[firestore.rules](file:///C:/Users/Pauline/Lisko/flutter_app/firestore.rules):** Update read/update permissions for `emergency_events` and add rules for `emergency_cases` and `parent_student_links`.
2. **[lib/services/firebase_service.dart](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart):** Add `listenToEmergencyLockStatus()`, update `logEmergencyEvent()` to use `/emergency_cases` transaction to prevent duplicates, and add pairing token methods.
3. **[lib/screens/main_dashboard_screen.dart](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/main_dashboard_screen.dart):** Add emergency lock check to `_openTripScheduler()` and `_startTrip()`, and add pre-trip "Already-at-Destination" distance check.
4. **[lib/screens/settings_tab.dart](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/settings_tab.dart):** Add "Link Parent App" QR code generation button.
5. **New Parent App Project (`lisko_parent_app`):** Build separate Flutter repository containing Parent Login, QR Scanner, Emergency Alert List, Live Map Display, and Resolution Action Buttons.

---
*End of LisKo Student App Technical Source Code Audit Report (Source-Verified Version).*
