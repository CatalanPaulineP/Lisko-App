import { defineSecret } from "firebase-functions/params";
import { CallableOptions, HttpsError } from "firebase-functions/v2/https";

/**
 * Separate secrets for linking-code HMAC hashing and client-IP HMAC hashing.
 * Production secrets must be provisioned in Firebase Secret Manager (out of scope for Step 4.2A).
 * Local emulator reads values from functions/.secret.local.
 */
export const LINKING_CODE_HMAC_SECRET = defineSecret("LINKING_CODE_HMAC_SECRET");
export const IP_HASH_HMAC_SECRET = defineSecret("IP_HASH_HMAC_SECRET");

export const COLLECTIONS = {
  LINKING_CODES: "linking_codes",
  ACCOUNT_LINKS: "account_links",
  STUDENTS: "students",
  PARENTS: "parents",
  RATE_LIMITS: "linking_rate_limits",
} as const;

export const PROFILE_LIMITS = {
  FULL_NAME_MIN_LENGTH: 2,
  FULL_NAME_MAX_LENGTH: 80,
  CAMPUS_MAX_LENGTH: 120,
  DEFAULT_CAMPUS: "PUP Santa Maria",
  APPROVED_RELATIONSHIPS: ["Parent", "Guardian"] as const,
} as const;

export const SECURITY_LIMITS = {
  CODE_LENGTH: 6,
  CODE_TTL_MS: 10 * 60 * 1000, // 10 minutes
  REQUEST_APPROVAL_TTL_MS: 10 * 60 * 1000, // 10 minutes
  MAX_ACTIVE_PARENTS_PER_STUDENT: 5,
  MAX_CODE_GENERATION_RETRIES: 5,
  STUDENT_GENERATION_WINDOW_MS: 60 * 60 * 1000, // 60 minutes
  MAX_GENERATIONS_PER_STUDENT_WINDOW: 5,
  REDEEM_UID_WINDOW_MS: 10 * 60 * 1000, // 10 minutes
  MAX_REDEEM_FAILURES_PER_UID_WINDOW: 5,
  REDEEM_IP_WINDOW_MS: 10 * 60 * 1000, // 10 minutes
  MAX_REDEEM_FAILURES_PER_IP_WINDOW: 15,
  MAX_FAILED_ATTEMPTS_PER_CODE: 5,
} as const;

export function isEmulatorEnvironment(): boolean {
  return process.env.FUNCTIONS_EMULATOR === "true";
}

function allowLocalEnvSecretFallback(): boolean {
  return isEmulatorEnvironment() || process.env.NODE_ENV === "test";
}

function readSecretValue(
  secret: typeof LINKING_CODE_HMAC_SECRET | typeof IP_HASH_HMAC_SECRET,
  envKey: "LINKING_CODE_HMAC_SECRET" | "IP_HASH_HMAC_SECRET"
): string {
  const fromSecretParam = secret.value();
  if (fromSecretParam) {
    return fromSecretParam;
  }
  if (allowLocalEnvSecretFallback()) {
    return process.env[envKey] || "";
  }
  return "";
}

/**
 * Shared Cloud Functions v2 callable options.
 * Enforces App Check in production; relaxes App Check only when running in the local Functions Emulator.
 */
export function getCallableOptions(
  secrets: Array<typeof LINKING_CODE_HMAC_SECRET | typeof IP_HASH_HMAC_SECRET> = []
): CallableOptions {
  return {
    enforceAppCheck: !isEmulatorEnvironment(),
    secrets,
  };
}

/**
 * Retrieves the linking-code HMAC secret for callables that only bind LINKING_CODE_HMAC_SECRET
 * (e.g., createLinkingCode). Secret separation against IP_HASH_HMAC_SECRET is enforced by
 * getSeparatedHmacSecrets() in callables that bind both secrets.
 */
export function getLinkingCodeHmacSecret(): string {
  const codeSecret = readSecretValue(LINKING_CODE_HMAC_SECRET, "LINKING_CODE_HMAC_SECRET");
  if (!codeSecret) {
    throw new HttpsError(
      "internal",
      "Server configuration error: linking code secret is not configured."
    );
  }
  return codeSecret;
}

/**
 * Retrieves both distinct secrets (used by redeemLinkingCode) and verifies separation.
 */
export function getSeparatedHmacSecrets(): {
  linkingCodeSecret: string;
  ipHashSecret: string;
} {
  const linkingCodeSecret = readSecretValue(
    LINKING_CODE_HMAC_SECRET,
    "LINKING_CODE_HMAC_SECRET"
  );
  const ipHashSecret = readSecretValue(IP_HASH_HMAC_SECRET, "IP_HASH_HMAC_SECRET");

  if (!linkingCodeSecret || !ipHashSecret) {
    throw new HttpsError(
      "internal",
      "Server configuration error: required HMAC secrets are not configured."
    );
  }

  if (linkingCodeSecret === ipHashSecret) {
    throw new HttpsError(
      "internal",
      "Server configuration error: linking code secret and IP hash secret must be distinct."
    );
  }

  return { linkingCodeSecret, ipHashSecret };
}
