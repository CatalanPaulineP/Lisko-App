import { createHash, createHmac, randomBytes, randomInt, timingSafeEqual } from "crypto";
import { SECURITY_LIMITS } from "../config";

/**
 * Generates a cryptographically secure 6-digit numeric linking code (000000–999999).
 */
export function generateSixDigitCode(): string {
  return randomInt(0, 1_000_000)
    .toString()
    .padStart(SECURITY_LIMITS.CODE_LENGTH, "0");
}

/**
 * Generates a cryptographically secure 128-bit hex attempt ID.
 */
export function generateAttemptId(): string {
  return randomBytes(16).toString("hex");
}

/**
 * Computes the deterministic SHA-256 pair ID using the approved length-prefixed canonical tuple:
 *   `${studentUid.length}:${studentUid}|${parentUid.length}:${parentUid}`
 */
export function computePairId(studentUid: string, parentUid: string): string {
  if (!studentUid || !parentUid) {
    throw new Error("Both studentUid and parentUid must be non-empty strings.");
  }
  const canonicalTuple = `${studentUid.length}:${studentUid}|${parentUid.length}:${parentUid}`;
  return createHash("sha256").update(canonicalTuple, "utf8").digest("hex");
}

/**
 * Computes HMAC-SHA256 hash of a 6-digit linking code using the dedicated linking-code secret.
 */
export function hashLinkingCode(code: string, secret: string): string {
  if (!secret) {
    throw new Error("Linking code HMAC secret must be non-empty.");
  }
  return createHmac("sha256", secret).update(code, "utf8").digest("hex");
}

/**
 * Computes HMAC-SHA256 hash of a normalized server-observed client IP using the dedicated IP-hash secret.
 */
export function hashClientIp(ip: string, secret: string): string {
  if (!secret) {
    throw new Error("IP hash HMAC secret must be non-empty.");
  }
  const normalizedIp = ip.trim().toLowerCase();
  return createHmac("sha256", secret).update(normalizedIp, "utf8").digest("hex");
}

/**
 * Constant-time string comparison to avoid timing side-channels on attempt IDs or hashes.
 */
export function safeStringEqual(a: string, b: string): boolean {
  const bufA = Buffer.from(a, "utf8");
  const bufB = Buffer.from(b, "utf8");
  if (bufA.length !== bufB.length) {
    return false;
  }
  return timingSafeEqual(bufA, bufB);
}
