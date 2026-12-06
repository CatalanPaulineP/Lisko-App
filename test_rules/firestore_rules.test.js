const {
  initializeTestEnvironment,
  assertFails,
  assertSucceeds,
} = require('@firebase/rules-unit-testing');
const fs = require('fs');
const path = require('path');

const PROJECT_ID = 'lisko-25162';

jest.setTimeout(30000);

describe('LisKo Firestore Security Rules Behavioral Emulator Tests', () => {
  let testEnv;

  beforeAll(async () => {
    const rulesPath = path.join(__dirname, '..', 'firestore.rules');
    const rules = fs.readFileSync(rulesPath, 'utf8');

    testEnv = await initializeTestEnvironment({
      projectId: PROJECT_ID,
      firestore: {
        rules: rules,
        host: '127.0.0.1',
        port: 8080,
      },
    });
  });

  afterAll(async () => {
    if (testEnv) {
      await testEnv.cleanup();
    }
  });

  beforeEach(async () => {
    if (testEnv) {
      await testEnv.clearFirestore();
    }
  });

  const fixedStartedAt = new Date('2026-03-30T10:00:00Z');

  // Valid Trip Document Helper
  function getValidTrip(userId, startedAt = fixedStartedAt) {
    return {
      userId: userId,
      installationId: 'inst_1792656876196_123456_654321',
      destination: 'Campus',
      estimatedTravelMinutes: 45,
      startedAt: startedAt,
      status: 'active',
    };
  }

  // Valid Emergency Event Document Helper
  function getValidEmergencyEvent(userId) {
    return {
      userId: userId,
      installationId: 'inst_1792656876196_123456_654321',
      deviceId: 'local_device',
      tripId: 'trip_123',
      latitude: 14.869725,
      longitude: 120.999082,
      emergencyType: 'SOS',
      triggeredAt: new Date('2026-03-30T10:00:00Z'),
      status: 'active',
    };
  }

  // Valid Emergency Event Document Helper Without Coordinate Keys
  function getValidEmergencyEventWithoutCoords(userId, overrides = {}) {
    return {
      userId: userId,
      installationId: 'inst_1792656876196_123456_654321',
      deviceId: 'local_device',
      tripId: 'trip_123',
      emergencyType: 'SOS',
      triggeredAt: new Date('2026-03-30T10:00:00Z'),
      status: 'active',
      ...overrides,
    };
  }

  // --------------------------------------------------------------------------
  // 1. UNAUTHENTICATED USERS
  // --------------------------------------------------------------------------
  test('Unauthenticated users CANNOT read trip documents', async () => {
    const unauthDb = testEnv.unauthenticatedContext().firestore();
    await assertFails(unauthDb.collection('trips').doc('trip_1').get());
  });

  test('Unauthenticated users CANNOT create or update trip documents', async () => {
    const unauthDb = testEnv.unauthenticatedContext().firestore();
    await assertFails(
      unauthDb.collection('trips').doc('trip_1').set(getValidTrip('user_a'))
    );
  });

  test('Unauthenticated users CANNOT read emergency events', async () => {
    const unauthDb = testEnv.unauthenticatedContext().firestore();
    await assertFails(unauthDb.collection('emergency_events').doc('event_1').get());
  });

  test('Unauthenticated users CANNOT create emergency events', async () => {
    const unauthDb = testEnv.unauthenticatedContext().firestore();
    await assertFails(
      unauthDb.collection('emergency_events').doc('event_1').set(getValidEmergencyEvent('user_a'))
    );
  });

  // --------------------------------------------------------------------------
  // 2. AUTHORIZED OWNERSHIP (USER A)
  // --------------------------------------------------------------------------
  test('User A CAN create and read their own trip document', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const tripDoc = userADb.collection('trips').doc('trip_a1');

    await assertSucceeds(tripDoc.set(getValidTrip('user_a')));
    await assertSucceeds(tripDoc.get());
  });

  test('User A CAN update their trip status without modifying immutable fields', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const tripDoc = userADb.collection('trips').doc('trip_a1');

    // Create trip with fixed startedAt timestamp
    await tripDoc.set(getValidTrip('user_a'));

    // Update status preserving identical startedAt, destination, installationId, userId
    const updatePayload = {
      ...getValidTrip('user_a'),
      status: 'arrived',
      completedAt: new Date(),
    };

    await assertSucceeds(tripDoc.set(updatePayload, { merge: true }));
  });

  test('User A CANNOT modify immutable fields (startedAt, destination, userId, installationId) on update', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const tripDoc = userADb.collection('trips').doc('trip_a1');

    await tripDoc.set(getValidTrip('user_a'));

    // Attempt to change destination
    const badUpdate = {
      ...getValidTrip('user_a'),
      destination: 'Hacked Location',
    };

    await assertFails(tripDoc.set(badUpdate, { merge: true }));
  });

  // --------------------------------------------------------------------------
  // 3. CROSS-USER ISOLATION & OWNER SPOOFING (USER B vs USER A)
  // --------------------------------------------------------------------------
  test('User B CANNOT read User A\'s trip document', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    await userADb.collection('trips').doc('trip_a1').set(getValidTrip('user_a'));

    const userBDb = testEnv.authenticatedContext('user_b').firestore();
    await assertFails(userBDb.collection('trips').doc('trip_a1').get());
  });

  test('User B CANNOT update User A\'s trip document', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    await userADb.collection('trips').doc('trip_a1').set(getValidTrip('user_a'));

    const userBDb = testEnv.authenticatedContext('user_b').firestore();
    const badPayload = {
      ...getValidTrip('user_a'),
      status: 'cancelled',
    };

    await assertFails(userBDb.collection('trips').doc('trip_a1').set(badPayload, { merge: true }));
  });

  test('User B CANNOT create a trip document claiming User A\'s userId', async () => {
    const userBDb = testEnv.authenticatedContext('user_b').firestore();
    // User B tries to set userId = 'user_a'
    const spoofedTrip = getValidTrip('user_a');

    await assertFails(userBDb.collection('trips').doc('spoofed_doc').set(spoofedTrip));
  });

  // --------------------------------------------------------------------------
  // 4. EMERGENCY EVENTS
  // --------------------------------------------------------------------------
  test('User A CAN create and read their own emergency event', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const eventDoc = userADb.collection('emergency_events').doc('event_a1');

    await assertSucceeds(eventDoc.set(getValidEmergencyEvent('user_a')));
    await assertSucceeds(eventDoc.get());
  });

  test('User B CANNOT read User A\'s emergency event', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    await userADb.collection('emergency_events').doc('event_a1').set(getValidEmergencyEvent('user_a'));

    const userBDb = testEnv.authenticatedContext('user_b').firestore();
    await assertFails(userBDb.collection('emergency_events').doc('event_a1').get());
  });

  test('Emergency events CANNOT be updated by clients', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    await userADb.collection('emergency_events').doc('event_a1').set(getValidEmergencyEvent('user_a'));

    await assertFails(
      userADb.collection('emergency_events').doc('event_a1').set({ status: 'resolved' }, { merge: true })
    );
  });

  test('Emergency events CANNOT be deleted by clients', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    await userADb.collection('emergency_events').doc('event_a1').set(getValidEmergencyEvent('user_a'));

    await assertFails(userADb.collection('emergency_events').doc('event_a1').delete());
  });

  // --------------------------------------------------------------------------
  // 5. SCHEMA VALIDATION & UNEXPECTED FIELDS
  // --------------------------------------------------------------------------
  test('Trips with unexpected keys are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const invalidTrip = {
      ...getValidTrip('user_a'),
      hackedField: 'malicious_data',
    };

    await assertFails(userADb.collection('trips').doc('trip_bad').set(invalidTrip));
  });

  test('Emergency events with invalid coordinates are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const invalidEvent = {
      ...getValidEmergencyEvent('user_a'),
      latitude: 999.0, // Invalid latitude > 90.0
    };

    await assertFails(userADb.collection('emergency_events').doc('event_bad').set(invalidEvent));
  });

  // --------------------------------------------------------------------------
  // 5b. EMERGENCY EVENT OPTIONAL COORDINATE VALIDATION
  // --------------------------------------------------------------------------
  test('Emergency events with both latitude and longitude omitted are ALLOWED and remain immutable/owner-scoped', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const userBDb = testEnv.authenticatedContext('user_b').firestore();
    const sosDoc = userADb.collection('emergency_events').doc('event_omitted_sos');
    const timeoutDoc = userADb.collection('emergency_events').doc('event_omitted_timeout');

    await assertSucceeds(sosDoc.set(getValidEmergencyEventWithoutCoords('user_a')));
    await assertSucceeds(
      timeoutDoc.set(
        getValidEmergencyEventWithoutCoords('user_a', { emergencyType: 'TIMEOUT_ESCALATION' })
      )
    );
    await assertSucceeds(sosDoc.get());
    await assertFails(userBDb.collection('emergency_events').doc('event_omitted_sos').get());
    await assertFails(sosDoc.set({ status: 'resolved' }, { merge: true }));
    await assertFails(sosDoc.delete());
  });

  test('Emergency events with both latitude and longitude explicitly null are ALLOWED and remain immutable/owner-scoped', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const userBDb = testEnv.authenticatedContext('user_b').firestore();
    const eventDoc = userADb.collection('emergency_events').doc('event_null_coords');

    await assertSucceeds(
      eventDoc.set(
        getValidEmergencyEventWithoutCoords('user_a', {
          latitude: null,
          longitude: null,
        })
      )
    );
    await assertSucceeds(eventDoc.get());
    await assertFails(userBDb.collection('emergency_events').doc('event_null_coords').get());
    await assertFails(eventDoc.set({ latitude: 14.8, longitude: 120.9 }, { merge: true }));
    await assertFails(eventDoc.delete());
  });

  test('Emergency events with valid (0, 0) and exact geographic boundary coordinates are ALLOWED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();

    await assertSucceeds(
      userADb.collection('emergency_events').doc('event_zero_int').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 0, longitude: 0 })
      )
    );
    await assertSucceeds(
      userADb.collection('emergency_events').doc('event_zero_float').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 0.0, longitude: 0.0 })
      )
    );
    await assertSucceeds(
      userADb.collection('emergency_events').doc('event_min_bounds').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: -90.0, longitude: -180.0 })
      )
    );
    await assertSucceeds(
      userADb.collection('emergency_events').doc('event_max_bounds').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 90.0, longitude: 180.0 })
      )
    );
  });

  test('Emergency events with partial coordinates (only latitude or only longitude) are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();

    // Only latitude number, longitude omitted
    await assertFails(
      userADb.collection('emergency_events').doc('event_lat_only').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 14.869725 })
      )
    );
    // Only longitude number, latitude omitted
    await assertFails(
      userADb.collection('emergency_events').doc('event_lng_only').set(
        getValidEmergencyEventWithoutCoords('user_a', { longitude: 120.999082 })
      )
    );
    // Latitude number + longitude null
    await assertFails(
      userADb.collection('emergency_events').doc('event_lat_num_lng_null').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 14.869725, longitude: null })
      )
    );
    // Latitude null + longitude number
    await assertFails(
      userADb.collection('emergency_events').doc('event_lat_null_lng_num').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: null, longitude: 120.999082 })
      )
    );
    // Latitude null + longitude omitted
    await assertFails(
      userADb.collection('emergency_events').doc('event_lat_null_only').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: null })
      )
    );
    // Latitude omitted + longitude null
    await assertFails(
      userADb.collection('emergency_events').doc('event_lng_null_only').set(
        getValidEmergencyEventWithoutCoords('user_a', { longitude: null })
      )
    );
  });

  test('Emergency events with out-of-range latitude or longitude are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();

    await assertFails(
      userADb.collection('emergency_events').doc('event_lat_high').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 90.0001, longitude: 120.9 })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_lat_low').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: -90.0001, longitude: 120.9 })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_lng_high').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 14.8, longitude: 180.0001 })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_lng_low').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 14.8, longitude: -180.0001 })
      )
    );
  });

  test('Emergency events with non-numeric or invalid coordinate types are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();

    await assertFails(
      userADb.collection('emergency_events').doc('event_str_coords').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: '14.869725', longitude: '120.999082' })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_bool_coords').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: true, longitude: false })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_obj_coords').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: {}, longitude: [] })
      )
    );
  });

  test('Emergency events with NaN or Infinity coordinates are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();

    await assertFails(
      userADb.collection('emergency_events').doc('event_nan_lat').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: Number.NaN, longitude: 120.9 })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_nan_lng').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 14.8, longitude: Number.NaN })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_nan_both').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: Number.NaN, longitude: Number.NaN })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_pos_inf_lat').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: Number.POSITIVE_INFINITY, longitude: 120.9 })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_neg_inf_lat').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: Number.NEGATIVE_INFINITY, longitude: 120.9 })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_pos_inf_lng').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 14.8, longitude: Number.POSITIVE_INFINITY })
      )
    );
    await assertFails(
      userADb.collection('emergency_events').doc('event_neg_inf_lng').set(
        getValidEmergencyEventWithoutCoords('user_a', { latitude: 14.8, longitude: Number.NEGATIVE_INFINITY })
      )
    );
  });

  test('Emergency events without coordinates still enforce authentication, ownership, required keys, and strict key allowlist', async () => {
    const unauthDb = testEnv.unauthenticatedContext().firestore();
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const userBDb = testEnv.authenticatedContext('user_b').firestore();

    // Unauthenticated create without coordinates rejected
    await assertFails(
      unauthDb.collection('emergency_events').doc('event_unauth_nocoords').set(
        getValidEmergencyEventWithoutCoords('user_a')
      )
    );
    // Cross-user spoofed userId without coordinates rejected
    await assertFails(
      userBDb.collection('emergency_events').doc('event_spoof_nocoords').set(
        getValidEmergencyEventWithoutCoords('user_a')
      )
    );
    // Unexpected extra field rejected
    await assertFails(
      userADb.collection('emergency_events').doc('event_extra_field').set(
        getValidEmergencyEventWithoutCoords('user_a', { locationError: 'GPS Disabled' })
      )
    );
    // Missing required non-coordinate key (emergencyType) rejected
    const missingRequired = getValidEmergencyEventWithoutCoords('user_a');
    delete missingRequired.emergencyType;
    await assertFails(
      userADb.collection('emergency_events').doc('event_missing_req').set(missingRequired)
    );
  });

  // --------------------------------------------------------------------------
  // 6. QUERY SCOPING & COLLECTION READS
  // --------------------------------------------------------------------------
  test('User A CAN query trips filtered by their own userId', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    await userADb.collection('trips').doc('trip_a1').set(getValidTrip('user_a'));

    const query = userADb.collection('trips').where('userId', '==', 'user_a');
    await assertSucceeds(query.get());
  });

  test('User A CANNOT query all trips without userId equality filter', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    await userADb.collection('trips').doc('trip_a1').set(getValidTrip('user_a'));

    const globalQuery = userADb.collection('trips');
    await assertFails(globalQuery.get());
  });

  // --------------------------------------------------------------------------
  // 7. DELETION VERIFICATIONS
  // --------------------------------------------------------------------------
  const valid36CharRefId = 'REF-3F05B702050BEC13FC1A73CBC55A3CE0';

  function getValidDeletionVerification(userId, refId = valid36CharRefId) {
    const createdAt = new Date();
    const expiresAt = new Date(createdAt.getTime() + 24 * 60 * 60 * 1000); // Exactly 24 hours
    return {
      userId: userId,
      referenceId: refId,
      createdAt: createdAt,
      expiresAt: expiresAt,
      status: 'pending',
    };
  }

  test('User A CAN create and read their own valid deletion verification reference', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const refDoc = userADb.collection('deletion_verifications').doc(valid36CharRefId);

    await assertSucceeds(refDoc.set(getValidDeletionVerification('user_a', valid36CharRefId)));
    await assertSucceeds(refDoc.get());
  });

  test('Short, non-hex, or malformed reference IDs are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();

    // Short ID
    await assertFails(
      userADb.collection('deletion_verifications').doc('REF-SHORT').set(getValidDeletionVerification('user_a', 'REF-SHORT'))
    );
    // Lowercase or invalid char
    const invalidCharId = 'REF-3f05b702050bec13fc1a73cbc55a3ce0';
    await assertFails(
      userADb.collection('deletion_verifications').doc(invalidCharId).set(getValidDeletionVerification('user_a', invalidCharId))
    );
    // Wrong prefix
    const wrongPrefixId = 'ABC-3F05B702050BEC13FC1A73CBC55A3CE0';
    await assertFails(
      userADb.collection('deletion_verifications').doc(wrongPrefixId).set(getValidDeletionVerification('user_a', wrongPrefixId))
    );
  });

  test('Future-dated or backdated createdAt timestamps are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();

    // Backdated createdAt (5 days ago)
    const backdatedCreatedAt = new Date(Date.now() - 5 * 24 * 60 * 60 * 1000);
    const backdatedRef = {
      userId: 'user_a',
      referenceId: valid36CharRefId,
      createdAt: backdatedCreatedAt,
      expiresAt: new Date(backdatedCreatedAt.getTime() + 24 * 60 * 60 * 1000),
      status: 'pending',
    };
    await assertFails(userADb.collection('deletion_verifications').doc(valid36CharRefId).set(backdatedRef));

    // Future-dated createdAt (5 days in future)
    const futureCreatedAt = new Date(Date.now() + 5 * 24 * 60 * 60 * 1000);
    const futureRef = {
      userId: 'user_a',
      referenceId: valid36CharRefId,
      createdAt: futureCreatedAt,
      expiresAt: new Date(futureCreatedAt.getTime() + 24 * 60 * 60 * 1000),
      status: 'pending',
    };
    await assertFails(userADb.collection('deletion_verifications').doc(valid36CharRefId).set(futureRef));
  });

  test('Excessive or invalid expiration periods are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const createdAt = new Date();
    const excessiveExpiresAt = new Date(createdAt.getTime() + 48 * 60 * 60 * 1000); // 48 hours!

    const invalidRef = {
      userId: 'user_a',
      referenceId: valid36CharRefId,
      createdAt: createdAt,
      expiresAt: excessiveExpiresAt,
      status: 'pending',
    };

    await assertFails(userADb.collection('deletion_verifications').doc(valid36CharRefId).set(invalidRef));
  });

  test('Unauthenticated users CANNOT create or read deletion verification references', async () => {
    const unauthDb = testEnv.unauthenticatedContext().firestore();
    await assertFails(unauthDb.collection('deletion_verifications').doc(valid36CharRefId).get());
    await assertFails(
      unauthDb.collection('deletion_verifications').doc(valid36CharRefId).set(getValidDeletionVerification('user_a'))
    );
  });

  test('User B CANNOT create a deletion verification reference claiming User A\'s userId', async () => {
    const userBDb = testEnv.authenticatedContext('user_b').firestore();
    const spoofedRef = getValidDeletionVerification('user_a');

    await assertFails(userBDb.collection('deletion_verifications').doc(valid36CharRefId).set(spoofedRef));
  });

  test('User B CANNOT read User A\'s deletion verification reference', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    await userADb.collection('deletion_verifications').doc(valid36CharRefId).set(getValidDeletionVerification('user_a'));

    const userBDb = testEnv.authenticatedContext('user_b').firestore();
    await assertFails(userBDb.collection('deletion_verifications').doc(valid36CharRefId).get());
  });

  test('Deletion verification references missing required fields or containing extra fields are REJECTED', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    // Extra field
    const extraFieldRef = {
      ...getValidDeletionVerification('user_a'),
      hackedStatus: 'approved',
    };
    await assertFails(userADb.collection('deletion_verifications').doc(valid36CharRefId).set(extraFieldRef));

    // Missing required field (status)
    const missingFieldRef = {
      userId: 'user_a',
      referenceId: valid36CharRefId,
      createdAt: new Date(),
      expiresAt: new Date(Date.now() + 24 * 60 * 60 * 1000),
    };
    await assertFails(userADb.collection('deletion_verifications').doc(valid36CharRefId).set(missingFieldRef));
  });

  test('Clients CANNOT update or delete deletion verification references', async () => {
    const userADb = testEnv.authenticatedContext('user_a').firestore();
    const refDoc = userADb.collection('deletion_verifications').doc(valid36CharRefId);
    await refDoc.set(getValidDeletionVerification('user_a'));

    // Client attempts to self-approve or complete request
    await assertFails(refDoc.set({ status: 'approved' }, { merge: true }));
    // Client attempts to delete document
    await assertFails(refDoc.delete());
  });

  // --------------------------------------------------------------------------
  // 8. STEP 4.2B — STUDENT–PARENT ACCOUNT LINKING ACCESS CONTROL
  // --------------------------------------------------------------------------
  describe('Student–Parent Account Linking Rules (students, account_links, trips, emergency_events)', () => {
    const studentUid = 'student_01';
    const activeParentUid = 'parent_active_01';
    const pendingParentUid = 'parent_pending_01';
    const rejectedParentUid = 'parent_rejected_01';
    const expiredParentUid = 'parent_expired_01';
    const unlinkedParentUid = 'parent_unlinked_01';
    const unrelatedUid = 'unrelated_user_01';

    const activePairId = 'a'.repeat(64);
    const pendingPairId = 'b'.repeat(64);
    const rejectedPairId = 'c'.repeat(64);
    const expiredPairId = 'd'.repeat(64);
    const unlinkedPairId = 'e'.repeat(64);

    async function seedLinkingFixtures({ activeParentUids = [activeParentUid], createStudentDoc = true } = {}) {
      await testEnv.withSecurityRulesDisabled(async (context) => {
        const adminDb = context.firestore();
        const now = new Date();

        if (createStudentDoc) {
          await adminDb.collection('students').doc(studentUid).set({
            studentUid,
            activeParentUids,
            updatedAt: now,
          });
        }

        await adminDb.collection('trips').doc('trip_s1').set(getValidTrip(studentUid));
        await adminDb.collection('emergency_events').doc('event_s1').set(getValidEmergencyEvent(studentUid));

        const links = [
          { pairId: activePairId, parentUid: activeParentUid, status: 'active' },
          { pairId: pendingPairId, parentUid: pendingParentUid, status: 'pending' },
          { pairId: rejectedPairId, parentUid: rejectedParentUid, status: 'rejected' },
          { pairId: expiredPairId, parentUid: expiredParentUid, status: 'expired' },
          { pairId: unlinkedPairId, parentUid: unlinkedParentUid, status: 'unlinked' },
        ];

        for (const link of links) {
          await adminDb.collection('account_links').doc(link.pairId).set({
            pairId: link.pairId,
            studentUid,
            parentUid: link.parentUid,
            status: link.status,
            attemptId: '1'.repeat(32),
            requestedAt: now,
            expiresAt: new Date(now.getTime() + 10 * 60 * 1000),
            updatedAt: now,
            approvedAt: link.status === 'active' ? now : null,
            rejectedAt: link.status === 'rejected' ? now : null,
            unlinkedAt: link.status === 'unlinked' ? now : null,
            unlinkedByUid: link.status === 'unlinked' ? studentUid : null,
          });
        }

        await adminDb.collection('linking_codes').doc('f'.repeat(64)).set({
          codeHash: 'f'.repeat(64),
          studentUid,
          status: 'active',
          createdAt: now,
          expiresAt: new Date(now.getTime() + 10 * 60 * 1000),
          failedAttempts: 0,
        });

        await adminDb.collection('linking_rate_limits').doc(`gen_uid_${studentUid}`).set({
          key: `gen_uid_${studentUid}`,
          count: 1,
          windowStart: now,
          windowExpiresAt: new Date(now.getTime() + 60 * 60 * 1000),
          updatedAt: now,
        });
      });
    }

    test('1. Student can read their own student document, trips, emergency events, and account links', async () => {
      await seedLinkingFixtures();
      const studentDb = testEnv.authenticatedContext(studentUid).firestore();

      await assertSucceeds(studentDb.collection('students').doc(studentUid).get());
      await assertSucceeds(studentDb.collection('trips').doc('trip_s1').get());
      await assertSucceeds(studentDb.collection('trips').where('userId', '==', studentUid).get());
      await assertSucceeds(studentDb.collection('emergency_events').doc('event_s1').get());
      await assertSucceeds(studentDb.collection('emergency_events').where('userId', '==', studentUid).get());
      await assertSucceeds(studentDb.collection('account_links').doc(activePairId).get());
      await assertSucceeds(studentDb.collection('account_links').where('studentUid', '==', studentUid).get());
    });

    test('2. Unlinked parent cannot read student data (including when student doc is missing)', async () => {
      await seedLinkingFixtures({ createStudentDoc: false });
      const unlinkedDb = testEnv.authenticatedContext(unlinkedParentUid).firestore();

      await assertFails(unlinkedDb.collection('students').doc(studentUid).get());
      await assertFails(unlinkedDb.collection('trips').doc('trip_s1').get());
      await assertFails(unlinkedDb.collection('trips').where('userId', '==', studentUid).get());
      await assertFails(unlinkedDb.collection('emergency_events').doc('event_s1').get());
      await assertFails(unlinkedDb.collection('emergency_events').where('userId', '==', studentUid).get());
    });

    test('3. Pending parent can read own account_link but CANNOT read student data', async () => {
      await seedLinkingFixtures();
      const pendingDb = testEnv.authenticatedContext(pendingParentUid).firestore();

      await assertSucceeds(pendingDb.collection('account_links').doc(pendingPairId).get());
      await assertSucceeds(pendingDb.collection('account_links').where('parentUid', '==', pendingParentUid).get());

      await assertFails(pendingDb.collection('students').doc(studentUid).get());
      await assertFails(pendingDb.collection('trips').doc('trip_s1').get());
      await assertFails(pendingDb.collection('trips').where('userId', '==', studentUid).get());
      await assertFails(pendingDb.collection('emergency_events').doc('event_s1').get());
      await assertFails(pendingDb.collection('emergency_events').where('userId', '==', studentUid).get());
    });

    test('4. Rejected, expired, and unlinked parents can read own account_link but CANNOT read student data', async () => {
      await seedLinkingFixtures();

      for (const [uid, pairId] of [
        [rejectedParentUid, rejectedPairId],
        [expiredParentUid, expiredPairId],
        [unlinkedParentUid, unlinkedPairId],
      ]) {
        const parentDb = testEnv.authenticatedContext(uid).firestore();
        await assertSucceeds(parentDb.collection('account_links').doc(pairId).get());
        await assertFails(parentDb.collection('students').doc(studentUid).get());
        await assertFails(parentDb.collection('trips').doc('trip_s1').get());
        await assertFails(parentDb.collection('trips').where('userId', '==', studentUid).get());
        await assertFails(parentDb.collection('emergency_events').doc('event_s1').get());
        await assertFails(parentDb.collection('emergency_events').where('userId', '==', studentUid).get());
      }
    });

    test('5 & 6. Active parent CAN read student doc, trips, and emergency events with scoped queries', async () => {
      await seedLinkingFixtures();
      const parentDb = testEnv.authenticatedContext(activeParentUid).firestore();

      await assertSucceeds(parentDb.collection('students').doc(studentUid).get());
      await assertSucceeds(
        parentDb.collection('students').where('activeParentUids', 'array-contains', activeParentUid).get()
      );
      await assertSucceeds(parentDb.collection('trips').doc('trip_s1').get());
      await assertSucceeds(parentDb.collection('trips').where('userId', '==', studentUid).get());
      await assertSucceeds(parentDb.collection('emergency_events').doc('event_s1').get());
      await assertSucceeds(parentDb.collection('emergency_events').where('userId', '==', studentUid).get());
      await assertSucceeds(parentDb.collection('account_links').doc(activePairId).get());
      await assertSucceeds(parentDb.collection('account_links').where('parentUid', '==', activeParentUid).get());
    });

    test('7. Unscoped parent queries are DENIED', async () => {
      await seedLinkingFixtures();
      const parentDb = testEnv.authenticatedContext(activeParentUid).firestore();

      await assertFails(parentDb.collection('trips').get());
      await assertFails(parentDb.collection('emergency_events').get());
      await assertFails(parentDb.collection('students').get());
      await assertFails(parentDb.collection('account_links').get());
    });

    test('8. Active parent CANNOT create, update, or delete students, trips, emergency_events, or account_links', async () => {
      await seedLinkingFixtures();
      const parentDb = testEnv.authenticatedContext(activeParentUid).firestore();

      // students
      await assertFails(parentDb.collection('students').doc(studentUid).set({ activeParentUids: [activeParentUid] }, { merge: true }));
      await assertFails(parentDb.collection('students').doc(studentUid).delete());

      // trips (claiming studentUid or modifying/deleting student's trip)
      await assertFails(parentDb.collection('trips').doc('trip_parent_new').set(getValidTrip(studentUid)));
      await assertFails(parentDb.collection('trips').doc('trip_s1').set({ status: 'arrived' }, { merge: true }));
      await assertFails(parentDb.collection('trips').doc('trip_s1').delete());

      // emergency_events
      await assertFails(parentDb.collection('emergency_events').doc('event_parent_new').set(getValidEmergencyEvent(studentUid)));
      await assertFails(parentDb.collection('emergency_events').doc('event_s1').set({ status: 'resolved' }, { merge: true }));
      await assertFails(parentDb.collection('emergency_events').doc('event_s1').delete());

      // account_links
      await assertFails(parentDb.collection('account_links').doc(activePairId).set({ status: 'unlinked' }, { merge: true }));
      await assertFails(parentDb.collection('account_links').doc(activePairId).delete());
    });

    test('9. Removing parent UID from activeParentUids immediately revokes subsequent read access', async () => {
      await seedLinkingFixtures();
      const parentDb = testEnv.authenticatedContext(activeParentUid).firestore();

      // Initially allowed
      await assertSucceeds(parentDb.collection('trips').doc('trip_s1').get());
      await assertSucceeds(parentDb.collection('emergency_events').doc('event_s1').get());

      // Simulate server-side unlinkParent removing parent from activeParentUids
      await testEnv.withSecurityRulesDisabled(async (context) => {
        await context.firestore().collection('students').doc(studentUid).update({
          activeParentUids: [],
        });
      });

      // Immediately denied
      await assertFails(parentDb.collection('students').doc(studentUid).get());
      await assertFails(parentDb.collection('trips').doc('trip_s1').get());
      await assertFails(parentDb.collection('trips').where('userId', '==', studentUid).get());
      await assertFails(parentDb.collection('emergency_events').doc('event_s1').get());
      await assertFails(parentDb.collection('emergency_events').where('userId', '==', studentUid).get());
    });

    test('10. Unrelated authenticated user CANNOT access student data or relationship documents', async () => {
      await seedLinkingFixtures();
      const unrelatedDb = testEnv.authenticatedContext(unrelatedUid).firestore();

      await assertFails(unrelatedDb.collection('students').doc(studentUid).get());
      await assertFails(unrelatedDb.collection('account_links').doc(activePairId).get());
      await assertFails(unrelatedDb.collection('account_links').where('studentUid', '==', studentUid).get());
      await assertFails(unrelatedDb.collection('trips').doc('trip_s1').get());
      await assertFails(unrelatedDb.collection('trips').where('userId', '==', studentUid).get());
      await assertFails(unrelatedDb.collection('emergency_events').doc('event_s1').get());
      await assertFails(unrelatedDb.collection('emergency_events').where('userId', '==', studentUid).get());
    });

    test('11. Clients CANNOT read or write linking_codes or linking_rate_limits', async () => {
      await seedLinkingFixtures();
      const studentDb = testEnv.authenticatedContext(studentUid).firestore();
      const parentDb = testEnv.authenticatedContext(activeParentUid).firestore();
      const unauthDb = testEnv.unauthenticatedContext().firestore();

      for (const dbCtx of [studentDb, parentDb, unauthDb]) {
        await assertFails(dbCtx.collection('linking_codes').doc('f'.repeat(64)).get());
        await assertFails(dbCtx.collection('linking_codes').get());
        await assertFails(dbCtx.collection('linking_codes').doc('1'.repeat(64)).set({ status: 'active' }));
        await assertFails(dbCtx.collection('linking_codes').doc('f'.repeat(64)).delete());

        await assertFails(dbCtx.collection('linking_rate_limits').doc(`gen_uid_${studentUid}`).get());
        await assertFails(dbCtx.collection('linking_rate_limits').get());
        await assertFails(dbCtx.collection('linking_rate_limits').doc(`gen_uid_${studentUid}`).set({ count: 0 }));
        await assertFails(dbCtx.collection('linking_rate_limits').doc(`gen_uid_${studentUid}`).delete());
      }
    });

    test('12. Students CANNOT self-modify activeParentUids or write students/account_links directly', async () => {
      await seedLinkingFixtures();
      const studentDb = testEnv.authenticatedContext(studentUid).firestore();

      await assertFails(
        studentDb.collection('students').doc(studentUid).set({ activeParentUids: [studentUid] }, { merge: true })
      );
      await assertFails(
        studentDb.collection('students').doc(studentUid).update({ activeParentUids: [pendingParentUid] })
      );
      await assertFails(studentDb.collection('students').doc(studentUid).delete());

      await assertFails(
        studentDb.collection('account_links').doc(pendingPairId).set({ status: 'active' }, { merge: true })
      );
      await assertFails(
        studentDb.collection('account_links').doc('9'.repeat(64)).set({
          pairId: '9'.repeat(64),
          studentUid,
          parentUid: unrelatedUid,
          status: 'active',
        })
      );
      await assertFails(studentDb.collection('account_links').doc(activePairId).delete());
    });

    test('13. Active parent CANNOT read student deletion_verifications', async () => {
      await seedLinkingFixtures();
      const studentDb = testEnv.authenticatedContext(studentUid).firestore();
      await assertSucceeds(
        studentDb.collection('deletion_verifications').doc(valid36CharRefId).set(getValidDeletionVerification(studentUid))
      );

      const parentDb = testEnv.authenticatedContext(activeParentUid).firestore();
      await assertFails(parentDb.collection('deletion_verifications').doc(valid36CharRefId).get());
    });

    // ------------------------------------------------------------------------
    // Step 4.2C.2B.2 — Student & Parent Profile Security Rules
    // ------------------------------------------------------------------------
    test('14. Student can read own profile and CANNOT read another student profile', async () => {
      await testEnv.withSecurityRulesDisabled(async (context) => {
        const adminDb = context.firestore();
        await adminDb.collection('students').doc(studentUid).set({
          studentUid,
          fullName: 'Juan Dela Cruz',
          campus: 'PUP Santa Maria',
          activeParentUids: [activeParentUid],
          createdAt: new Date(),
          updatedAt: new Date(),
        });
        await adminDb.collection('students').doc('other_student_uid').set({
          studentUid: 'other_student_uid',
          fullName: 'Other Student',
          campus: 'PUP Santa Maria',
          activeParentUids: [],
          createdAt: new Date(),
          updatedAt: new Date(),
        });
      });

      const studentDb = testEnv.authenticatedContext(studentUid).firestore();
      await assertSucceeds(studentDb.collection('students').doc(studentUid).get());
      await assertFails(studentDb.collection('students').doc('other_student_uid').get());
    });

    test('15. Parent can read own profile, CANNOT read another parent profile, and CANNOT list parents', async () => {
      await testEnv.withSecurityRulesDisabled(async (context) => {
        const adminDb = context.firestore();
        await adminDb.collection('parents').doc(activeParentUid).set({
          parentUid: activeParentUid,
          fullName: 'Elena Reyes',
          relationship: 'Parent',
          createdAt: new Date(),
          updatedAt: new Date(),
        });
        await adminDb.collection('parents').doc(pendingParentUid).set({
          parentUid: pendingParentUid,
          fullName: 'Other Parent',
          relationship: 'Guardian',
          createdAt: new Date(),
          updatedAt: new Date(),
        });
      });

      const parentDb = testEnv.authenticatedContext(activeParentUid).firestore();
      const studentDb = testEnv.authenticatedContext(studentUid).firestore();
      const unauthDb = testEnv.unauthenticatedContext().firestore();

      // Owner can read own profile
      await assertSucceeds(parentDb.collection('parents').doc(activeParentUid).get());

      // Cannot read another parent's profile
      await assertFails(parentDb.collection('parents').doc(pendingParentUid).get());
      await assertFails(studentDb.collection('parents').doc(activeParentUid).get());
      await assertFails(unauthDb.collection('parents').doc(activeParentUid).get());

      // Listing parents is strictly denied for everyone
      await assertFails(parentDb.collection('parents').get());
      await assertFails(parentDb.collection('parents').where('parentUid', '==', activeParentUid).get());
      await assertFails(studentDb.collection('parents').get());
      await assertFails(unauthDb.collection('parents').get());
    });

    test('16. Clients CANNOT directly create, update, or delete parents or students profiles', async () => {
      await testEnv.withSecurityRulesDisabled(async (context) => {
        const adminDb = context.firestore();
        await adminDb.collection('parents').doc(activeParentUid).set({
          parentUid: activeParentUid,
          fullName: 'Elena Reyes',
          relationship: 'Parent',
          createdAt: new Date(),
          updatedAt: new Date(),
        });
      });

      const parentDb = testEnv.authenticatedContext(activeParentUid).firestore();
      const studentDb = testEnv.authenticatedContext(studentUid).firestore();
      const unauthDb = testEnv.unauthenticatedContext().firestore();

      // Direct writes to parents denied for owner, student, and unauthenticated
      await assertFails(
        parentDb.collection('parents').doc('new_parent_uid').set({
          parentUid: 'new_parent_uid',
          fullName: 'Spoofed Parent',
        })
      );
      await assertFails(
        parentDb.collection('parents').doc(activeParentUid).update({ fullName: 'Client Edited' })
      );
      await assertFails(parentDb.collection('parents').doc(activeParentUid).delete());
      await assertFails(
        studentDb.collection('parents').doc(studentUid).set({
          parentUid: studentUid,
          fullName: 'Student Spoof',
        })
      );
      await assertFails(
        unauthDb.collection('parents').doc(activeParentUid).set({ fullName: 'Unauth' })
      );

      // Direct profile writes to students denied
      await assertFails(
        studentDb.collection('students').doc(studentUid).set({
          studentUid,
          fullName: 'Client Edited',
          activeParentUids: [],
        })
      );
    });
  });
});
