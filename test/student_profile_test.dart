import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_app/screens/parent_account_screen.dart';
import 'package:flutter_app/services/local_storage_service.dart';
import 'package:flutter_app/services/student_profile_service.dart';
import 'package:flutter_app/widgets/action_buttons.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('StudentProfileService unit tests', () {
    test('1. Successful Student profile save normalizes name and updates local cache', () async {
      Map<String, dynamic>? capturedPayload;
      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async => null,
        callUpsertOverride: (payload) async {
          capturedPayload = payload;
          return {
            'studentUid': 'student_uid_1',
            'fullName': payload['fullName'],
            'campus': 'PUP Santa Maria',
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
          };
        },
      );

      final result = await service.saveProfile(fullName: '  Juan   Dela   Cruz  ');
      expect(result.isSuccess, isTrue);
      expect(capturedPayload, {'fullName': 'Juan Dela Cruz'});
      expect(result.profile?.studentUid, 'student_uid_1');
      expect(result.profile?.fullName, 'Juan Dela Cruz');
      expect(result.profile?.campus, 'PUP Santa Maria');
      expect(result.profile?.isServerConfirmed, isTrue);

      final cached = await const LocalStorageService().readCachedStudentFullName();
      expect(cached, 'Juan Dela Cruz');
    });

    test('2. Client validation rejects invalid, control-char, and oversized names without calling backend', () async {
      var called = false;
      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async => null,
        callUpsertOverride: (_) async {
          called = true;
          return {};
        },
      );

      for (final bad in ['', 'A', '12345', 'Juan\nCruz', 'Juan <script>', 'A' * 81]) {
        final res = await service.saveProfile(fullName: bad);
        expect(res.isSuccess, isFalse);
        expect(res.errorCode, StudentProfileErrorCode.invalidArgument);
      }
      expect(called, isFalse);
    });

    test('3. Save failure does NOT write local cache and returns error', () async {
      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async => null,
        callUpsertOverride: (_) async {
          throw FirebaseFunctionsException(
            code: 'unavailable',
            message: 'Network unavailable',
          );
        },
      );

      final res = await service.saveProfile(fullName: 'Maria Santos');
      expect(res.isSuccess, isFalse);
      expect(res.errorCode, StudentProfileErrorCode.unavailable);
      expect(await const LocalStorageService().readCachedStudentFullName(), isNull);
    });

    test('4. Offline load returns cached name with isServerConfirmed == false and blocks linking code', () async {
      await const LocalStorageService().saveCachedStudentFullName('Cached Student');

      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async {
          throw FirebaseException(plugin: 'cloud_firestore', code: 'unavailable');
        },
        callUpsertOverride: (_) async => {},
      );

      final loadRes = await service.loadProfile();
      expect(loadRes.isServerConfirmed, isFalse);
      expect(loadRes.isOfflineFallback, isTrue);
      expect(loadRes.profile?.fullName, 'Cached Student');
      expect(loadRes.profile?.isServerConfirmed, isFalse);

      expect(
        StudentProfileService.canGenerateLinkingCode(
          confirmedProfile: loadRes.profile,
          currentInputText: 'Cached Student',
        ),
        isFalse,
      );
    });

    test('5. Duplicate simultaneous save submissions are prevented', () async {
      final completer = Completer<Map<String, dynamic>>();
      var callCount = 0;
      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async => null,
        callUpsertOverride: (_) {
          callCount++;
          return completer.future;
        },
      );

      final firstFuture = service.saveProfile(fullName: 'Juan Dela Cruz');
      final secondResult = await service.saveProfile(fullName: 'Juan Dela Cruz');
      expect(secondResult.isSuccess, isFalse);
      expect(secondResult.errorCode, StudentProfileErrorCode.inFlight);
      expect(callCount, 1);

      completer.complete({
        'studentUid': 'student_uid_1',
        'fullName': 'Juan Dela Cruz',
        'campus': 'PUP Santa Maria',
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      });
      final firstResult = await firstFuture;
      expect(firstResult.isSuccess, isTrue);
    });

    test('6. Caching student full name does NOT affect existing Trusted Contacts storage', () async {
      const storage = LocalStorageService();
      const contact = ContactPerson(
        name: 'Elena Reyes',
        phone: '+63 917 123 4567',
        initials: 'ER',
        relationship: 'Parent',
      );
      await storage.saveContacts([contact]);
      await storage.saveCachedStudentFullName('Juan Dela Cruz');

      final contacts = await storage.readContacts();
      expect(contacts.length, 1);
      expect(contacts.first.name, 'Elena Reyes');
      expect(await storage.readCachedStudentFullName(), 'Juan Dela Cruz');
    });
  });

  group('ParentAccountScreen widget tests', () {
    FilledButton findGenerateCodeButton(WidgetTester tester) {
      final finder = find.ancestor(
        of: find.text('Generate Linking Code'),
        matching: find.byWidgetPredicate((w) => w is FilledButton),
      );
      return tester.widget<FilledButton>(finder);
    }

    testWidgets('7. Linking code disabled before profile confirmation and enabled after server save', (tester) async {
      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async => null,
        callUpsertOverride: (payload) async => {
          'studentUid': 'student_uid_1',
          'fullName': payload['fullName'],
          'campus': 'PUP Santa Maria',
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
        },
      );

      await tester.pumpWidget(
        MaterialApp(home: ParentAccountScreen(profileService: service)),
      );
      await tester.pumpAndSettle();

      // Initially disabled
      expect(findGenerateCodeButton(tester).onPressed, isNull);

      // Typing without saving keeps Generate Linking Code disabled
      await tester.enterText(find.byType(TextField), 'Juan Dela Cruz');
      await tester.pump();
      expect(findGenerateCodeButton(tester).onPressed, isNull);

      // Tapping Save Information confirms with server and enables Generate Linking Code
      await tester.tap(find.text('Save Information'));
      await tester.pumpAndSettle();

      expect(find.text('Student information saved successfully.'), findsOneWidget);
      expect(findGenerateCodeButton(tester).onPressed, isNotNull);
    });

    testWidgets('8. Returning user loads saved profile from Firestore and enables Generate Linking Code without re-entry', (tester) async {
      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async => {
          'studentUid': 'student_uid_1',
          'fullName': 'Maria Clara',
          'campus': 'PUP Santa Maria',
          'activeParentUids': <String>[],
        },
        callUpsertOverride: (_) async => {},
      );

      await tester.pumpWidget(
        MaterialApp(home: ParentAccountScreen(profileService: service)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Maria Clara'), findsOneWidget);
      expect(findGenerateCodeButton(tester).onPressed, isNotNull);
    });

    testWidgets('9. Offline cached name is displayed but Generate Linking Code stays disabled until retry succeeds', (tester) async {
      await const LocalStorageService().saveCachedStudentFullName('Offline Student');
      var shouldFailSave = true;

      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async {
          throw FirebaseException(plugin: 'cloud_firestore', code: 'unavailable');
        },
        callUpsertOverride: (payload) async {
          if (shouldFailSave) {
            throw FirebaseFunctionsException(code: 'unavailable', message: 'Offline');
          }
          return {
            'studentUid': 'student_uid_1',
            'fullName': payload['fullName'],
            'campus': 'PUP Santa Maria',
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
          };
        },
      );

      await tester.pumpWidget(
        MaterialApp(home: ParentAccountScreen(profileService: service)),
      );
      await tester.pumpAndSettle();

      // Cached name shown, but linking code MUST remain disabled
      expect(find.text('Offline Student'), findsOneWidget);
      expect(findGenerateCodeButton(tester).onPressed, isNull);

      // Failed retry keeps linking code disabled
      await tester.tap(find.text('Retry Save to Server'));
      await tester.pumpAndSettle();
      expect(findGenerateCodeButton(tester).onPressed, isNull);

      // Retry succeeds when online -> linking code enabled
      shouldFailSave = false;
      await tester.tap(find.text('Retry Save to Server'));
      await tester.pumpAndSettle();
      expect(findGenerateCodeButton(tester).onPressed, isNotNull);
    });

    testWidgets('10. Editing profile while linked preserves activeParentUids and linked state', (tester) async {
      var savedName = 'Maria Clara';
      final activeParents = ['parent_uid_1', 'parent_uid_2'];

      final service = StudentProfileService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        fetchServerDocOverride: (_) async => {
          'studentUid': 'student_uid_1',
          'fullName': savedName,
          'campus': 'PUP Santa Maria',
          'activeParentUids': activeParents,
        },
        callUpsertOverride: (payload) async {
          savedName = payload['fullName'] as String;
          return {
            'studentUid': 'student_uid_1',
            'fullName': savedName,
            'campus': 'PUP Santa Maria',
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
          };
        },
      );

      await tester.pumpWidget(
        MaterialApp(home: ParentAccountScreen(profileService: service)),
      );
      await tester.pumpAndSettle();

      // Linked state loaded automatically from activeParentUids
      expect(find.text('Linked Parent / Guardian'), findsOneWidget);
      expect(find.text('Maria Clara'), findsOneWidget);

      // Edit name while linked
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Maria Clara Santos');
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();

      // Updated name displayed, still linked, activeParentUids untouched
      expect(find.text('Maria Clara Santos'), findsOneWidget);
      expect(find.text('Linked Parent / Guardian'), findsOneWidget);
      expect(activeParents, ['parent_uid_1', 'parent_uid_2']);
    });
  });
}
