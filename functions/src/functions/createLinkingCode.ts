import { DocumentReference, getFirestore, Timestamp } from "firebase-admin/firestore";
import { onCall } from "firebase-functions/v2/https";
import {
  COLLECTIONS,
  getCallableOptions,
  getLinkingCodeHmacSecret,
  LINKING_CODE_HMAC_SECRET,
  SECURITY_LIMITS,
} from "../config";
import { CreateLinkingCodeResponse, LinkingCodeDocument } from "../types";
import { generateSixDigitCode, hashLinkingCode } from "../utils/crypto";
import {
  buildIncrementedRateLimit,
  getRateLimitRef,
  isRateLimitExceeded,
  studentGenerationBucketKey,
} from "../utils/rateLimit";
import { runOutcomeTransaction } from "../utils/transactions";
import { requireAuthenticatedUid } from "../utils/validation";

export const createLinkingCode = onCall(
  getCallableOptions([LINKING_CODE_HMAC_SECRET]),
  async (request): Promise<CreateLinkingCodeResponse> => {
    const studentUid = requireAuthenticatedUid(request);
    const linkingCodeSecret = getLinkingCodeHmacSecret();
    const db = getFirestore();

    const genBucketKey = studentGenerationBucketKey(studentUid);
    const genRateRef = getRateLimitRef(db, genBucketKey);

    return runOutcomeTransaction<CreateLinkingCodeResponse>(db, async (tx) => {
      const nowMs = Date.now();
      const now = Timestamp.fromMillis(nowMs);

      const genRateSnap = await tx.get(genRateRef);
      if (
        isRateLimitExceeded(
          genRateSnap,
          nowMs,
          SECURITY_LIMITS.MAX_GENERATIONS_PER_STUDENT_WINDOW
        )
      ) {
        return {
          ok: false,
          code: "resource-exhausted",
          message: "Too many linking codes generated. Please try again later.",
        };
      }

      let selectedCode: string | null = null;
      let selectedCodeHash: string | null = null;
      let selectedCodeRef: DocumentReference<LinkingCodeDocument> | null = null;

      for (let attempt = 0; attempt < SECURITY_LIMITS.MAX_CODE_GENERATION_RETRIES; attempt++) {
        const candidateCode = generateSixDigitCode();
        const candidateHash = hashLinkingCode(candidateCode, linkingCodeSecret);
        const candidateRef = db
          .collection(COLLECTIONS.LINKING_CODES)
          .doc(candidateHash) as DocumentReference<LinkingCodeDocument>;

        const existingSnap = await tx.get(candidateRef);
        if (!existingSnap.exists) {
          selectedCode = candidateCode;
          selectedCodeHash = candidateHash;
          selectedCodeRef = candidateRef;
          break;
        }
      }

      if (!selectedCode || !selectedCodeHash || !selectedCodeRef) {
        return {
          ok: false,
          code: "aborted",
          message: "Could not generate a unique linking code. Please try again.",
        };
      }

      const expiresAt = Timestamp.fromMillis(nowMs + SECURITY_LIMITS.CODE_TTL_MS);

      const codeDoc: LinkingCodeDocument = {
        codeHash: selectedCodeHash,
        studentUid,
        status: "active",
        createdAt: now,
        expiresAt,
        failedAttempts: 0,
        redeemedAt: null,
        redeemedByParentUid: null,
        attemptId: null,
      };

      const nextRateLimit = buildIncrementedRateLimit(
        genBucketKey,
        genRateSnap,
        nowMs,
        SECURITY_LIMITS.STUDENT_GENERATION_WINDOW_MS
      );

      tx.set(selectedCodeRef, codeDoc);
      tx.set(genRateRef, nextRateLimit);

      return {
        ok: true,
        data: {
          code: selectedCode,
          expiresAt: expiresAt.toMillis(),
        },
      };
    });
  }
);
