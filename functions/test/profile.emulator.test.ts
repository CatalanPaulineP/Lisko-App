import { getApps, initializeApp } from "firebase-admin/app";
import { getFirestore, Timestamp } from "firebase-admin/firestore";
import { COLLECTIONS, PROFILE_LIMITS } from "../src/config";
import {
  ApproveLinkingRequestResponse,
  CreateLinkingCodeResponse,
  RedeemLinkingCodeResponse,
  RejectLinkingRequestResponse,
  UnlinkParentResponse,
  UpsertParentProfileResponse,
  UpsertStudentProfileResponse,
} from "../src/types";

const PROJECT_ID = process.env.GCLOUD_PROJECT || "lisko-25162";
const AUTH_EMULATOR_HOST = process.env.FIREBASE_AUTH_EMULATOR_HOST || "127.0.0.1:9099";
const FIRESTORE_EMULATOR_HOST = process.env.FIRESTORE_EMULATOR_HOST || "127.0.0.1:8080";
const FUNCTIONS_EMULATOR_HOST = process.env.FUNCTIONS_EMULATOR_HOST || "127.0.0.1:5001";

process.env.FIRESTORE_EMULATOR_HOST = FIRESTORE_EMULATOR_HOST;
process.env.FIREBASE_AUTH_EMULATOR_HOST = AUTH_EMULATOR_HOST;

if (getApps().length === 0) {
  initializeApp({ projectId: PROJECT_ID });
}

const db = getFirestore();

interface AnonymousUser {
  uid: string;
  idToken: string;
}

interface CallableResult<T> {
  ok: boolean;
  httpStatus: number;
  data?: T;
  error?: { status: string; message: string };
}

async function createAnonymousUser(): Promise<AnonymousUser> {
  const url = `http://${AUTH_EMULATOR_HOST}/identitytoolkit.googleapis.com/v1/accounts:signUp?key=fake-api-key`;
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({}),
  });
  if (!res.ok) {
    throw new Error(`Failed to create anonymous user: ${res.status}`);
  }
  const json = (await res.json()) as { localId: string; idToken: string };
  return { uid: json.localId, idToken: json.idToken };
}

async function callFunction<T>(
  name: string,
  data: Record<string, unknown>,
  options?: { idToken?: string }
): Promise<CallableResult<T>> {
  const url = `http://${FUNCTIONS_EMULATOR_HOST}/${PROJECT_ID}/us-central1/${name}`;
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
  };
  if (options?.idToken) {
    headers.Authorization = `Bearer ${options.idToken}`;
  }
  const res = await fetch(url, {
    method: "POST",
    headers,
    body: JSON.stringify({ data }),
  });
  const json = (await res.json()) as {
    result?: T;
    error?: { status?: string; message?: string };
  };
  if (res.ok && json.result !== undefined) {
    return { ok: true, httpStatus: res.status, data: json.result };
  }
  return {
    ok: false,
    httpStatus: res.status,
    error: {
      status: json.error?.status || "UNKNOWN",
      message: json.error?.message || "Unknown error",
    },
  };
}

async function clearFirestoreEmulator(): Promise<void> {
  const url = `http://${FIRESTORE_EMULATOR_HOST}/emulator/v1/projects/${PROJECT_ID}/databases/(default)/documents`;
  const res = await fetch(url, { method: "DELETE" });
  if (!res.ok) {
    throw new Error(`Failed to clear Firestore emulator: ${res.status}`);
  }
}

