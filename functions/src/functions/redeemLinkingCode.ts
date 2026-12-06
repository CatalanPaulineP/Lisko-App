import {
  DocumentReference,
  DocumentSnapshot,
  getFirestore,
  Timestamp,
} from "firebase-admin/firestore";
import { onCall } from "firebase-functions/v2/https";
import {
  COLLECTIONS,
  getCallableOptions,
  getSeparatedHmacSecrets,
  IP_HASH_HMAC_SECRET,
  LINKING_CODE_HMAC_SECRET,
  SECURITY_LIMITS,
} from "../config";
import {
  AccountLinkDocument,
  LinkingCodeDocument,
  LinkingCodeStatus,
  ParentProfileDocument,
  RedeemLinkingCodeResponse,
} from "../types";
import {
  computePairId,
  generateAttemptId,
  hashClientIp,
  hashLinkingCode,
} from "../utils/crypto";
import {
  buildIncrementedRateLimit,
  getRateLimitRef,
  isRateLimitExceeded,
  redeemIpBucketKey,
  redeemUidBucketKey,
} from "../utils/rateLimit";
import { runOutcomeTransaction } from "../utils/transactions";
import {
  extractTrustedClientIp,
  requireAuthenticatedUid,
  validateLinkingCodeInput,
} from "../utils/validation";

