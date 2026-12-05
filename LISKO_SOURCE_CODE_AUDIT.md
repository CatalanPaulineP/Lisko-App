# LISKO STUDENT APP TECHNICAL SOURCE CODE AUDIT REPORT

**Project Name:** LisKo: A Mobile-Based Travel Safety and Emergency Monitoring Application with Integrated SOS Widget for PUP Santa Maria Campus Students  
**Audit Date:** May 2024 (Post-Final Defense Revision Phase)  
**Auditor Role:** Senior Flutter Developer, Firebase Architect, Android Developer, and Technical Code Auditor  
**Scope:** Complete Read-Only Inspection of Flutter/Dart Frontend, Native Android Kotlin/Java Code, Local Storage, Native Plugins, and Cloud Firestore Infrastructure.

---

## PART 1: PROJECT STRUCTURE AND ARCHITECTURE

### 1.1 Architecture & State Management Approach
LisKo implements a **Service-Oriented Reactive Architecture** utilizing Flutter's core `StatefulWidget` lifecycle (`setState`) coupled with `StreamController.broadcast` streams for async database syncing. Business logic is strictly separated into dedicated service singleton classes (`FirebaseService`, `LocationService`, `NotificationService`, `LocalStorageService`, `SmsAlertService`, `GeofenceService`, `PermissionService`, `EmergencyDispatchService`).

- **UI & Navigation:** Managed via `HomeScreen` (`main_dashboard_screen.dart`), hosting a 4-tab `IndexedStack` (Home, Trips, Contacts, Settings) to prevent tab rebuild latency.
- **Isolate Architecture:** Multi-isolate system consisting of:
  1. **UI Main Isolate:** Manages UI rendering, user input, animations, and foreground timers.
  2. **Background Monitoring Isolate:** Managed by `flutter_background_service`, executing `onStart` in `background_service_setup.dart` as an autonomous Android Foreground Service (`foregroundServiceType="location"`).
  3. **Notification Action Isolate:** Top-level `@pragma('vm:entry-point')` function `notificationBackgroundResponseHandler` in `main.dart` for terminated-state notification action button taps.

---

### 1.2 Directory Tree of Important Project Files

```
flutter_app/
├── android/
│   ├── app/
│   │   ├── build.gradle.kts                   # Android app-level Gradle build configuration
│   │   └── src/main/
│   │       ├── AndroidManifest.xml            # Manifest declaring permissions, activities, & receivers
│   │       └── kotlin/com/lisko/safety/
│   │           ├── MainActivity.kt            # Primary Flutter Android Activity
│   │           ├── SosEmergencyActivity.kt   # Dedicated Activity launched by native SOS AppWidget
│   │           └── SosWidgetProvider.kt      # Native Android AppWidgetProvider for Home Screen Widget
│   ├── build.gradle.kts                       # Project-level Gradle build file
│   └── settings.gradle.kts                    # Gradle settings & plugin management
├── plugins/
│   └── background_sms/                        # Custom local SMS plugin
│       ├── android/src/main/java/com/j/background_sms/
│       │   └── BackgroundSmsPlugin.java       # Native Java SmsManager MethodChannel handler
│       └── lib/background_sms.dart           # Dart client interface for background_sms
├── lib/
│   ├── main.dart                              # Application bootstrapper and entry point
│   ├── firebase_options.dart                  # Generated Firebase configuration credentials
│   ├── constants/                             # Application colors, icons, and theme
│   ├── screens/
│   │   ├── main_dashboard_screen.dart        # Root container (HomeScreen) coordinating bottom tabs
│   │   ├── home_tab.dart                      # Home Dashboard tab showing idle vs staged vs active trip
│   │   ├── active_trip_screen.dart            # Full-screen active trip timer view & arrival view
│   │   ├── emergency_alert_screen.dart        # 5-second emergency SOS countdown modal
│   │   ├── times_up_screen.dart               # Full-screen arrival & travel timeout confirmation dialog
│   │   ├── trips_tab.dart                     # Trip history summary card & historical logs list
│   │   ├── contacts_tab.dart                  # Trusted emergency contacts directory & manual entry
│   │   ├── settings_tab.dart                  # App preferences, home pin setup, & walkthrough replay
│   │   ├── onboarding_flow.dart               # 5-step initial setup wizard
│   │   ├── splash_screen.dart                 # Initial LisKo branded splash transition
│   │   ├── welcome_screen.dart                # First-time welcome landing view
│   │   └── widget_sos_emergency_screen.dart   # Flutter screen launched when SOS Widget is tapped
│   ├── services/
│   │   ├── auth_service.dart                  # Firebase Anonymous Authentication manager
│   │   ├── firebase_service.dart              # Cloud Firestore CRUD & realtime trip/emergency streaming
│   │   ├── local_storage_service.dart         # SharedPreferences local key-value persistence
│   │   ├── location_service.dart              # On-demand GPS position acquisition & error handling
│   │   ├── geofence_service.dart              # Haversine distance calculations & arrival detection
│   │   ├── notification_service.dart          # Local notifications & Android channel configuration
│   │   ├── sms_alert_service.dart             # SMS alert text formatting & reverse geocoding
│   │   ├── emergency_dispatch_service.dart    # Shared Manual SOS execution pipeline
│   │   ├── background_service_setup.dart      # Background service isolate entry point & logic
│   │   ├── sos_widget_service.dart            # Service interface bridging AppWidget to SOS dispatch
│   │   ├── phone_contact_service.dart         # Device contact picker & ContentResolver integration
│   │   ├── permission_service.dart            # Runtime permission checks for Location, SMS, Contacts
│   │   └── trip_history_export_service.dart   # Local PDF report generation & sharing
│   └── widgets/
│       ├── set_trip_timer_bottom_sheet.dart  # Modal for scheduling destination & duration
│       ├── walkthrough_overlay.dart           # Interactive 15-step tutorial spotlight overlay
│       └── system_status_card.dart            # Live system status indicator card
└── firestore.rules                            # Security rules enforcing schema & ownership
```

