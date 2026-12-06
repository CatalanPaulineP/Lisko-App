import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_app/screens/parent_account_screen.dart';
import 'package:flutter_app/services/student_linking_service.dart';
import 'package:flutter_app/services/student_profile_service.dart';

StudentProfileService _confirmedProfileService({
  String uid = 'student_uid_1',
  String fullName = 'Juan Dela Cruz',
  List<String> activeParentUids = const [],
}) {
  return StudentProfileService.forTesting(
    resolveUidOverride: () async => uid,
    fetchServerDocOverride: (_) async => {
      'studentUid': uid,
      'fullName': fullName,
      'campus': 'PUP Santa Maria',
      'activeParentUids': activeParentUids,
    },
    callUpsertOverride: (payload) async => {
      'studentUid': uid,
      'fullName': payload['fullName'],
      'campus': 'PUP Santa Maria',
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    },
  );
}

AccountLinkRecord _makeLink({
  required String pairId,
  required String parentUid,
  required AccountLinkStatus status,
  String attemptId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  String? parentFullName,
  String? parentRelationship,
  DateTime? requestedAt,
  DateTime? expiresAt,
  DateTime? approvedAt,
  DateTime? updatedAt,
}) {
  final now = DateTime(2026, 6, 1, 10, 0);
  return AccountLinkRecord(
    pairId: pairId,
    studentUid: 'student_uid_1',
    parentUid: parentUid,
    status: status,
    attemptId: attemptId,
    parentFullName: parentFullName,
    parentRelationship: parentRelationship,
    requestedAt: requestedAt ?? now,
    expiresAt: expiresAt ?? now.add(const Duration(minutes: 10)),
    approvedAt: approvedAt,
    updatedAt: updatedAt ?? now,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('StudentLinkingService unit tests', () {
    test('1 & 2. Successful code generation returns 6-digit code and derives countdown from backend expiresAt', () async {
      var now = DateTime(2026, 6, 1, 10, 0, 0);
      final backendExpiry = now.add(const Duration(minutes: 7, seconds: 30));

      final service = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        nowOverride: () => now,
        callFunctionOverride: (name, payload) async {
          expect(name, 'createLinkingCode');
          expect(payload, isEmpty);
          return {
            'code': '042918',
            'expiresAt': backendExpiry.millisecondsSinceEpoch,
          };
        },
      );

      final result = await service.createLinkingCode();
      expect(result.isSuccess, isTrue);
      expect(result.codeData?.code, '042918');
      expect(result.codeData?.remainingAt(now), const Duration(minutes: 7, seconds: 30));
      expect(result.codeData?.isExpiredAt(now), isFalse);

      now = backendExpiry;
      expect(result.codeData?.remainingAt(now), Duration.zero);
      expect(result.codeData?.isExpiredAt(now), isTrue);
    });

    test('3 & 4. Failed code generation and rate-limit error mapping', () async {
      final rateLimitService = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        callFunctionOverride: (_, _) async {
          throw FirebaseFunctionsException(
            code: 'resource-exhausted',
            message: 'Too many linking codes generated. Please try again later.',
          );
        },
      );

      final rateRes = await rateLimitService.createLinkingCode();
      expect(rateRes.isSuccess, isFalse);
      expect(rateRes.errorCode, StudentLinkingErrorCode.resourceExhausted);
      expect(rateRes.errorMessage, contains('Too many linking codes'));

      final offlineService = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        callFunctionOverride: (_, _) async {
          throw FirebaseFunctionsException(
            code: 'unavailable',
            message: 'Offline',
          );
        },
      );

      final offlineRes = await offlineService.createLinkingCode();
      expect(offlineRes.isSuccess, isFalse);
      expect(offlineRes.errorCode, StudentLinkingErrorCode.unavailable);
    });

    test('9. Stale attemptId error is surfaced cleanly without marking active', () async {
      final service = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        callFunctionOverride: (name, payload) async {
          expect(name, 'approveLinkingRequest');
          expect(payload, {'pairId': 'pair_1', 'attemptId': 'stale_attempt'});
          throw FirebaseFunctionsException(
            code: 'failed-precondition',
            message: 'Stale or mismatched attempt ID.',
          );
        },
      );

      final res = await service.approveLinkingRequest(
        pairId: 'pair_1',
        attemptId: 'stale_attempt',
      );
      expect(res.isSuccess, isFalse);
      expect(res.errorCode, StudentLinkingErrorCode.failedPrecondition);
      expect(res.errorMessage, 'Stale or mismatched attempt ID.');
    });

    test('10. Locally derived expired display status preserves stored backend status', () {
      final now = DateTime(2026, 6, 1, 10, 15, 0);
      final link = _makeLink(
        pairId: 'pair_exp',
        parentUid: 'parent_1',
        status: AccountLinkStatus.pending,
        parentFullName: 'Rosa Mendoza',
        requestedAt: DateTime(2026, 6, 1, 10, 0, 0),
        expiresAt: DateTime(2026, 6, 1, 10, 10, 0),
      );

      expect(link.status, AccountLinkStatus.pending);
      expect(link.isExpiredAt(now), isTrue);
      expect(link.displayStatusAt(now), AccountLinkStatus.expired);

      final snap = StudentLinksSnapshot(links: [link]);
      expect(snap.pendingLinksAt(now), isEmpty);
      expect(snap.inactiveLinksAt(now).length, 1);
    });

    test('19. Duplicate simultaneous code generation and pair actions are prevented', () async {
      final codeCompleter = Completer<Map<String, dynamic>>();
      final approveCompleter = Completer<Map<String, dynamic>>();
      var codeCalls = 0;
      var approveCalls = 0;

      final service = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        callFunctionOverride: (name, _) {
          if (name == 'createLinkingCode') {
            codeCalls++;
            return codeCompleter.future;
          }
          approveCalls++;
          return approveCompleter.future;
        },
      );

      final firstCode = service.createLinkingCode();
      final secondCode = await service.createLinkingCode();
      expect(secondCode.isSuccess, isFalse);
      expect(secondCode.errorCode, StudentLinkingErrorCode.inFlight);
      expect(codeCalls, 1);

      final firstApprove = service.approveLinkingRequest(
        pairId: 'pair_dup',
        attemptId: 'att_1',
      );
      final secondApprove = await service.approveLinkingRequest(
        pairId: 'pair_dup',
        attemptId: 'att_1',
      );
      expect(secondApprove.isSuccess, isFalse);
      expect(secondApprove.errorCode, StudentLinkingErrorCode.inFlight);
      expect(approveCalls, 1);

      codeCompleter.complete({
        'code': '123456',
        'expiresAt': DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch,
      });
      approveCompleter.complete({
        'pairId': 'pair_dup',
        'status': 'active',
        'activeParentCount': 1,
      });

      expect((await firstCode).isSuccess, isTrue);
      expect((await firstApprove).isSuccess, isTrue);
    });
  });

  group('Student App Linking UI widget tests', () {
    testWidgets('1, 2, 3, 4. YourLinkingCodeScreen calls createLinkingCode, shows countdown from expiresAt, handles rate limit', (tester) async {
      final baseNow = DateTime(2026, 6, 1, 10, 0, 0);
      var callCount = 0;

      final service = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        nowOverride: () => baseNow,
        watchLinksOverride: (_) => const Stream<StudentLinksSnapshot>.empty(),
        callFunctionOverride: (name, _) async {
          callCount++;
          if (callCount == 1) {
            throw FirebaseFunctionsException(
              code: 'resource-exhausted',
              message: 'Too many linking codes generated. Please try again later.',
            );
          }
          return {
            'code': '739204',
            'expiresAt': baseNow
                .add(const Duration(minutes: 8, seconds: 15))
                .millisecondsSinceEpoch,
          };
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: YourLinkingCodeScreen(
            studentName: 'Juan Dela Cruz',
            linkingService: service,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      // Rate-limit error displayed
      expect(find.textContaining('Too many linking codes generated'), findsOneWidget);

      // Tap Try Again -> real code and backend-derived countdown displayed
      await tester.tap(find.text('Try Again'));
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('7 3 9 2 0 4'), findsOneWidget);
      expect(find.text('Expires in 08:15'), findsOneWidget);
      // Simulated button is completely gone
      expect(find.text('Simulate Parent / Guardian Entering Code'), findsNothing);
    });

    testWidgets('5, 6, 7, 12. Real multiple pending requests show Parent name & relationship and approve via backend', (tester) async {
      final now = DateTime(2026, 6, 1, 10, 0, 0);
      final linksController = StreamController<StudentLinksSnapshot>.broadcast();
      addTearDown(linksController.close);

      final pending1 = _makeLink(
        pairId: 'pair_1',
        parentUid: 'parent_1',
        attemptId: 'att_111111111111111111111111111111',
        status: AccountLinkStatus.pending,
        parentFullName: 'Rosa Mendoza',
        parentRelationship: 'Parent',
        expiresAt: now.add(const Duration(minutes: 9)),
      );
      final pending2 = _makeLink(
        pairId: 'pair_2',
        parentUid: 'parent_2',
        attemptId: 'att_222222222222222222222222222222',
        status: AccountLinkStatus.pending,
        parentFullName: 'Carlos Rivera',
        parentRelationship: 'Guardian',
        expiresAt: now.add(const Duration(minutes: 8)),
      );

      Map<String, dynamic>? approvedPayload;
      final linkingService = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        nowOverride: () => now,
        watchLinksOverride: (_) => linksController.stream,
        refreshLinksOverride: (_) async => StudentLinksSnapshot(
          links: [
            _makeLink(
              pairId: 'pair_1',
              parentUid: 'parent_1',
              status: AccountLinkStatus.active,
              parentFullName: 'Rosa Mendoza',
              parentRelationship: 'Parent',
              approvedAt: now,
            ),
            pending2,
          ],
        ),
        callFunctionOverride: (name, payload) async {
          expect(name, 'approveLinkingRequest');
          approvedPayload = payload;
          return {
            'pairId': payload['pairId'],
            'studentUid': 'student_uid_1',
            'parentUid': 'parent_1',
            'status': 'active',
            'activeParentCount': 1,
          };
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ParentAccountScreen(
            profileService: _confirmedProfileService(),
            linkingService: linkingService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      linksController.add(StudentLinksSnapshot(links: [pending1, pending2]));
      await tester.pumpAndSettle();

      // Both real pending requests displayed with real names & relationships
      expect(find.text('2 Pending'), findsOneWidget);
      expect(find.text('Rosa Mendoza'), findsOneWidget);
      expect(find.text('Carlos Rivera'), findsOneWidget);
      expect(find.textContaining('Parent'), findsWidgets);
      expect(find.textContaining('Guardian'), findsWidgets);
      expect(find.text('Elena Reyes'), findsNothing);

      // Review first request and approve
      await tester.ensureVisible(find.text('Review Request').first);
      await tester.pump();
      await tester.tap(find.text('Review Request').first);
      await tester.pumpAndSettle();

      expect(find.text('Rosa Mendoza'), findsOneWidget);
      await tester.ensureVisible(find.text('Approve Request'));
      await tester.pump();
      await tester.tap(find.text('Approve Request'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();

      expect(approvedPayload, {
        'pairId': 'pair_1',
        'attemptId': 'att_111111111111111111111111111111',
      });
      expect(find.text('Parent / Guardian Account Connected'), findsOneWidget);
      expect(find.text('Rosa Mendoza'), findsWidgets);
    });

    testWidgets('8. Reject request calls rejectLinkingRequest and opens RequestRejectedScreen', (tester) async {
      final now = DateTime(2026, 6, 1, 10, 0, 0);
      final pending = _makeLink(
        pairId: 'pair_rej',
        parentUid: 'parent_rej',
        attemptId: 'att_333333333333333333333333333333',
        status: AccountLinkStatus.pending,
        parentFullName: 'Liza Bautista',
        parentRelationship: 'Guardian',
        expiresAt: now.add(const Duration(minutes: 9)),
      );

      Map<String, dynamic>? rejectedPayload;
      final linkingService = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        nowOverride: () => now,
        watchLinksOverride: (_) => Stream.value(StudentLinksSnapshot(links: [pending])),
        callFunctionOverride: (name, payload) async {
          expect(name, 'rejectLinkingRequest');
          rejectedPayload = payload;
          return {
            'pairId': 'pair_rej',
            'studentUid': 'student_uid_1',
            'parentUid': 'parent_rej',
            'status': 'rejected',
          };
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ParentAccountScreen(
            profileService: _confirmedProfileService(),
            linkingService: linkingService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Review Request'));
      await tester.pump();
      await tester.tap(find.text('Review Request'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Reject Request'));
      await tester.pump();
      await tester.tap(find.text('Reject Request'));
      await tester.pumpAndSettle();

      expect(rejectedPayload, {
        'pairId': 'pair_rej',
        'attemptId': 'att_333333333333333333333333333333',
      });
      expect(find.text('Request Rejected'), findsWidgets);
      expect(find.textContaining('Liza Bautista'), findsOneWidget);
    });

    testWidgets('11 & 13. Multiple active Parents displayed and 5-Parent limit disables Generate Linking Code', (tester) async {
      final now = DateTime(2026, 6, 1, 10, 0, 0);
      final fiveActive = List.generate(
        5,
        (i) => _makeLink(
          pairId: 'pair_$i',
          parentUid: 'parent_$i',
          status: AccountLinkStatus.active,
          parentFullName: 'Parent Name ${i + 1}',
          parentRelationship: i.isEven ? 'Parent' : 'Guardian',
          approvedAt: now.subtract(Duration(minutes: i)),
        ),
      );

      final linkingService = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        nowOverride: () => now,
        watchLinksOverride: (_) => Stream.value(StudentLinksSnapshot(links: fiveActive)),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ParentAccountScreen(
            profileService: _confirmedProfileService(
              activeParentUids: List.generate(5, (i) => 'parent_$i'),
            ),
            linkingService: linkingService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('5 of 5 active connections'), findsOneWidget);
      expect(find.text('Parent Name 1'), findsOneWidget);
      expect(find.text('Parent Name 5'), findsOneWidget);

      final genBtn = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('Generate Linking Code'),
          matching: find.byWidgetPredicate((w) => w is FilledButton),
        ),
      );
      expect(genBtn.onPressed, isNull);
      expect(find.textContaining('maximum of 5 active parents'), findsOneWidget);
    });

    testWidgets('14, 15, 16. Unlink cancel leaves link unchanged, failed unlink retains link, successful unlink removes link', (tester) async {
      final now = DateTime(2026, 6, 1, 10, 0, 0);
      final linksController = StreamController<StudentLinksSnapshot>.broadcast();
      addTearDown(linksController.close);

      final activeLink = _makeLink(
        pairId: 'pair_u1',
        parentUid: 'parent_u1',
        status: AccountLinkStatus.active,
        parentFullName: 'Ana Torres',
        parentRelationship: 'Parent',
        approvedAt: now,
      );

      var unlinkCalls = 0;
      var shouldFailUnlink = true;
      var currentLinks = <AccountLinkRecord>[activeLink];

      final linkingService = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        nowOverride: () => now,
        watchLinksOverride: (_) => linksController.stream,
        refreshLinksOverride: (_) async => StudentLinksSnapshot(links: currentLinks),
        callFunctionOverride: (name, payload) async {
          expect(name, 'unlinkParent');
          expect(payload, {'pairId': 'pair_u1'});
          unlinkCalls++;
          if (shouldFailUnlink) {
            throw FirebaseFunctionsException(
              code: 'unavailable',
              message: 'Network error',
            );
          }
          currentLinks = [
            _makeLink(
              pairId: 'pair_u1',
              parentUid: 'parent_u1',
              status: AccountLinkStatus.unlinked,
              parentFullName: 'Ana Torres',
              parentRelationship: 'Parent',
            ),
          ];
          linksController.add(StudentLinksSnapshot(links: currentLinks));
          return {
            'pairId': 'pair_u1',
            'status': 'unlinked',
            'activeParentCount': 0,
          };
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ParentAccountScreen(
            profileService: _confirmedProfileService(),
            linkingService: linkingService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      linksController.add(StudentLinksSnapshot(links: currentLinks));
      await tester.pumpAndSettle();
      expect(find.text('Ana Torres'), findsOneWidget);

      // 15. Cancel unlink -> no backend call, still active
      await tester.ensureVisible(find.text('Unlink'));
      await tester.tap(find.text('Unlink'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(unlinkCalls, 0);
      expect(find.text('Ana Torres'), findsOneWidget);

      // 16. Failed unlink -> error shown, relationship retained
      await tester.ensureVisible(find.text('Unlink'));
      await tester.tap(find.text('Unlink'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Unlink'));
      await tester.pumpAndSettle();
      expect(unlinkCalls, 1);
      expect(find.textContaining('Internet access is required'), findsOneWidget);
      expect(find.text('Ana Torres'), findsOneWidget);

      // 14. Successful unlink -> removed from active list, shown as Unlinked
      shouldFailUnlink = false;
      await tester.ensureVisible(find.widgetWithText(OutlinedButton, 'Unlink'));
      await tester.tap(find.widgetWithText(OutlinedButton, 'Unlink'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Unlink'));
      await tester.pumpAndSettle();
      expect(unlinkCalls, 2);
      expect(find.text('Unlinked'), findsOneWidget);
      expect(find.text('• Not Linked'), findsOneWidget);
    });

    testWidgets('17 & 18. Offline cache blocks mutations and app restart recovers pending & active links', (tester) async {
      final now = DateTime(2026, 6, 1, 10, 0, 0);
      final pending = _makeLink(
        pairId: 'pair_p1',
        parentUid: 'parent_p1',
        status: AccountLinkStatus.pending,
        parentFullName: 'Pending Parent',
        expiresAt: now.add(const Duration(minutes: 5)),
      );
      final active = _makeLink(
        pairId: 'pair_a1',
        parentUid: 'parent_a1',
        status: AccountLinkStatus.active,
        parentFullName: 'Active Parent',
        approvedAt: now,
      );

      // Offline snapshot -> banner shown & mutations disabled
      final offlineLinkingService = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        nowOverride: () => now,
        watchLinksOverride: (_) => Stream.value(
          StudentLinksSnapshot(links: [pending, active], isFromCache: true),
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ParentAccountScreen(
            profileService: _confirmedProfileService(),
            linkingService: offlineLinkingService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('Showing cached data'), findsOneWidget);
      expect(find.text('Pending Parent'), findsOneWidget);
      expect(find.text('Active Parent'), findsOneWidget);

      final reviewBtn = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Review Request'),
      );
      expect(reviewBtn.onPressed, isNull);

      final genBtn = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('Generate Linking Code'),
          matching: find.byWidgetPredicate((w) => w is FilledButton),
        ),
      );
      expect(genBtn.onPressed, isNull);

      // Simulate restart with fresh online widget tree -> recovers pending & active links
      final onlineLinkingService = StudentLinkingService.forTesting(
        resolveUidOverride: () async => 'student_uid_1',
        nowOverride: () => now,
        watchLinksOverride: (_) => Stream.value(
          StudentLinksSnapshot(links: [pending, active], isFromCache: false),
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ParentAccountScreen(
            key: const ValueKey('restarted'),
            profileService: _confirmedProfileService(),
            linkingService: onlineLinkingService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Pending Parent'), findsOneWidget);
      expect(find.text('Active Parent'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Review Request')).onPressed,
        isNotNull,
      );
    });
  });
}
