import { getApps, initializeApp } from "firebase-admin/app";
import { getFirestore, Timestamp } from "firebase-admin/firestore";
import { CallableRequest } from "firebase-functions/v2/https";
import { COLLECTIONS } from "../src/config";
import { redeemLinkingCode } from "../src/functions/redeemLinkingCode";
import {
  ApproveLinkingRequestResponse,
  CreateLinkingCodeResponse,
  RedeemLinkingCodeResponse,
  RejectLinkingRequestResponse,
  UnlinkParentResponse,
} from "../src/types";
import { computePairId, hashClientIp, hashLinkingCode } from "../src/utils/crypto";

const PROJECT_ID = process.env.GCLOUD_PROJECT || "lisko-25162";
const AUTH_EMULATOR_HOST = process.env.FIREBASE_AUTH_EMULATOR_HOST || "127.0.0.1:9099";
const FIRESTORE_EMULATOR_HOST = process.env.FIRESTORE_EMULATOR_HOST || "127.0.0.1:8080";
const FUNCTIONS_EMULATOR_HOST = process.env.FUNCTIONS_EMULATOR_HOST || "127.0.0.1:5001";

const CODE_SECRET =
  process.env.LINKING_CODE_HMAC_SECRET ||
  "lisko-emulator-only-linking-code-hmac-secret-dev-2026";
const IP_SECRET =
  process.env.IP_HASH_HMAC_SECRET ||
  "lisko-emulator-only-ip-hash-hmac-secret-dev-2026";

process.env.FIRESTORE_EMULATOR_HOST = FIRESTORE_EMULATOR_HOST;
process.env.FIREBASE_AUTH_EMULATOR_HOST = AUTH_EMULATOR_HOST;
process.env.LINKING_CODE_HMAC_SECRET = CODE_SECRET;
process.env.IP_HASH_HMAC_SECRET = IP_SECRET;

if (getApps().length === 0) {
  initializeApp({ projectId: PROJECT_ID });
}

const db = getFirestore();

interface AnonymousUser {
  uid: string;
  idToken: string;
}

interface CallableErrorPayload {
  status: string;
  message: string;
}

interface CallableResult<T> {
  ok: boolean;
  httpStatus: number;
  data?: T;
  error?: CallableErrorPayload;
}

async function createAnonymousUser(): Promise<AnonymousUser> {
  const url = `http://${AUTH_EMULATOR_HOST}/identitytoolkit.googleapis.com/v1/accounts:signUp?key=fake-api-key`;
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({}),
  });
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`Failed to create anonymous user: ${res.status} ${text}`);
  }
  const json = (await res.json()) as { localId: string; idToken: string };
  return { uid: json.localId, idToken: json.idToken };
}