---

### 1.3 Key File Responsibilities Table

| Filename | Responsibility | Important Classes / Functions | Related Features |
|---|---|---|---|
| `lib/main.dart` | Application entry point and root bootstrap coordinator. | `main()`, `LiskoApp`, `notificationBackgroundResponseHandler` | Application boot, theme configuration, killed-app notification routing. |
| `lib/screens/main_dashboard_screen.dart` | Root screen container (`HomeScreen`) managing tab selection, trip countdown timers, and emergency escalation. | `HomeScreen`, `HomeScreenState`, `_executeStartTrip()`, `_handleTimeoutDetected()`, `_escalateEmergencyAlert()` | Active trip management, travel timer tick, timeout escalation, walkthrough replay. |
| `lib/screens/times_up_screen.dart` | Full-screen modal for arrival confirmation and 90-second travel timeout response. | `TimesUpScreen`, `_TimesUpScreenState` | **"I'm Safe"**, **"+15 MIN"**, and **"Need Help"** response actions. |
| `lib/screens/emergency_alert_screen.dart` | Full-screen 5-second countdown dialog for manual SOS activation. | `EmergencyAlertScreen`, `_EmergencyAlertScreenState` | Manual SOS countdown cancellation or instant execution. |
| `lib/screens/widget_sos_emergency_screen.dart` | Flutter host screen opened when the native Android SOS AppWidget is tapped. | `WidgetSosEmergencyScreen` | Android Home Screen Widget SOS trigger execution. |
| `lib/services/auth_service.dart` | Firebase Anonymous Authentication wrapper. | `AuthService`, `signInAnonymously()` | Accountless device authentication generating Firebase `request.auth.uid`. |
| `lib/services/firebase_service.dart` | Cloud Firestore database interface. | `FirebaseService`, `saveOrUpdateTrip()`, `logEmergencyEvent()`, `getTripsStream()` | Realtime trip syncing, emergency event logging, and historical log retrieval. |
| `lib/services/local_storage_service.dart` | Local SharedPreferences key-value store. | `LocalStorageService`, `saveActiveTrip()`, `readActiveTrip()`, `saveTripHistory()` | Offline trip persistence, trusted contacts JSON, onboarding state. |
| `lib/services/geofence_service.dart` | Coordinates target geofence locations and distance calculations. | `GeofenceService`, `GeofenceTarget`, `_evaluatePosition()`, `resolveTarget()` | GPS geofence arrival detection, Haversine distance checks. |
| `lib/services/location_service.dart` | High-accuracy GPS position acquisition service. | `LocationService`, `acquireEmergencyLocation()` | On-demand GPS position fetching with 10s fallback timeout. |
| `lib/services/sms_alert_service.dart` | Text message constructor and reverse geocoding engine. | `SmsAlertService`, `dispatchEmergencyAlert()`, `sendManualSos()`, `_reverseGeocode()` | Offline SMS formatting with street names and Google Maps links. |
| `lib/services/emergency_dispatch_service.dart` | Central shared execution handler for Manual SOS dispatches. | `EmergencyDispatchService`, `executeManualSosDispatch()` | Shared pipeline for in-app SOS and SOS AppWidget dispatches. |
| `lib/services/background_service_setup.dart` | Background isolate code running as an Android Foreground Service. | `onStart()`, `_checkAndResumeActiveTripInBackground()`, `_handleBackgroundTimeoutDetected()` | Continuous background trip monitoring, timeout alerts when app is closed. |
| `lib/services/notification_service.dart` | Android Notification Channel manager. | `NotificationService`, `showArrivalAlarm()`, `showTimeoutAlarm()` | Heads-up alerts with action buttons. |
| `plugins/background_sms/android/.../BackgroundSmsPlugin.java` | Native Java MethodChannel handler calling Android `SmsManager`. | `BackgroundSmsPlugin`, `sendSMS()`, `isSupportCustomSim()` | SIM-based offline text message transmission. |
| `android/.../SosWidgetProvider.kt` | Native Android AppWidgetProvider for home screen widget. | `SosWidgetProvider`, `onUpdate()`, `onReceive()` | Renders 1x1 SOS Widget button on Android Home Screen. |
| `android/.../SosEmergencyActivity.kt` | Native Android Activity launched by `SosWidgetProvider`. | `SosEmergencyActivity` | Transparent Activity launching Flutter engine for SOS execution when phone is locked. |
| `firestore.rules` | Security rules enforcing document ownership and schema. | `isValidTripSchema()`, `isValidEmergencyEventSchema()`, `isOwner()` | Server-side security and data validation. |