describe("LisKo Step 4.2C.2B.2 Profile Callables Emulator Tests", () => {
  jest.setTimeout(60000);

  beforeEach(async () => {
    await clearFirestoreEmulator();
  });

  test("1. Student profile creation normalizes fullName, defaults campus, and initializes activeParentUids", async () => {
    const student = await createAnonymousUser();

    const res = await callFunction<UpsertStudentProfileResponse>(
      "upsertStudentProfile",
      { fullName: "  Juan   Dela   Cruz  " },
      { idToken: student.idToken }
    );

    expect(res.ok).toBe(true);
    expect(res.data?.studentUid).toBe(student.uid);
    expect(res.data?.fullName).toBe("Juan Dela Cruz");
    expect(res.data?.campus).toBe(PROFILE_LIMITS.DEFAULT_CAMPUS);
    expect(typeof res.data?.updatedAt).toBe("number");

    const snap = await db.collection(COLLECTIONS.STUDENTS).doc(student.uid).get();
    expect(snap.exists).toBe(true);
    expect(snap.data()?.studentUid).toBe(student.uid);
    expect(snap.data()?.fullName).toBe("Juan Dela Cruz");
    expect(snap.data()?.campus).toBe(PROFILE_LIMITS.DEFAULT_CAMPUS);
    expect(snap.data()?.activeParentUids).toEqual([]);
    expect(snap.data()?.createdAt).toBeInstanceOf(Timestamp);
    expect(snap.data()?.updatedAt).toBeInstanceOf(Timestamp);
  });

  test("2. Student profile update preserves createdAt, campus, and activeParentUids while linked", async () => {
    const student = await createAnonymousUser();
    const parent = await createAnonymousUser();

    // Create initial student profile
    const createRes = await callFunction<UpsertStudentProfileResponse>(
      "upsertStudentProfile",
      { fullName: "Maria Clara", campus: "PUP Santa Maria" },
      { idToken: student.idToken }
    );
    expect(createRes.ok).toBe(true);
    const initialSnap = await db.collection(COLLECTIONS.STUDENTS).doc(student.uid).get();
    const initialCreatedAt = initialSnap.data()?.createdAt as Timestamp;

    // Link an active parent
    const codeRes = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken }
    );
    expect(codeRes.ok).toBe(true);
    const redeemRes = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: codeRes.data!.code },
      { idToken: parent.idToken }
    );
    expect(redeemRes.ok).toBe(true);
    const approveRes = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: redeemRes.data!.pairId, attemptId: redeemRes.data!.attemptId },
      { idToken: student.idToken }
    );
    expect(approveRes.ok).toBe(true);

    // Update student fullName (without passing campus)
    const updateRes = await callFunction<UpsertStudentProfileResponse>(
      "upsertStudentProfile",
      { fullName: "María Clara de los Santos" },
      { idToken: student.idToken }
    );
    expect(updateRes.ok).toBe(true);
    expect(updateRes.data?.fullName).toBe("María Clara de los Santos");
    expect(updateRes.data?.campus).toBe("PUP Santa Maria");

    const updatedSnap = await db.collection(COLLECTIONS.STUDENTS).doc(student.uid).get();
    expect(updatedSnap.data()?.fullName).toBe("María Clara de los Santos");
    expect(updatedSnap.data()?.activeParentUids).toEqual([parent.uid]);
    expect((updatedSnap.data()?.createdAt as Timestamp).toMillis()).toBe(
      initialCreatedAt.toMillis()
    );
    expect((updatedSnap.data()?.updatedAt as Timestamp).toMillis()).toBeGreaterThanOrEqual(
      initialCreatedAt.toMillis()
    );
  });

  test("3. Parent profile creation and update preserve createdAt and handle relationship", async () => {
    const parent = await createAnonymousUser();

    const createRes = await callFunction<UpsertParentProfileResponse>(
      "upsertParentProfile",
      { fullName: "  Elena   Reyes ", relationship: "Parent" },
      { idToken: parent.idToken }
    );
    expect(createRes.ok).toBe(true);
    expect(createRes.data?.parentUid).toBe(parent.uid);
    expect(createRes.data?.fullName).toBe("Elena Reyes");
    expect(createRes.data?.relationship).toBe("Parent");

    const initialSnap = await db.collection(COLLECTIONS.PARENTS).doc(parent.uid).get();
    expect(initialSnap.exists).toBe(true);
    const initialCreatedAt = initialSnap.data()?.createdAt as Timestamp;

    // Update name & relationship to Guardian
    const updateRes = await callFunction<UpsertParentProfileResponse>(
      "upsertParentProfile",
      { fullName: "Elena R. Santos", relationship: "Guardian" },
      { idToken: parent.idToken }
    );
    expect(updateRes.ok).toBe(true);
    expect(updateRes.data?.fullName).toBe("Elena R. Santos");
    expect(updateRes.data?.relationship).toBe("Guardian");

    const updatedSnap = await db.collection(COLLECTIONS.PARENTS).doc(parent.uid).get();
    expect(updatedSnap.data()?.fullName).toBe("Elena R. Santos");
    expect(updatedSnap.data()?.relationship).toBe("Guardian");
    expect((updatedSnap.data()?.createdAt as Timestamp).toMillis()).toBe(
      initialCreatedAt.toMillis()
    );
  });

  test("4. Unauthenticated callers are rejected for both profile callables", async () => {
    const studentRes = await callFunction<UpsertStudentProfileResponse>(
      "upsertStudentProfile",
      { fullName: "Juan Dela Cruz" }
    );
    expect(studentRes.ok).toBe(false);
    expect(studentRes.error?.status).toBe("UNAUTHENTICATED");

    const parentRes = await callFunction<UpsertParentProfileResponse>(
      "upsertParentProfile",
      { fullName: "Elena Reyes" }
    );
    expect(parentRes.ok).toBe(false);
    expect(parentRes.error?.status).toBe("UNAUTHENTICATED");
  });

  test("5. Client-supplied UID cannot override authenticated UID", async () => {
    const student = await createAnonymousUser();
    const victimStudent = await createAnonymousUser();
    const parent = await createAnonymousUser();
    const victimParent = await createAnonymousUser();

    const sRes = await callFunction<UpsertStudentProfileResponse>(
      "upsertStudentProfile",
      { studentUid: victimStudent.uid, fullName: "Real Student" },
      { idToken: student.idToken }
    );
    expect(sRes.ok).toBe(true);
    expect(sRes.data?.studentUid).toBe(student.uid);
    expect((await db.collection(COLLECTIONS.STUDENTS).doc(victimStudent.uid).get()).exists).toBe(
      false
    );

    const pRes = await callFunction<UpsertParentProfileResponse>(
      "upsertParentProfile",
      { parentUid: victimParent.uid, fullName: "Real Parent" },
      { idToken: parent.idToken }
    );
    expect(pRes.ok).toBe(true);
    expect(pRes.data?.parentUid).toBe(parent.uid);
    expect((await db.collection(COLLECTIONS.PARENTS).doc(victimParent.uid).get()).exists).toBe(
      false
    );
  });

  test("6. Invalid, control-char, and oversized names and invalid relationships are rejected", async () => {
    const user = await createAnonymousUser();

    const invalidNames = [
      "",
      "   ",
      "A",
      "12345",
      "---...",
      "Juan\nDela Cruz",
      "Juan\tDela Cruz",
      "Juan <script>",
      "A".repeat(81),
    ];

    for (const badName of invalidNames) {
      const sRes = await callFunction<UpsertStudentProfileResponse>(
        "upsertStudentProfile",
        { fullName: badName },
        { idToken: user.idToken }
      );
      expect(sRes.ok).toBe(false);
      expect(sRes.error?.status).toBe("INVALID_ARGUMENT");

      const pRes = await callFunction<UpsertParentProfileResponse>(
        "upsertParentProfile",
        { fullName: badName },
        { idToken: user.idToken }
      );
      expect(pRes.ok).toBe(false);
      expect(pRes.error?.status).toBe("INVALID_ARGUMENT");
    }

    for (const badRel of ["Friend", "", "Admin", 123]) {
      const pRes = await callFunction<UpsertParentProfileResponse>(
        "upsertParentProfile",
        { fullName: "Valid Name", relationship: badRel },
        { idToken: user.idToken }
      );
      expect(pRes.ok).toBe(false);
      expect(pRes.error?.status).toBe("INVALID_ARGUMENT");
    }
  });

  test("7. redeemLinkingCode snapshots parentFullName/parentRelationship without exposing student fullName, and upsertParentProfile updates pending/active links only", async () => {
    const parent = await createAnonymousUser();
    const studentPending = await createAnonymousUser();
    const studentActive = await createAnonymousUser();
    const studentRejected = await createAnonymousUser();
    const studentUnlinked = await createAnonymousUser();

    // Save profiles
    await callFunction<UpsertStudentProfileResponse>(
      "upsertStudentProfile",
      { fullName: "Secret Student Name" },
      { idToken: studentPending.idToken }
    );
    await callFunction<UpsertParentProfileResponse>(
      "upsertParentProfile",
      { fullName: "Initial Parent Name", relationship: "Parent" },
      { idToken: parent.idToken }
    );

    const makePendingLink = async (student: AnonymousUser) => {
      const codeRes = await callFunction<CreateLinkingCodeResponse>(
        "createLinkingCode",
        {},
        { idToken: student.idToken }
      );
      expect(codeRes.ok).toBe(true);
      const redeemRes = await callFunction<RedeemLinkingCodeResponse>(
        "redeemLinkingCode",
        { code: codeRes.data!.code },
        { idToken: parent.idToken }
      );
      expect(redeemRes.ok).toBe(true);
      return redeemRes.data!;
    };

    // 1) Pending link
    const pendingLink = await makePendingLink(studentPending);
    // Verify student fullName is NOT exposed in redeem response or account_links doc
    expect((pendingLink as unknown as Record<string, unknown>).studentFullName).toBeUndefined();
    const pendingSnapBefore = await db
      .collection(COLLECTIONS.ACCOUNT_LINKS)
      .doc(pendingLink.pairId)
      .get();
    expect(pendingSnapBefore.data()?.parentFullName).toBe("Initial Parent Name");
    expect(pendingSnapBefore.data()?.parentRelationship).toBe("Parent");
    expect(pendingSnapBefore.data()?.studentFullName).toBeUndefined();

    // 2) Active link
    const activeLink = await makePendingLink(studentActive);
    const approveRes = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: activeLink.pairId, attemptId: activeLink.attemptId },
      { idToken: studentActive.idToken }
    );
    expect(approveRes.ok).toBe(true);

    // 3) Rejected link
    const rejectedLink = await makePendingLink(studentRejected);
    const rejectRes = await callFunction<RejectLinkingRequestResponse>(
      "rejectLinkingRequest",
      { pairId: rejectedLink.pairId, attemptId: rejectedLink.attemptId },
      { idToken: studentRejected.idToken }
    );
    expect(rejectRes.ok).toBe(true);

    // 4) Unlinked link
    const unlinkedLink = await makePendingLink(studentUnlinked);
    await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: unlinkedLink.pairId, attemptId: unlinkedLink.attemptId },
      { idToken: studentUnlinked.idToken }
    );
    const unlinkRes = await callFunction<UnlinkParentResponse>(
      "unlinkParent",
      { pairId: unlinkedLink.pairId },
      { idToken: studentUnlinked.idToken }
    );
    expect(unlinkRes.ok).toBe(true);

    // Now parent updates their profile
    const updateRes = await callFunction<UpsertParentProfileResponse>(
      "upsertParentProfile",
      { fullName: "Updated Parent Name", relationship: "Guardian" },
      { idToken: parent.idToken }
    );
    expect(updateRes.ok).toBe(true);

    // Pending and Active links MUST be updated
    const pendingSnapAfter = await db
      .collection(COLLECTIONS.ACCOUNT_LINKS)
      .doc(pendingLink.pairId)
      .get();
    expect(pendingSnapAfter.data()?.parentFullName).toBe("Updated Parent Name");
    expect(pendingSnapAfter.data()?.parentRelationship).toBe("Guardian");

    const activeSnapAfter = await db
      .collection(COLLECTIONS.ACCOUNT_LINKS)
      .doc(activeLink.pairId)
      .get();
    expect(activeSnapAfter.data()?.parentFullName).toBe("Updated Parent Name");
    expect(activeSnapAfter.data()?.parentRelationship).toBe("Guardian");

    // Rejected and Unlinked historical links MUST remain unchanged
    const rejectedSnapAfter = await db
      .collection(COLLECTIONS.ACCOUNT_LINKS)
      .doc(rejectedLink.pairId)
      .get();
    expect(rejectedSnapAfter.data()?.parentFullName).toBe("Initial Parent Name");
    expect(rejectedSnapAfter.data()?.parentRelationship).toBe("Parent");

    const unlinkedSnapAfter = await db
      .collection(COLLECTIONS.ACCOUNT_LINKS)
      .doc(unlinkedLink.pairId)
      .get();
    expect(unlinkedSnapAfter.data()?.parentFullName).toBe("Initial Parent Name");
    expect(unlinkedSnapAfter.data()?.parentRelationship).toBe("Parent");
  });
});