async function callFunction<T>(
  name: string,
  data: Record<string, unknown>,
  options?: { idToken?: string; ip?: string }
): Promise<CallableResult<T>> {
  const url = `http://${FUNCTIONS_EMULATOR_HOST}/${PROJECT_ID}/us-central1/${name}`;
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
  };
  if (options?.idToken) {
    headers.Authorization = `Bearer ${options.idToken}`;
  }
  if (options?.ip) {
    headers["x-forwarded-for"] = options.ip;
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

async function createAndRedeem(
  student: AnonymousUser,
  parent: AnonymousUser,
  ip = "198.51.100.10"
): Promise<{
  code: string;
  codeHash: string;
  redeem: RedeemLinkingCodeResponse;
}> {
  const created = await callFunction<CreateLinkingCodeResponse>(
    "createLinkingCode",
    {},
    { idToken: student.idToken, ip }
  );
  expect(created.ok).toBe(true);
  const code = created.data!.code;
  const codeHash = hashLinkingCode(code, CODE_SECRET);

  const redeemed = await callFunction<RedeemLinkingCodeResponse>(
    "redeemLinkingCode",
    { code },
    { idToken: parent.idToken, ip }
  );
  expect(redeemed.ok).toBe(true);

  return { code, codeHash, redeem: redeemed.data! };
}

describe("LisKo Step 4.2A.2 — Student-Parent Account Linking Cloud Functions (Emulator)", () => {
  beforeEach(async () => {
    await clearFirestoreEmulator();
  });

  test("1. Valid & invalid code redemption, XFF spoofing resistance, no plaintext codes/raw IPs/codeHash exposure", async () => {
    const student = await createAnonymousUser();
    const parent = await createAnonymousUser();
    const realClientIp = "203.0.113.42";
    const spoofedXffHeader = `1.1.1.1, ${realClientIp}`;

    // Invalid format rejected
    const badFormat = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: "12ab" },
      { idToken: parent.idToken, ip: spoofedXffHeader }
    );
    expect(badFormat.ok).toBe(false);
    expect(badFormat.error?.status).toBe("INVALID_ARGUMENT");

    // Non-existent 6-digit code with both spoofed data.ip and spoofed leftmost X-Forwarded-For
    const missingCode = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: "000001", ip: "9.9.9.9" },
      { idToken: parent.idToken, ip: spoofedXffHeader }
    );
    expect(missingCode.ok).toBe(false);
    expect(missingCode.error?.status).toBe("NOT_FOUND");

    // Verify rightmost IP was hashed (not leftmost spoofed 1.1.1.1, not data.ip 9.9.9.9, never "unknown")
    const realIpHash = hashClientIp(realClientIp, IP_SECRET);
    const spoofedLeftHash = hashClientIp("1.1.1.1", IP_SECRET);
    const spoofedDataHash = hashClientIp("9.9.9.9", IP_SECRET);
    const unknownHash = hashClientIp("unknown", IP_SECRET);

    const [realBucket, leftBucket, dataBucket, unknownBucket] = await Promise.all([
      db.collection(COLLECTIONS.RATE_LIMITS).doc(`redeem_ip_${realIpHash}`).get(),
      db.collection(COLLECTIONS.RATE_LIMITS).doc(`redeem_ip_${spoofedLeftHash}`).get(),
      db.collection(COLLECTIONS.RATE_LIMITS).doc(`redeem_ip_${spoofedDataHash}`).get(),
      db.collection(COLLECTIONS.RATE_LIMITS).doc(`redeem_ip_${unknownHash}`).get(),
    ]);

    expect(realBucket.exists).toBe(true);
    expect(realBucket.data()?.count).toBe(1);
    expect(JSON.stringify(realBucket.data())).not.toContain(realClientIp);
    expect(leftBucket.exists).toBe(false);
    expect(dataBucket.exists).toBe(false);
    expect(unknownBucket.exists).toBe(false);

    // Valid code creation & redemption
    const created = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken, ip: realClientIp }
    );
    expect(created.ok).toBe(true);
    expect(created.data!.code).toMatch(/^\d{6}$/);

    // Verify plaintext code is NEVER stored in Firestore
    const codeHash = hashLinkingCode(created.data!.code, CODE_SECRET);
    const codeDocSnap = await db.collection(COLLECTIONS.LINKING_CODES).doc(codeHash).get();
    expect(codeDocSnap.exists).toBe(true);
    expect(JSON.stringify(codeDocSnap.data())).not.toContain(created.data!.code);
    expect(codeDocSnap.data()?.status).toBe("active");

    // Redeem code
    const redeemed = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: created.data!.code },
      { idToken: parent.idToken, ip: realClientIp }
    );
    expect(redeemed.ok).toBe(true);
    expect(redeemed.data!.status).toBe("pending");
    expect(redeemed.data!.pairId).toBe(computePairId(student.uid, parent.uid));
    expect(redeemed.data!.attemptId).toMatch(/^[0-9a-f]{32}$/);
    expect(JSON.stringify(redeemed.data)).not.toContain("codeHash");

    // Verify account_links/{pairId} does NOT expose internal codeHash
    const linkSnap = await db
      .collection(COLLECTIONS.ACCOUNT_LINKS)
      .doc(redeemed.data!.pairId)
      .get();
    expect(linkSnap.exists).toBe(true);
    expect(linkSnap.data()).not.toHaveProperty("codeHash");

    // Student approval required before parent access (activeParentUids NOT populated yet)
    const studentSnap = await db.collection(COLLECTIONS.STUDENTS).doc(student.uid).get();
    expect(studentSnap.exists).toBe(false);
  });

  test("2. Expired and reused codes are rejected and failure counters persist", async () => {
    const student = await createAnonymousUser();
    const parentA = await createAnonymousUser();
    const parentB = await createAnonymousUser();
    const ip = "203.0.113.50";

    const createdExpired = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken, ip }
    );
    expect(createdExpired.ok).toBe(true);
    const expiredCode = createdExpired.data!.code;
    const expiredHash = hashLinkingCode(expiredCode, CODE_SECRET);

    await db
      .collection(COLLECTIONS.LINKING_CODES)
      .doc(expiredHash)
      .update({ expiresAt: Timestamp.fromMillis(Date.now() - 5000) });

    const expiredAttempt = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: expiredCode },
      { idToken: parentA.idToken, ip }
    );
    expect(expiredAttempt.ok).toBe(false);
    expect(expiredAttempt.error?.status).toBe("FAILED_PRECONDITION");

    const expiredDoc = await db.collection(COLLECTIONS.LINKING_CODES).doc(expiredHash).get();
    expect(expiredDoc.data()?.status).toBe("expired");
    expect(expiredDoc.data()?.failedAttempts).toBe(1);

    // Single-use & reused code
    const { code, codeHash } = await createAndRedeem(student, parentA, ip);
    const reuseAttempt = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code },
      { idToken: parentB.idToken, ip }
    );
    expect(reuseAttempt.ok).toBe(false);
    expect(reuseAttempt.error?.status).toBe("FAILED_PRECONDITION");

    const reusedDoc = await db.collection(COLLECTIONS.LINKING_CODES).doc(codeHash).get();
    expect(reusedDoc.data()?.status).toBe("redeemed");
    expect(reusedDoc.data()?.failedAttempts).toBe(1);
  });

  test("3. Approved UID (5/10min) & IP (15/10min) rate-limit persistence and window reset", async () => {
    const parent1 = await createAnonymousUser();
    const parent2 = await createAnonymousUser();
    const parent3 = await createAnonymousUser();
    const parent4 = await createAnonymousUser();
    const sharedIp = "198.51.100.77";
    const otherIp = "198.51.100.88";

    // Parent 1 fails 5 times -> UID limit of 5 per 10 minutes reached
    for (let i = 0; i < 5; i++) {
      const res = await callFunction<RedeemLinkingCodeResponse>(
        "redeemLinkingCode",
        { code: `99999${i}` },
        { idToken: parent1.idToken, ip: sharedIp }
      );
      expect(res.ok).toBe(false);
      expect(res.error?.status).toBe("NOT_FOUND");
    }

    const uidBucketRef = db.collection(COLLECTIONS.RATE_LIMITS).doc(`redeem_uid_${parent1.uid}`);
    const uidBucket = await uidBucketRef.get();
    expect(uidBucket.data()?.count).toBe(5);
    const uidWindowMs =
      uidBucket.data()!.windowExpiresAt.toMillis() - uidBucket.data()!.windowStart.toMillis();
    expect(uidWindowMs).toBe(10 * 60 * 1000); // 10 minutes

    // 6th attempt by parent1 is blocked with RESOURCE_EXHAUSTED
    const blockedUid = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: "999999" },
      { idToken: parent1.idToken, ip: otherIp }
    );
    expect(blockedUid.ok).toBe(false);
    expect(blockedUid.error?.status).toBe("RESOURCE_EXHAUSTED");

    // Parent 2 fails 5 times + Parent 3 fails 5 times from sharedIp -> IP counter reaches 15
    for (const p of [parent2, parent3]) {
      for (let i = 0; i < 5; i++) {
        const res = await callFunction<RedeemLinkingCodeResponse>(
          "redeemLinkingCode",
          { code: `88888${i}` },
          { idToken: p.idToken, ip: sharedIp }
        );
        expect(res.ok).toBe(false);
        expect(res.error?.status).toBe("NOT_FOUND");
      }
    }

    const ipHash = hashClientIp(sharedIp, IP_SECRET);
    const ipBucketRef = db.collection(COLLECTIONS.RATE_LIMITS).doc(`redeem_ip_${ipHash}`);
    const ipBucket = await ipBucketRef.get();
    expect(ipBucket.data()?.count).toBe(15);
    const ipWindowMs =
      ipBucket.data()!.windowExpiresAt.toMillis() - ipBucket.data()!.windowStart.toMillis();
    expect(ipWindowMs).toBe(10 * 60 * 1000); // 10 minutes

    // 16th attempt from fresh parent4 on sharedIp is blocked by IP limit
    const blockedIp = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: "777777" },
      { idToken: parent4.idToken, ip: sharedIp }
    );
    expect(blockedIp.ok).toBe(false);
    expect(blockedIp.error?.status).toBe("RESOURCE_EXHAUSTED");

    // Same parent4 from otherIp is NOT blocked by sharedIp's limit
    const unblockedOtherIp = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: "777777" },
      { idToken: parent4.idToken, ip: otherIp }
    );
    expect(unblockedOtherIp.ok).toBe(false);
    expect(unblockedOtherIp.error?.status).toBe("NOT_FOUND");

    // Rate-limit window expiration/reset for UID and IP buckets
    const past = Timestamp.fromMillis(Date.now() - 5000);
    await Promise.all([
      uidBucketRef.update({ windowExpiresAt: past }),
      ipBucketRef.update({ windowExpiresAt: past }),
    ]);

    const afterReset = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: "666666" },
      { idToken: parent1.idToken, ip: sharedIp }
    );
    expect(afterReset.ok).toBe(false);
    expect(afterReset.error?.status).toBe("NOT_FOUND"); // No longer RESOURCE_EXHAUSTED

    const [resetUidBucket, resetIpBucket] = await Promise.all([
      uidBucketRef.get(),
      ipBucketRef.get(),
    ]);
    expect(resetUidBucket.data()?.count).toBe(1);
    expect(resetIpBucket.data()?.count).toBe(1);
  });

  test("4. Missing IP skips IP rate limiting cleanly while enforcing UID and per-code limits", async () => {
    const student = await createAnonymousUser();
    const parent = await createAnonymousUser();

    const created = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken, ip: "198.51.100.5" }
    );
    expect(created.ok).toBe(true);
    const code = created.data!.code;
    const codeHash = hashLinkingCode(code, CODE_SECRET);

    // Invoke redeemLinkingCode directly with missing IP on rawRequest (5 self-link failures -> locks code + hits UID cap)
    for (let i = 0; i < 5; i++) {
      await expect(
        redeemLinkingCode.run({
          auth: { uid: student.uid, token: {} as never },
          data: { code },
          rawRequest: {} as never,
          acceptsStreaming: false,
        } as unknown as CallableRequest<unknown>)
      ).rejects.toThrow(/cannot link to their own account/i);
    }

    // Verify NO redeem_ip_* bucket was created and "unknown" was never hashed
    const rateLimitsSnap = await db.collection(COLLECTIONS.RATE_LIMITS).get();
    const ipBuckets = rateLimitsSnap.docs.filter((d) => d.id.startsWith("redeem_ip_"));
    expect(ipBuckets).toHaveLength(0);

    // UID limit (5) and per-code lock (5) were still enforced and persisted
    const uidBucket = await db
      .collection(COLLECTIONS.RATE_LIMITS)
      .doc(`redeem_uid_${student.uid}`)
      .get();
    expect(uidBucket.data()?.count).toBe(5);

    const codeDoc = await db.collection(COLLECTIONS.LINKING_CODES).doc(codeHash).get();
    expect(codeDoc.data()?.failedAttempts).toBe(5);
    expect(codeDoc.data()?.status).toBe("locked");

    // 6th call by same UID with missing IP hits UID RESOURCE_EXHAUSTED
    await expect(
      redeemLinkingCode.run({
        auth: { uid: student.uid, token: {} as never },
        data: { code: "000002" },
        rawRequest: {} as never,
        acceptsStreaming: false,
      } as unknown as CallableRequest<unknown>)
    ).rejects.toThrow(/too many failed attempts for this account/i);

    // Eligible parent also sees locked code even with missing IP
    await expect(
      redeemLinkingCode.run({
        auth: { uid: parent.uid, token: {} as never },
        data: { code },
        rawRequest: {} as never,
        acceptsStreaming: false,
      } as unknown as CallableRequest<unknown>)
    ).rejects.toThrow(/locked/i);
  });

  test("5. Per-code failure limit locks code after 5 failed attempts", async () => {
    const student = await createAnonymousUser();
    const eligibleParent = await createAnonymousUser();

    const created = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken, ip: "198.51.100.1" }
    );
    expect(created.ok).toBe(true);
    const code = created.data!.code;
    const codeHash = hashLinkingCode(code, CODE_SECRET);

    for (let i = 0; i < 5; i++) {
      const failRes = await callFunction<RedeemLinkingCodeResponse>(
        "redeemLinkingCode",
        { code },
        { idToken: student.idToken, ip: `198.51.100.${20 + i}` }
      );
      expect(failRes.ok).toBe(false);
      expect(failRes.error?.status).toBe("FAILED_PRECONDITION");
    }

    const codeDoc = await db.collection(COLLECTIONS.LINKING_CODES).doc(codeHash).get();
    expect(codeDoc.data()?.failedAttempts).toBe(5);
    expect(codeDoc.data()?.status).toBe("locked");

    const lockedRes = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code },
      { idToken: eligibleParent.idToken, ip: "198.51.100.99" }
    );
    expect(lockedRes.ok).toBe(false);
    expect(lockedRes.error?.status).toBe("FAILED_PRECONDITION");
  });

  test("6. Per-student code-generation limit (5/60min), concurrent generation, and window reset", async () => {
    const student = await createAnonymousUser();

    // 6 concurrent code generation calls -> exactly 5 succeed, 1 fails with RESOURCE_EXHAUSTED
    const results = await Promise.all(
      Array.from({ length: 6 }, () =>
        callFunction<CreateLinkingCodeResponse>(
          "createLinkingCode",
          {},
          { idToken: student.idToken }
        )
      )
    );

    const successes = results.filter((r) => r.ok);
    const failures = results.filter((r) => !r.ok);
    expect(successes).toHaveLength(5);
    expect(failures).toHaveLength(1);
    expect(failures[0].error?.status).toBe("RESOURCE_EXHAUSTED");

    const genBucketRef = db.collection(COLLECTIONS.RATE_LIMITS).doc(`gen_uid_${student.uid}`);
    const genBucket = await genBucketRef.get();
    expect(genBucket.data()?.count).toBe(5);
    const genWindowMs =
      genBucket.data()!.windowExpiresAt.toMillis() - genBucket.data()!.windowStart.toMillis();
    expect(genWindowMs).toBe(60 * 60 * 1000); // 60 minutes

    // Expire window -> next generation succeeds and resets count to 1
    await genBucketRef.update({ windowExpiresAt: Timestamp.fromMillis(Date.now() - 5000) });
    const afterReset = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken }
    );
    expect(afterReset.ok).toBe(true);
    const resetGenBucket = await genBucketRef.get();
    expect(resetGenBucket.data()?.count).toBe(1);
  });

  test("7. Duplicate pending-request prevention & concurrent redemption single-use enforcement", async () => {
    const student = await createAnonymousUser();
    const parentA = await createAnonymousUser();
    const parentB = await createAnonymousUser();
    const parentC = await createAnonymousUser();

    await createAndRedeem(student, parentA, "198.51.100.11");
    const secondCodeRes = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken }
    );
    expect(secondCodeRes.ok).toBe(true);

    const dupRedeem = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: secondCodeRes.data!.code },
      { idToken: parentA.idToken, ip: "198.51.100.12" }
    );
    expect(dupRedeem.ok).toBe(false);
    expect(dupRedeem.error?.status).toBe("ALREADY_EXISTS");

    // Concurrent redemption of a single code by two different parents
    const raceCodeRes = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken }
    );
    expect(raceCodeRes.ok).toBe(true);

    const [resB, resC] = await Promise.all([
      callFunction<RedeemLinkingCodeResponse>(
        "redeemLinkingCode",
        { code: raceCodeRes.data!.code },
        { idToken: parentB.idToken, ip: "198.51.100.13" }
      ),
      callFunction<RedeemLinkingCodeResponse>(
        "redeemLinkingCode",
        { code: raceCodeRes.data!.code },
        { idToken: parentC.idToken, ip: "198.51.100.14" }
      ),
    ]);

    expect([resB, resC].filter((r) => r.ok)).toHaveLength(1);
    expect([resB, resC].filter((r) => !r.ok)).toHaveLength(1);
  });

  test("8. Stale attempt ID rejection on approve and reject", async () => {
    const student = await createAnonymousUser();
    const parent = await createAnonymousUser();

    const first = await createAndRedeem(student, parent);
    const rejectFirst = await callFunction<RejectLinkingRequestResponse>(
      "rejectLinkingRequest",
      { pairId: first.redeem.pairId, attemptId: first.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(rejectFirst.ok).toBe(true);
    expect(rejectFirst.data!.status).toBe("rejected");

    const second = await createAndRedeem(student, parent);
    expect(second.redeem.attemptId).not.toBe(first.redeem.attemptId);

    const staleApprove = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: second.redeem.pairId, attemptId: first.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(staleApprove.ok).toBe(false);
    expect(staleApprove.error?.status).toBe("FAILED_PRECONDITION");

    const staleReject = await callFunction<RejectLinkingRequestResponse>(
      "rejectLinkingRequest",
      { pairId: second.redeem.pairId, attemptId: first.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(staleReject.ok).toBe(false);
    expect(staleReject.error?.status).toBe("FAILED_PRECONDITION");

    const validApprove = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: second.redeem.pairId, attemptId: second.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(validApprove.ok).toBe(true);
    expect(validApprove.data!.status).toBe("active");
  });

  test("9. Expired approval/rejection and re-linking after an expired pending request", async () => {
    const student = await createAnonymousUser();
    const parentA = await createAnonymousUser();
    const parentB = await createAnonymousUser();

    // Expired approval
    const reqA = await createAndRedeem(student, parentA);
    await db
      .collection(COLLECTIONS.ACCOUNT_LINKS)
      .doc(reqA.redeem.pairId)
      .update({ expiresAt: Timestamp.fromMillis(Date.now() - 5000) });

    const expiredApprove = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: reqA.redeem.pairId, attemptId: reqA.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(expiredApprove.ok).toBe(false);
    expect(expiredApprove.error?.status).toBe("FAILED_PRECONDITION");

    const docA = await db.collection(COLLECTIONS.ACCOUNT_LINKS).doc(reqA.redeem.pairId).get();
    expect(docA.data()?.status).toBe("expired");

    // Re-linking after expired pending request succeeds with a fresh attemptId
    const relinkA = await createAndRedeem(student, parentA);
    expect(relinkA.redeem.attemptId).not.toBe(reqA.redeem.attemptId);
    const approveRelinkA = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: relinkA.redeem.pairId, attemptId: relinkA.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(approveRelinkA.ok).toBe(true);
    expect(approveRelinkA.data!.status).toBe("active");

    // Expired rejection
    const reqB = await createAndRedeem(student, parentB);
    await db
      .collection(COLLECTIONS.ACCOUNT_LINKS)
      .doc(reqB.redeem.pairId)
      .update({ expiresAt: Timestamp.fromMillis(Date.now() - 5000) });

    const expiredReject = await callFunction<RejectLinkingRequestResponse>(
      "rejectLinkingRequest",
      { pairId: reqB.redeem.pairId, attemptId: reqB.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(expiredReject.ok).toBe(false);
    expect(expiredReject.error?.status).toBe("FAILED_PRECONDITION");

    const docB = await db.collection(COLLECTIONS.ACCOUNT_LINKS).doc(reqB.redeem.pairId).get();
    expect(docB.data()?.status).toBe("expired");
  });

  test("10. Five-parent limit and concurrent approvals enforce strict max 5 active parents", async () => {
    const student = await createAnonymousUser();
    const parents: AnonymousUser[] = [];
    for (let i = 0; i < 6; i++) {
      parents.push(await createAnonymousUser());
    }

    const pendingRequests: RedeemLinkingCodeResponse[] = [];
    for (let i = 0; i < 6; i++) {
      if (i === 5) {
        await db.collection(COLLECTIONS.RATE_LIMITS).doc(`gen_uid_${student.uid}`).delete();
      }
      const { redeem } = await createAndRedeem(student, parents[i], `198.51.100.${30 + i}`);
      pendingRequests.push(redeem);
    }

    for (let i = 0; i < 4; i++) {
      const approved = await callFunction<ApproveLinkingRequestResponse>(
        "approveLinkingRequest",
        { pairId: pendingRequests[i].pairId, attemptId: pendingRequests[i].attemptId },
        { idToken: student.idToken }
      );
      expect(approved.ok).toBe(true);
      expect(approved.data!.activeParentCount).toBe(i + 1);
    }

    const [approve5, approve6] = await Promise.all([
      callFunction<ApproveLinkingRequestResponse>(
        "approveLinkingRequest",
        { pairId: pendingRequests[4].pairId, attemptId: pendingRequests[4].attemptId },
        { idToken: student.idToken }
      ),
      callFunction<ApproveLinkingRequestResponse>(
        "approveLinkingRequest",
        { pairId: pendingRequests[5].pairId, attemptId: pendingRequests[5].attemptId },
        { idToken: student.idToken }
      ),
    ]);

    const okApprovals = [approve5, approve6].filter((r) => r.ok);
    const failedApprovals = [approve5, approve6].filter((r) => !r.ok);
    expect(okApprovals).toHaveLength(1);
    expect(failedApprovals).toHaveLength(1);
    expect(failedApprovals[0].error?.status).toBe("FAILED_PRECONDITION");

    const studentDoc = await db.collection(COLLECTIONS.STUDENTS).doc(student.uid).get();
    expect(studentDoc.data()?.activeParentUids).toHaveLength(5);
  });

  test("11. Bidirectional unlink, concurrent approve+unlink consistency, and re-linking after unlink", async () => {
    const student = await createAnonymousUser();
    const parentA = await createAnonymousUser();
    const parentB = await createAnonymousUser();

    // Approve parentA first, leave parentB pending
    const reqA = await createAndRedeem(student, parentA);
    const appA = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: reqA.redeem.pairId, attemptId: reqA.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(appA.ok).toBe(true);

    const reqB = await createAndRedeem(student, parentB);

    // Concurrently unlink parentA (student-initiated) and approve parentB
    const [unlinkARes, approveBRes] = await Promise.all([
      callFunction<UnlinkParentResponse>(
        "unlinkParent",
        { pairId: reqA.redeem.pairId },
        { idToken: student.idToken }
      ),
      callFunction<ApproveLinkingRequestResponse>(
        "approveLinkingRequest",
        { pairId: reqB.redeem.pairId, attemptId: reqB.redeem.attemptId },
        { idToken: student.idToken }
      ),
    ]);
    expect(unlinkARes.ok).toBe(true);
    expect(approveBRes.ok).toBe(true);

    let studentDoc = await db.collection(COLLECTIONS.STUDENTS).doc(student.uid).get();
    expect(studentDoc.data()?.activeParentUids).toEqual([parentB.uid]);

    // ParentB unlinks themselves (bidirectional unlink)
    const unlinkBRes = await callFunction<UnlinkParentResponse>(
      "unlinkParent",
      { pairId: reqB.redeem.pairId },
      { idToken: parentB.idToken }
    );
    expect(unlinkBRes.ok).toBe(true);
    expect(unlinkBRes.data!.activeParentCount).toBe(0);

    const linkBDoc = await db.collection(COLLECTIONS.ACCOUNT_LINKS).doc(reqB.redeem.pairId).get();
    expect(linkBDoc.data()?.status).toBe("unlinked");
    expect(linkBDoc.data()?.unlinkedByUid).toBe(parentB.uid);

    // Re-linking parentA after unlink succeeds with fresh attemptId and restores activeParentUids
    const relinkA = await createAndRedeem(student, parentA);
    expect(relinkA.redeem.attemptId).not.toBe(reqA.redeem.attemptId);
    const approveRelinkA = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: relinkA.redeem.pairId, attemptId: relinkA.redeem.attemptId },
      { idToken: student.idToken }
    );
    expect(approveRelinkA.ok).toBe(true);

    studentDoc = await db.collection(COLLECTIONS.STUDENTS).doc(student.uid).get();
    expect(studentDoc.data()?.activeParentUids).toEqual([parentA.uid]);
  });

  test("12. Unauthorized access, self-link prevention, and pairId integrity on reject/unlink", async () => {
    const student = await createAnonymousUser();
    const parent = await createAnonymousUser();
    const outsider = await createAnonymousUser();

    const dummyPairId = computePairId(student.uid, parent.uid);
    const dummyAttemptId = "0123456789abcdef0123456789abcdef";

    for (const [fnName, payload] of [
      ["createLinkingCode", {}],
      ["redeemLinkingCode", { code: "123456" }],
      ["approveLinkingRequest", { pairId: dummyPairId, attemptId: dummyAttemptId }],
      ["rejectLinkingRequest", { pairId: dummyPairId, attemptId: dummyAttemptId }],
      ["unlinkParent", { pairId: dummyPairId }],
    ] as const) {
      const unauthRes = await callFunction(fnName, payload);
      expect(unauthRes.ok).toBe(false);
      expect(unauthRes.error?.status).toBe("UNAUTHENTICATED");
    }

    // Self-link prevention
    const created = await callFunction<CreateLinkingCodeResponse>(
      "createLinkingCode",
      {},
      { idToken: student.idToken }
    );
    expect(created.ok).toBe(true);
    const selfRedeem = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: created.data!.code },
      { idToken: student.idToken }
    );
    expect(selfRedeem.ok).toBe(false);
    expect(selfRedeem.error?.status).toBe("FAILED_PRECONDITION");

    // Valid redemption by parent
    const redeemed = await callFunction<RedeemLinkingCodeResponse>(
      "redeemLinkingCode",
      { code: created.data!.code },
      { idToken: parent.idToken }
    );
    expect(redeemed.ok).toBe(true);

    // Parent cannot self-approve or reject
    const parentApprove = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: redeemed.data!.pairId, attemptId: redeemed.data!.attemptId },
      { idToken: parent.idToken }
    );
    expect(parentApprove.ok).toBe(false);
    expect(parentApprove.error?.status).toBe("PERMISSION_DENIED");

    const parentReject = await callFunction<RejectLinkingRequestResponse>(
      "rejectLinkingRequest",
      { pairId: redeemed.data!.pairId, attemptId: redeemed.data!.attemptId },
      { idToken: parent.idToken }
    );
    expect(parentReject.ok).toBe(false);
    expect(parentReject.error?.status).toBe("PERMISSION_DENIED");

    // Outsider cannot approve or unlink
    const outsiderApprove = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: redeemed.data!.pairId, attemptId: redeemed.data!.attemptId },
      { idToken: outsider.idToken }
    );
    expect(outsiderApprove.ok).toBe(false);
    expect(outsiderApprove.error?.status).toBe("PERMISSION_DENIED");

    const validApprove = await callFunction<ApproveLinkingRequestResponse>(
      "approveLinkingRequest",
      { pairId: redeemed.data!.pairId, attemptId: redeemed.data!.attemptId },
      { idToken: student.idToken }
    );
    expect(validApprove.ok).toBe(true);

    const outsiderUnlink = await callFunction<UnlinkParentResponse>(
      "unlinkParent",
      { pairId: redeemed.data!.pairId },
      { idToken: outsider.idToken }
    );
    expect(outsiderUnlink.ok).toBe(false);
    expect(outsiderUnlink.error?.status).toBe("PERMISSION_DENIED");

    // Pair ID integrity verification on rejectLinkingRequest and unlinkParent
    const tamperedPairId = computePairId(student.uid, outsider.uid);
    await db.collection(COLLECTIONS.ACCOUNT_LINKS).doc(tamperedPairId).set({
      pairId: tamperedPairId,
      studentUid: student.uid,
      parentUid: parent.uid, // mismatched against tamperedPairId!
      status: "pending",
      attemptId: dummyAttemptId,
      requestedAt: Timestamp.now(),
      expiresAt: Timestamp.fromMillis(Date.now() + 60_000),
      updatedAt: Timestamp.now(),
      approvedAt: null,
      rejectedAt: null,
      unlinkedAt: null,
      unlinkedByUid: null,
    });

    const tamperedReject = await callFunction<RejectLinkingRequestResponse>(
      "rejectLinkingRequest",
      { pairId: tamperedPairId, attemptId: dummyAttemptId },
      { idToken: student.idToken }
    );
    expect(tamperedReject.ok).toBe(false);
    expect(tamperedReject.error?.status).toBe("FAILED_PRECONDITION");

    await db.collection(COLLECTIONS.ACCOUNT_LINKS).doc(tamperedPairId).update({ status: "active" });
    const tamperedUnlink = await callFunction<UnlinkParentResponse>(
      "unlinkParent",
      { pairId: tamperedPairId },
      { idToken: student.idToken }
    );
    expect(tamperedUnlink.ok).toBe(false);
    expect(tamperedUnlink.error?.status).toBe("FAILED_PRECONDITION");
  });
});