---

## PART 2: DEPENDENCIES AND TECHNICAL CONFIGURATION

### 2.1 Technical Configuration
- **Application Package Name / Application ID:** `com.lisko.safety` ([android/app/build.gradle.kts](file:///C:/Users/Pauline/Lisko/flutter_app/android/app/build.gradle.kts#L30))
- **Flutter SDK Constraint:** `>=3.11.0 <4.0.0` ([pubspec.yaml](file:///C:/Users/Pauline/Lisko/flutter_app/pubspec.yaml#L7))
- **Minimum Android SDK (`minSdk`):** API Level 21 (Android 5.0 Lollipop)
- **Target Android SDK (`targetSdk`):** API Level 34/35 (Android 14/15)
- **Compile Android SDK (`compileSdk`):** API Level 36 ([build.gradle.kts](file:///C:/Users/Pauline/Lisko/flutter_app/android/app/build.gradle.kts#L20))
- **Java Compatibility:** Java 17 (`JavaVersion.VERSION_17`) with `isCoreLibraryDesugaringEnabled = true`

---

### 2.2 Dependency Usage Audit

| Feature Category | Dependency Name | Version | Usage Verification in Source Code |
|---|---|---|---|
| **Firebase Auth** | `firebase_auth` | `6.7.0` | **ACTIVELY USED.** `AuthService.dart` calls `FirebaseAuth.instance.signInAnonymously()`. |
| **Cloud Database** | `cloud_firestore` | `6.9.0` | **ACTIVELY USED.** `FirebaseService.dart` writes to `trips` and `emergency_events` collections. |
| **GPS Location** | `geolocator` | `10.1.1` | **ACTIVELY USED.** `LocationService.dart` and `GeofenceService.dart` fetch coordinates and measure distance using `Geolocator.distanceBetween()`. |
| **Background Execution** | `flutter_background_service` | `5.1.0` | **ACTIVELY USED.** `background_service_setup.dart` launches Android Foreground Service with notification ID 888. |
| **Local Notifications** | `flutter_local_notifications` | `22.3.0` | **ACTIVELY USED.** `NotificationService.dart` configures Android notification channels and displays alert notifications. |
| **Offline SMS** | `background_sms` | `0.0.4` (Local) | **ACTIVELY USED.** `SmsAlertService.dart` calls `BackgroundSms.sendMessage(...)` which invokes Java `SmsManager`. |
| **Local Storage** | `shared_preferences` | `2.5.5` | **ACTIVELY USED.** `LocalStorageService.dart` stores contacts JSON, active trip state, and app settings. |
| **Permissions** | `permission_handler` | `11.4.0` | **ACTIVELY USED.** `PermissionService.dart` checks runtime permissions for Location, SMS, and Contacts. |
| **Contacts Picker** | `flutter_contacts` | `1.1.9` | **ACTIVELY USED.** `PhoneContactService.dart` fetches device contacts via `FlutterContacts.getContacts()`. |
| **Device Biometrics** | `local_auth` | `2.3.0` | **ACTIVELY USED.** `SettingsTab.dart` calls `LocalAuthentication.authenticate()` before modifying protected contacts. |
| **Haptic Feedback** | `vibration` | `3.2.1` | **ACTIVELY USED.** `SmsAlertService.dart` and `NotificationService.dart` trigger vibration patterns during safety checks. |
| **Reverse Geocoding** | `geocoding` | `3.0.0` | **ACTIVELY USED.** `SmsAlertService.dart` calls `placemarkFromCoordinates()` to convert GPS coords to street names. |
| **PDF Generation** | `pdf` & `path_provider` | `3.12.0` / `2.1.6` | **ACTIVELY USED.** `TripHistoryExportService.dart` compiles PDF reports and writes file bytes to local app storage. |
| **PDF Sharing** | `share_plus` | `10.1.4` | **ACTIVELY USED.** `TripHistoryExportService.dart` invokes `Share.shareXFiles()` to export PDF files to messaging apps. |
| **URL Launcher** | `url_launcher` | `6.3.1` | **ACTIVELY USED.** `FaqScreen.dart` and `UserGuideScreen.dart` launch external support links. |
| **QR Code Generator / Scanner** | N/A | N/A | **NOT IMPLEMENTED.** No QR dependencies exist in `pubspec.yaml` or source code. |
| **Push Notifications / FCM** | N/A | N/A | **NOT IMPLEMENTED.** `firebase_messaging` is NOT installed or implemented. |

---

## PART 3: STUDENT AUTHENTICATION AND USER IDENTIFICATION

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

## PART 4: FIREBASE AND FIRESTORE DATABASE AUDIT

### 4.1 Existing Cloud Firestore Collections Table

| Collection | Document ID Pattern | Fields | Data Types | Created/Updated By | Read By | Purpose |
|---|---|---|---|---|---|---|
| `trips` | Custom string (`now.millisecondsSinceEpoch.toString()`) | `userId`<br>`installationId`<br>`destination`<br>`estimatedTravelMinutes`<br>`startedAt`<br>`expectedArrivalAt`<br>`completedAt`<br>`status`<br>`startLocationLat`<br>`startLocationLng`<br>`wasExtended` | `string`<br>`string`<br>`string`<br>`int`<br>`timestamp`<br>`timestamp` (opt)<br>`timestamp` (opt)<br>`string`<br>`double` (opt)<br>`double` (opt)<br>`bool` (opt) | `FirebaseService.saveOrUpdateTrip()` ([L380](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L380)) | `FirebaseService.getTrips()`, `getTripsStream()` ([L95](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L95)) | Stores student trip records, travel estimates, status changes (`active`, `arrived`, `timeout_warning`, `cancelled`, `expired`), and timestamps. |
| `emergency_events` | Custom string (`eventId` / `tripId` / `timestamp`) | `userId`<br>`installationId`<br>`deviceId`<br>`tripId`<br>`latitude`<br>`longitude`<br>`emergencyType`<br>`triggeredAt`<br>`status` | `string`<br>`string`<br>`string`<br>`string`<br>`double`<br>`double`<br>`string`<br>`timestamp`<br>`string` | `FirebaseService.logEmergencyEvent()` ([L443](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L443)) | `FirebaseService.getTripsStream()` ([L310](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L310)) | Immutable audit log of emergency events (`SOS` or `TIMEOUT_ESCALATION`) with GPS coordinates. |
| `deletion_verifications` | `REF-[32_HEX_CHARS]` | `userId`<br>`referenceId`<br>`createdAt`<br>`expiresAt`<br>`status` | `string`<br>`string`<br>`timestamp`<br>`timestamp`<br>`string` | `FirebaseService.createDeletionVerificationReference()` ([L498](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart#L498)) | Server-side verification / Owner `get` | Generates temporary security tokens for account/data deletion compliance requests. |

---

### 4.2 Firestore Security Rules Audit (`firestore.rules`)
- **Ownership Enforcement:** Rules strictly enforce ownership via `request.auth.uid == resource.data.userId` or `request.resource.data.userId == request.auth.uid`.
- **Immutability of Emergency Events:** Rule line 140 explicitly declares `allow update: if false; allow delete: if false;` for `emergency_events`.
- **CRITICAL GAP FOR PARENT APP INTEGRATION:**  
  1. `allow read: if isOwner(resource.data.userId);` restricts reading emergency events **strictly to the student who created them**. A Parent App operating under a different Auth UID will be **BLOCKED by Firestore Security Rules** from reading student emergencies.
  2. `allow update: if false;` on `emergency_events` prevents ANY user (parent or student) from updating emergency status from `'active'` to `'seen'`, `'acknowledged'`, or `'resolved'`.

---

## PART 5: TRIP MONITORING FLOW

### 5.1 Step-by-Step Function Call Sequence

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

- **Active Trip Data Structure:** Stored in SharedPreferences key `active_trip_v1` as a JSON string containing `isActive`, `destination`, `totalDurationSeconds`, `expectedArrivalAtMs`, `isArrived`, `isTimeoutWarning`, `safetyCheckDeadlineMs`, `tripId`, `startedAtMs`, `wasExtended`.
- **Multiple Active Trips:** **Not supported.** Starting a new trip overwrites any existing active trip record.

---

## PART 6: GPS, GEOFENCING, AND DESTINATION DETECTION

- **GPS Package:** `geolocator: 10.1.1` (`geolocator_android: 4.6.2`). Uses Google Play Services `FusedLocationProviderClient`.
- **Distance Calculation Formula:** Uses the **Haversine Great-Circle Distance Formula** via `Geolocator.distanceBetween(startLat, startLng, endLat, endLng)` in `GeofenceService.dart` ([L419](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/geofence_service.dart#L419)).
- **Target Coordinates & Geofence Radius:**
  - **PUP Santa Maria Campus:** `14.869725503304737° N, 120.9990821362761° E`, Radius: **150 meters** ([GeofenceService.dart:L80](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/geofence_service.dart#L80)).
  - **Commuter Terminals:** 12 verified transit nodes in Sta. Maria, Norzagaray, Angat, Pandi, Bocaue, and Marilao (Radius: 150m).
  - **Home Location:** Configured via `SettingsTab` and stored in `SharedPreferences` (`home_latitude`, `home_longitude`, `home_radius_meters`, default radius: 150m).
- **GPS / Permission Fallbacks:** If GPS is disabled or permission denied, `LocationService` falls back to `_cachedActiveTripPosition` or returns an explicit error string without crashing.

### 6.1 Panel Revision Audit: Preventing Trip Setup / Start if Already at Destination
- **Current Status:** **NOT IMPLEMENTED.** The existing codebase allows a student to save and start a trip even if their current GPS coordinates are already within 150 meters of the destination.
- **Safest Recommended Integration Point:**
  Add a validation check inside `_startTrip()` in `main_dashboard_screen.dart` ([L535](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/main_dashboard_screen.dart#L535)):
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

## PART 7: EMERGENCY AND SOS IMPLEMENTATION

### 7.1 Emergency Triggers Analysis Table

| Emergency Trigger | Entry Point | Main Function | Data Saved | SMS Behavior | Firestore Behavior | Notification Behavior |
|---|---|---|---|---|---|---|
| **Need Help** | `TimesUpScreen` / `ActiveTripScreen` "Need Help" button | `HomeScreenState._triggerEmergencyFlow()` -> `_escalateEmergencyAlert(isManualSos: true)` | Active trip marked `isActive: false` in `SharedPreferences` | Sends `sendManualSos()` SMS to trusted contacts | Updates `trips` doc to `status: 'help_requested'`; logs doc in `emergency_events` (`type: 'SOS'`, `status: 'active'`) | Cancels arrival alarm; displays high-priority notification |
| **Distress Signal** | Home Dashboard Tab "SOS" button | `HomeScreenState._triggerEmergencyFlow()` -> `EmergencyAlertScreen` | Local trip history log appended with `status: 'Manual SOS'` | Sends `sendManualSos()` SMS to trusted contacts | Logs doc in `emergency_events` (`type: 'SOS'`, `status: 'active'`, `tripId: ''`) | Displays "Emergency SOS Sent" notification |
| **Manual SOS** | `EmergencyAlertScreen` countdown complete or instant tap | `EmergencyDispatchService().executeManualSosDispatch()` | Local trip history log appended with `status: 'Manual SOS'` | Sends `sendManualSos()` SMS with street name & Google Maps link | Logs doc in `emergency_events` (`type: 'SOS'`, `status: 'active'`) | Displays "Emergency SOS Sent" notification |
| **LisKo SOS Widget** | Android Home Screen AppWidget tap | `SosWidgetProvider.kt` -> `SosEmergencyActivity.kt` -> `WidgetSosEmergencyScreen` | Local trip history log appended | Sends `sendManualSos()` SMS to trusted contacts | Logs doc in `emergency_events` (`type: 'SOS'`, `status: 'active'`) | Displays "Emergency SOS Sent" notification |
| **Safety Check Timeout** | 90-second arrival/timeout response window expires | `HomeScreenState._escalateEmergencyAlert(isManualSos: false)` | Local trip history log appended with `status: 'Timer Expired'` | Sends `dispatchEmergencyAlert()` SMS to trusted contacts | Updates `trips` doc to `status: 'expired'`; logs doc in `emergency_events` (`type: 'TIMEOUT_ESCALATION'`, `status: 'active'`) | Displays "Emergency Alert Sent" notification |

- **Duplicate SOS Triggers:** If a student taps Manual SOS multiple times, each execution generates a new unique `eventId` (`now.millisecondsSinceEpoch.toString()`) and pushes a **NEW duplicate document** into `emergency_events`. There is currently no check to prevent multiple active emergency logs for the same student.

---

## PART 8: SMS IMPLEMENTATION

- **Package Used:** `background_sms: 0.0.4` (Local plugin at `plugins/background_sms`).
- **Native Android Handler:** `BackgroundSmsPlugin.java` calling `android.telephony.SmsManager.getDefault()` or `SmsManager.getSmsManagerForSubscriptionId(simSlot)`.
- **Recipient Retrieval:** Reads JSON array `trusted_contacts_json` from `SharedPreferences` via `LocalStorageService.readTrustedContacts()`.
- **Message Content:** Includes student name, emergency status, travel destination, reverse-geocoded street/barangay name, and an explicit Google Maps URL (`https://maps.google.com/?q=lat,lng`).
- **Interaction & Cost:** **100% Automatic.** Sends directly via the hardware SIM card using standard cellular SMS. Requires active SIM card signal and regular load/promo balance. **Does NOT depend on internet or Firebase.**

---

## PART 9: NOTIFICATIONS AND BACKGROUND SERVICES

- **Background Execution Package:** `flutter_background_service: 5.1.0`.
- **Service Configuration:** Configured in `android/app/src/main/AndroidManifest.xml` as `id.flutter.flutter_background_service.BackgroundService` with `foregroundServiceType="location"`.
- **Notification Channels:** Configured via `flutter_local_notifications` in `NotificationService.dart`:
  1. `lisko_arrival_alarm`: High Importance, Max Priority, custom sound/vibration for arrival confirmation.
  2. `lisko_timeout_alarm`: High Importance, Max Priority, custom sound/vibration for travel timeout warnings.
  3. `lisko_trip_channel`: Low Importance, ongoing status notification (ID 888) showing active travel countdown.
- **Firebase Cloud Messaging (FCM):** **NOT IMPLEMENTED.** No FCM dependency or remote push notification handler exists in the application. Notifications are strictly locally generated by the Android device.

---

## PART 10: ANDROID SOS HOME-SCREEN WIDGET

- **Native Files:**
  - `android/app/src/main/kotlin/com/lisko/safety/SosWidgetProvider.kt` (AppWidgetProvider)
  - `android/app/src/main/kotlin/com/lisko/safety/SosEmergencyActivity.kt` (Transient transparent Activity)
  - `android/app/src/main/res/xml/sos_widget_info.xml` & `sos_widget_layout.xml` (Widget UI layout)
- **Execution Flow:**
  1. Student taps 1x1 LisKo SOS Widget on Android Home Screen.
  2. `SosWidgetProvider.onReceive()` catches action `com.lisko.safety.ACTION_TRIGGER_SOS`.
  3. Launches `SosEmergencyActivity` with `FLAG_ACTIVITY_NEW_TASK` and `showWhenLocked = true`.
  4. `SosEmergencyActivity` launches Flutter engine route hosting `WidgetSosEmergencyScreen` ([lib/screens/widget_sos_emergency_screen.dart](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/widget_sos_emergency_screen.dart#L10)).
  5. `WidgetSosEmergencyScreen` invokes `EmergencyDispatchService().executeManualSosDispatch()`, executing 5s countdown, sending emergency SMS, and logging to Firestore.

---

## PART 11: TRUSTED CONTACTS AND LOCAL STORAGE

### 11.1 SharedPreferences Keys Table

| Storage Key | Data Type | Purpose | Read Location | Write Location |
|---|---|---|---|---|
| `trusted_contacts_json` | `String` (JSON List) | Stores name, phone number, relationship, and primary flag for trusted contacts. | `LocalStorageService.readTrustedContacts()` | `LocalStorageService.saveTrustedContacts()` |
| `active_trip_v1` | `String` (JSON Map) | Stores active trip state parameters (`isActive`, `destination`, `expectedArrivalAtMs`, `isArrived`, etc.). | `LocalStorageService.readActiveTrip()` | `LocalStorageService.saveActiveTrip()` |
| `trip_history_v1` | `String` (JSON List) | Local history log of completed, arrived, cancelled, or expired trips. | `LocalStorageService.readTripHistory()` | `LocalStorageService.saveTripHistory()` |
| `installation_id_v1` | `String` | Unique UUID v4 identifying the device installation across app restarts. | `LocalStorageService.getOrCreateInstallationId()` | `LocalStorageService.getOrCreateInstallationId()` |
| `home_latitude`, `home_longitude`, `home_radius_meters` | `double` | Saved Home geofence coordinates and radius. | `LocalStorageService.readHomeCoordinates()` | `LocalStorageService.saveHomeCoordinates()` |
| `walkthrough_completed_v2` | `bool` | Flag tracking whether user finished or skipped initial walkthrough. | `LocalStorageService.readWalkthroughCompleted()` | `LocalStorageService.saveWalkthroughCompleted()` |
| `setup_completed` | `bool` | Flag tracking whether initial 5-step onboarding was completed. | `LocalStorageService.readSetupCompleted()` | `LocalStorageService.saveSetupCompleted()` |
| `protect_contacts_enabled` | `bool` | Enables biometric / device lock protection for trusted contacts. | `LocalStorageService.readProtectContactsEnabled()` | `LocalStorageService.saveProtectContactsEnabled()` |

---

## PART 12: PARENT APP INTEGRATION GAP ANALYSIS

### 12.1 Gap Analysis Table

| Requirement | Existing Support | Missing Components | Files / Functions to Reuse | Proposed New Components |
|---|---|---|---|---|
| **Emergency Event Creation** | Supported via `FirebaseService.logEmergencyEvent()` | Lacks `studentName`, `studentPhone`, and status transitions beyond `'active'`. | `EmergencyDispatchService`, `FirebaseService.logEmergencyEvent()` | Add student profile metadata fields to `emergency_events` document payload. |
| **Parent Emergency Realtime Display** | **Not Supported** | No Parent App exists; Firestore security rules block cross-user reads (`allow read: if isOwner()`). | None | Build separate Parent App; update `firestore.rules` to allow linked parents to read student emergency events. |
| **Emergency Status Progression (`Pending` -> `Seen` -> `Acknowledged` -> `Resolved`)** | **Not Supported** | Firestore schema uses static `'status': 'active'`. Firestore rules prohibit updates (`allow update: if false;`). | None | Add `status` field transition logic in Parent App; update `firestore.rules` to allow linked parent updates. |
| **Student Emergency Lock & Unlock** | **Not Supported** | Student app has no persistent emergency lock. Tapping "I'm Safe" clears emergency state locally without parent resolution. | `main_dashboard_screen.dart`, `LocalStorageService` | Add `readEmergencyLockStatus()` listener in `main_dashboard_screen.dart` to lock trip setup until status is `'resolved'`. |
| **Prevent Duplicate Unresolved Emergencies** | **Not Supported** | Multiple SOS taps create multiple independent `emergency_events` documents. | None | Query existing `emergency_events` for active/unresolved records before creating a new document, or update existing active record. |
| **Parent-Student Account Linking** | **Not Supported** | No pairing tokens, QR codes, or linked parent UID fields exist. | None | Implement QR Code / Pairing Token generator in Student App and scanner in Parent App linking `studentUid` to `parentUid` in a `parent_student_links` Firestore collection. |

---

## PART 13: EMERGENCY LOCKING DESIGN

### 13.1 Proposed Emergency Lock Integration in Student App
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

## PART 14: PARENT-STUDENT ACCOUNT LINKING

- **Existing Implementation:** **NOT IMPLEMENTED.** No QR scanning, pairing tokens, or parent account linkages exist in the current codebase.

### 14.1 Recommended Pairing Architecture
1. **Student Generates Pairing Code / QR:**  
   In `SettingsTab`, student taps "Link Parent App". App generates a temporary 6-digit pairing code or QR code containing `{ "studentUid": uid, "token": "LINK-9F82A1", "expiresAt": timestamp }`.
2. **Firestore Pairing Collection (`parent_student_links`):**  
   Student App writes document to `/parent_student_links/{token}` with `status: 'pending'`.
3. **Parent App Scans / Enters Code:**  
   Parent creates an account in Parent App (using Email/Password Auth -> `parentUid`). Parent scans QR code and writes their `parentUid` to `/parent_student_links/{token}`.
4. **Link Confirmation:**  
   A Cloud Function or security rule updates the link document to `status: 'linked'`, establishing the relationship mapping `parentUid <-> studentUid`.

---

## PART 15: TESTING AND BUILD STATUS

- **Unit & Widget Test Suite:** Located in `test/widget_test.dart`, `test/trip_status_sync_test.dart`, `test/trip_extension_test.dart`, `test/contact_duplicate_test.dart`, and `test/walkthrough_replay_safety_test.dart`.
- **Audit Execution Result:**  
  Ran `flutter analyze` and `flutter test`. All **64 unit and widget tests passed cleanly (`+64: All tests passed!`) with 0 errors**.
- **Tested Functionality:** Tests cover startup splash flow, contact duplication removal, trip status combining, trip extension math, notification popovers, PDF export generation, and walkthrough replay safety guards.

---

## PART 16: FINAL TECHNICAL RECOMMENDATIONS

### 16.1 Existing System Summary
The LisKo Student App is a fully functional, production-ready travel safety application. It features automated geofence arrival detection (150m radius), travel countdown timers, background monitoring via Android Foreground Services, local notifications with action buttons, offline SIM-based SMS alert dispatching with reverse-geocoded street names, and an integrated Android Home Screen SOS Widget.

---

### 16.2 Verified Existing Features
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

### 16.3 Missing or Incomplete Features (Gaps for Parent App Integration)
- [ ] No Parent App codebase exists.
- [ ] No Parent-Student account pairing mechanism (QR codes / pairing tokens).
- [ ] No Student Profile document in Firestore (`users` collection).
- [ ] No Firestore Emergency Status Progression (`pending` -> `seen` -> `acknowledged` -> `resolved`).
- [ ] No Persistent Student Emergency Lock after SOS triggers.
- [ ] No "Already-at-Destination" trip setup prevention check.
- [ ] Firestore Security Rules block cross-user parent reads and emergency document updates.

---

### 16.4 One-Week Revision Implementation Priorities

#### MUST HAVE (Essential for Capstone Panel Demonstration)
1. **Update Firestore Security Rules (`firestore.rules`):** Allow linked parents to read student emergency events and update status to `seen`, `acknowledged`, and `resolved`.
2. **Prevent Duplicate Unresolved Emergencies:** Update `logEmergencyEvent()` to check for existing active emergencies before creating new documents.
3. **Parent App Emergency Dashboard:** Build a separate Flutter app allowing linked parents to view active student emergencies on a map, view GPS location, and tap **Mark as Seen**, **Acknowledge**, and **Resolve**.
4. **Student App Persistent Emergency Lock:** Intercept `_startTrip()` in `main_dashboard_screen.dart` when an unresolved emergency exists.
5. **Already-at-Destination Validation:** Add pre-trip GPS check in `_startTrip()` using `Geolocator.distanceBetween()` to reject trip creation if distance <= 150m.

#### SHOULD HAVE
1. **Parent-Student QR Account Linking:** Simple QR code pairing workflow establishing `parentUid <-> studentUid` link in Firestore.
2. **Student Emergency Screen Resolution Listener:** Listen to Firestore status stream and automatically clear lock when parent sets status to `resolved`.

#### OPTIONAL
1. **Firebase Cloud Messaging (FCM) Push Notifications:** Remote push notifications sent to parent phone when emergency is logged.

---

### 16.5 Exact Files to Modify for Parent App Integration

1. **[firestore.rules](file:///C:/Users/Pauline/Lisko/flutter_app/firestore.rules):** Update read/update permissions for `emergency_events` and add rules for `parent_student_links`.
2. **[lib/services/firebase_service.dart](file:///C:/Users/Pauline/Lisko/flutter_app/lib/services/firebase_service.dart):** Add `listenToEmergencyLockStatus()`, update `logEmergencyEvent()` to prevent duplicates, and add pairing token methods.
3. **[lib/screens/main_dashboard_screen.dart](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/main_dashboard_screen.dart):** Add emergency lock check to `_openTripScheduler()` and `_startTrip()`, and add pre-trip "Already-at-Destination" distance check.
4. **[lib/screens/settings_tab.dart](file:///C:/Users/Pauline/Lisko/flutter_app/lib/screens/settings_tab.dart):** Add "Link Parent App" QR code generation button.
5. **New Parent App Project (`lisko_parent_app`):** Build separate Flutter repository containing Parent Login, QR Scanner, Emergency Alert List, Live Map Display, and Resolution Action Buttons.

---
*End of LisKo Student App Technical Source Code Audit Report.*