export const redeemLinkingCode = onCall(
  getCallableOptions([LINKING_CODE_HMAC_SECRET, IP_HASH_HMAC_SECRET]),
  async (request): Promise<RedeemLinkingCodeResponse> => {
    const parentUid = requireAuthenticatedUid(request);
    const code = validateLinkingCodeInput(request.data);
    const { linkingCodeSecret, ipHashSecret } = getSeparatedHmacSecrets();

    // Server-side IP extraction ONLY; never read IP from request.data.
    // When no trustworthy IP is available, serverObservedIp is null and IP rate limiting is skipped.
    const serverObservedIp = extractTrustedClientIp(request);
    const ipHash = serverObservedIp ? hashClientIp(serverObservedIp, ipHashSecret) : null;
    const codeHash = hashLinkingCode(code, linkingCodeSecret);

    const db = getFirestore();
    const uidBucketKey = redeemUidBucketKey(parentUid);
    const ipBucketKey = ipHash ? redeemIpBucketKey(ipHash) : null;
    const uidRateRef = getRateLimitRef(db, uidBucketKey);
    const ipRateRef = ipBucketKey ? getRateLimitRef(db, ipBucketKey) : null;
    const codeRef = db
      .collection(COLLECTIONS.LINKING_CODES)
      .doc(codeHash) as DocumentReference<LinkingCodeDocument>;
    const parentProfileRef = db
      .collection(COLLECTIONS.PARENTS)
      .doc(parentUid) as DocumentReference<ParentProfileDocument>;

    return runOutcomeTransaction<RedeemLinkingCodeResponse>(db, async (tx) => {
      const nowMs = Date.now();
      const now = Timestamp.fromMillis(nowMs);

      // Phase 1: All Firestore reads before any writes.
      const [uidRateSnap, ipRateSnap, codeSnap, parentProfileSnap] = await Promise.all([
        tx.get(uidRateRef),
        ipRateRef ? tx.get(ipRateRef) : Promise.resolve(null),
        tx.get(codeRef),
        tx.get(parentProfileRef),
      ]);

      if (
        isRateLimitExceeded(
          uidRateSnap,
          nowMs,
          SECURITY_LIMITS.MAX_REDEEM_FAILURES_PER_UID_WINDOW
        )
      ) {
        return {
          ok: false,
          code: "resource-exhausted",
          message: "Too many failed attempts for this account. Please try again later.",
        };
      }

      if (
        ipRateSnap &&
        isRateLimitExceeded(
          ipRateSnap,
          nowMs,
          SECURITY_LIMITS.MAX_REDEEM_FAILURES_PER_IP_WINDOW
        )
      ) {
        return {
          ok: false,
          code: "resource-exhausted",
          message: "Too many failed attempts from this network. Please try again later.",
        };
      }

      const codeData = codeSnap.exists ? codeSnap.data() : undefined;
      let pairId: string | null = null;
      let linkRef: DocumentReference<AccountLinkDocument> | null = null;
      let existingLinkSnap: DocumentSnapshot<AccountLinkDocument> | null = null;

      if (codeData && codeData.studentUid && codeData.studentUid !== parentUid) {
        pairId = computePairId(codeData.studentUid, parentUid);
        linkRef = db
          .collection(COLLECTIONS.ACCOUNT_LINKS)
          .doc(pairId) as DocumentReference<AccountLinkDocument>;
        existingLinkSnap = await tx.get(linkRef);
      }

      // Helper to persist failure counters via return-then-throw transaction commit.
      const recordFailure = (markCodeExpired = false): void => {
        tx.set(
          uidRateRef,
          buildIncrementedRateLimit(
            uidBucketKey,
            uidRateSnap,
            nowMs,
            SECURITY_LIMITS.REDEEM_UID_WINDOW_MS
          )
        );
        if (ipRateRef && ipBucketKey && ipRateSnap) {
          tx.set(
            ipRateRef,
            buildIncrementedRateLimit(
              ipBucketKey,
              ipRateSnap,
              nowMs,
              SECURITY_LIMITS.REDEEM_IP_WINDOW_MS
            )
          );
        }

        if (codeSnap.exists && codeData) {
          const nextFailedAttempts =
            (typeof codeData.failedAttempts === "number" ? codeData.failedAttempts : 0) + 1;
          let nextStatus: LinkingCodeStatus = codeData.status;
          if (nextFailedAttempts >= SECURITY_LIMITS.MAX_FAILED_ATTEMPTS_PER_CODE) {
            nextStatus = "locked";
          } else if (markCodeExpired && codeData.status === "active") {
            nextStatus = "expired";
          }
          tx.update(codeRef, {
            failedAttempts: nextFailedAttempts,
            status: nextStatus,
          });
        }
      };

      // Phase 2: Validation & failure counter persistence.
      if (!codeSnap.exists || !codeData) {
        recordFailure();
        return {
          ok: false,
          code: "not-found",
          message: "Invalid or expired linking code.",
        };
      }

      if (
        codeData.status === "locked" ||
        codeData.failedAttempts >= SECURITY_LIMITS.MAX_FAILED_ATTEMPTS_PER_CODE
      ) {
        recordFailure();
        return {
          ok: false,
          code: "failed-precondition",
          message: "Linking code is locked due to too many failed attempts.",
        };
      }

      if (codeData.status === "redeemed") {
        recordFailure();
        return {
          ok: false,
          code: "failed-precondition",
          message: "Linking code has already been used.",
        };
      }

      if (codeData.status === "expired" || nowMs >= codeData.expiresAt.toMillis()) {
        recordFailure(true);
        return {
          ok: false,
          code: "failed-precondition",
          message: "Linking code has expired.",
        };
      }

      if (codeData.status !== "active") {
        recordFailure();
        return {
          ok: false,
          code: "failed-precondition",
          message: "Linking code is no longer active.",
        };
      }

      if (codeData.studentUid === parentUid) {
        recordFailure();
        return {
          ok: false,
          code: "failed-precondition",
          message: "A student cannot link to their own account.",
        };
      }

      const existingLink = existingLinkSnap?.exists ? existingLinkSnap.data() : undefined;
      if (existingLink) {
        if (existingLink.status === "active") {
          recordFailure();
          return {
            ok: false,
            code: "already-exists",
            message: "This parent account is already linked to the student.",
          };
        }
        if (
          existingLink.status === "pending" &&
          existingLink.expiresAt &&
          nowMs < existingLink.expiresAt.toMillis()
        ) {
          recordFailure();
          return {
            ok: false,
            code: "already-exists",
            message: "A pending linking request already exists for this account pair.",
          };
        }
      }

      if (!pairId || !linkRef) {
        recordFailure();
        return {
          ok: false,
          code: "internal",
          message: "Failed to resolve deterministic pair identifier.",
        };
      }

      // Phase 3: Atomic single-use redemption -> pending request (student approval still required).
      const attemptId = generateAttemptId();
      const requestExpiresAt = Timestamp.fromMillis(
        nowMs + SECURITY_LIMITS.REQUEST_APPROVAL_TTL_MS
      );

      tx.update(codeRef, {
        status: "redeemed",
        redeemedAt: now,
        redeemedByParentUid: parentUid,
        attemptId,
      });

      const parentProfileData = parentProfileSnap.exists
        ? parentProfileSnap.data()
        : undefined;
      const parentFullName =
        typeof parentProfileData?.fullName === "string" &&
        parentProfileData.fullName.trim().length > 0
          ? parentProfileData.fullName
          : null;
      const parentRelationship = parentProfileData?.relationship ?? null;

      const pendingLinkDoc: AccountLinkDocument = {
        pairId,
        studentUid: codeData.studentUid,
        parentUid,
        status: "pending",
        attemptId,
        requestedAt: now,
        expiresAt: requestExpiresAt,
        updatedAt: now,
        approvedAt: null,
        rejectedAt: null,
        unlinkedAt: null,
        unlinkedByUid: null,
        parentFullName,
        parentRelationship,
      };

      tx.set(linkRef, pendingLinkDoc);

      return {
        ok: true,
        data: {
          pairId,
          studentUid: codeData.studentUid,
          parentUid,
          attemptId,
          status: "pending",
          expiresAt: requestExpiresAt.toMillis(),
        },
      };
    });
  }
);
