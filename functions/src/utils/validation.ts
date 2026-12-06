import { isIP } from "net";
import { CallableRequest, HttpsError } from "firebase-functions/v2/https";
import { PROFILE_LIMITS } from "../config";
import { ParentRelationship } from "../types";

const SIX_DIGIT_CODE_REGEX = /^\d{6}$/;
const PAIR_ID_REGEX = /^[0-9a-f]{64}$/;
const ATTEMPT_ID_REGEX = /^[0-9a-f]{32}$/;
// eslint-disable-next-line no-control-regex
const CONTROL_CHAR_REGEX = /[\u0000-\u001F\u007F-\u009F]/;
const HAS_UNICODE_LETTER_REGEX = /\p{L}/u;
const VALID_FULL_NAME_REGEX = /^[\p{L} '.-]+$/u;

/**
 * Enforces Firebase Authentication (Anonymous Auth UID) on every callable function.
 */
export function requireAuthenticatedUid(request: CallableRequest<unknown>): string {
  const uid = request.auth?.uid;
  if (typeof uid !== "string" || uid.trim().length === 0) {
    throw new HttpsError(
      "unauthenticated",
      "Authentication is required to perform this action."
    );
  }
  return uid;
}

function asRecord(data: unknown): Record<string, unknown> {
  if (data === null || typeof data !== "object" || Array.isArray(data)) {
    throw new HttpsError("invalid-argument", "Request payload must be an object.");
  }
  return data as Record<string, unknown>;
}

/**
 * Validates a 6-digit linking code input string.
 */
export function validateLinkingCodeInput(data: unknown): string {
  const payload = asRecord(data);
  const rawCode = payload.code;
  if (typeof rawCode !== "string") {
    throw new HttpsError("invalid-argument", "A 6-digit linking code string is required.");
  }
  const trimmed = rawCode.trim();
  if (!SIX_DIGIT_CODE_REGEX.test(trimmed)) {
    throw new HttpsError("invalid-argument", "Linking code must be exactly 6 numeric digits.");
  }
  return trimmed;
}

/**
 * Validates a SHA-256 hex pairId input string.
 */
export function validatePairIdInput(data: unknown): string {
  const payload = asRecord(data);
  const rawPairId = payload.pairId;
  if (typeof rawPairId !== "string") {
    throw new HttpsError("invalid-argument", "A valid pairId string is required.");
  }
  const trimmed = rawPairId.trim().toLowerCase();
  if (!PAIR_ID_REGEX.test(trimmed)) {
    throw new HttpsError("invalid-argument", "Invalid pairId format.");
  }
  return trimmed;
}

/**
 * Validates an attemptId input string.
 */
export function validateAttemptIdInput(data: unknown): string {
  const payload = asRecord(data);
  const rawAttemptId = payload.attemptId;
  if (typeof rawAttemptId !== "string") {
    throw new HttpsError("invalid-argument", "A valid attemptId string is required.");
  }
  const trimmed = rawAttemptId.trim().toLowerCase();
  if (!ATTEMPT_ID_REGEX.test(trimmed)) {
    throw new HttpsError("invalid-argument", "Invalid attemptId format.");
  }
  return trimmed;
}

/**
 * Validates and normalizes a Student or Parent Full Name input.
 * - Rejects control characters.
 * - Trims leading/trailing spaces and collapses internal whitespace.
 * - Enforces length [2, 80], at least one Unicode letter, and allowed characters only.
 */
export function validateFullNameInput(data: unknown): string {
  const payload = asRecord(data);
  const rawName = payload.fullName;
  if (typeof rawName !== "string") {
    throw new HttpsError("invalid-argument", "A fullName string is required.");
  }
  if (CONTROL_CHAR_REGEX.test(rawName)) {
    throw new HttpsError("invalid-argument", "Full name contains invalid control characters.");
  }
  const normalized = rawName.trim().replace(/\s+/g, " ");
  if (normalized.length < PROFILE_LIMITS.FULL_NAME_MIN_LENGTH) {
    throw new HttpsError(
      "invalid-argument",
      `Full name must be at least ${PROFILE_LIMITS.FULL_NAME_MIN_LENGTH} characters.`
    );
  }
  if (normalized.length > PROFILE_LIMITS.FULL_NAME_MAX_LENGTH) {
    throw new HttpsError(
      "invalid-argument",
      `Full name must be at most ${PROFILE_LIMITS.FULL_NAME_MAX_LENGTH} characters.`
    );
  }
  if (!HAS_UNICODE_LETTER_REGEX.test(normalized)) {
    throw new HttpsError("invalid-argument", "Full name must contain at least one letter.");
  }
  if (!VALID_FULL_NAME_REGEX.test(normalized)) {
    throw new HttpsError(
      "invalid-argument",
      "Full name may only contain letters, spaces, apostrophes, hyphens, and periods."
    );
  }
  return normalized;
}

/**
 * Validates an optional campus string input. Returns undefined when omitted or null.
 */
export function validateCampusInput(data: unknown): string | undefined {
  const payload = asRecord(data);
  if (!("campus" in payload) || payload.campus === undefined || payload.campus === null) {
    return undefined;
  }
  if (typeof payload.campus !== "string") {
    throw new HttpsError("invalid-argument", "Campus must be a string.");
  }
  if (CONTROL_CHAR_REGEX.test(payload.campus)) {
    throw new HttpsError("invalid-argument", "Campus contains invalid control characters.");
  }
  const normalized = payload.campus.trim().replace(/\s+/g, " ");
  if (normalized.length === 0) {
    throw new HttpsError("invalid-argument", "Campus cannot be empty.");
  }
  if (normalized.length > PROFILE_LIMITS.CAMPUS_MAX_LENGTH) {
    throw new HttpsError(
      "invalid-argument",
      `Campus must be at most ${PROFILE_LIMITS.CAMPUS_MAX_LENGTH} characters.`
    );
  }
  return normalized;
}

/**
 * Validates an optional parent relationship input.
 * - Omitted / undefined -> returns undefined (preserve existing on update, null on create)
 * - null -> returns null
 * - Approved string ("Parent" | "Guardian") -> returns approved value
 * - Any other value -> throws invalid-argument
 */
export function validateRelationshipInput(
  data: unknown
): ParentRelationship | null | undefined {
  const payload = asRecord(data);
  if (!("relationship" in payload) || payload.relationship === undefined) {
    return undefined;
  }
  if (payload.relationship === null) {
    return null;
  }
  if (typeof payload.relationship !== "string") {
    throw new HttpsError("invalid-argument", "Relationship must be Parent, Guardian, or null.");
  }
  const trimmed = payload.relationship.trim();
  if (
    !(PROFILE_LIMITS.APPROVED_RELATIONSHIPS as readonly string[]).includes(trimmed)
  ) {
    throw new HttpsError(
      "invalid-argument",
      "Relationship must be one of: Parent, Guardian."
    );
  }
  return trimmed as ParentRelationship;
}

function normalizeAndValidateIp(raw: unknown): string | null {
  if (typeof raw !== "string") {
    return null;
  }
  const trimmed = raw.trim();
  if (!trimmed) {
    return null;
  }
  const normalized = trimmed.startsWith("::ffff:")
    ? trimmed.slice("::ffff:".length)
    : trimmed;
  return isIP(normalized) !== 0 ? normalized : null;
}

/**
 * Extracts a trustworthy client IP strictly from server-side HTTP transport metadata (`request.rawRequest`).
 *
 * Security rules:
 * - NEVER reads IP addresses from `request.data`.
 * - NEVER trusts the leftmost `X-Forwarded-For` value (which is client-spoofable behind Cloud Run / GFE).
 *   When `X-Forwarded-For` is present, selects the rightmost valid IP appended by the trusted Google Front End.
 * - Falls back to `rawRequest.ip` / `rawRequest.socket.remoteAddress` only when `X-Forwarded-For` is absent.
 * - Returns `null` if no valid, trustworthy IP is available (never `"unknown"`).
 */
export function extractTrustedClientIp(request: CallableRequest<unknown>): string | null {
  const rawReq = request.rawRequest;
  if (!rawReq) {
    return null;
  }

  const xff = rawReq.headers?.["x-forwarded-for"];
  const rawXff = Array.isArray(xff) ? xff.join(",") : typeof xff === "string" ? xff : "";
  if (rawXff.trim().length > 0) {
    const hops = rawXff
      .split(",")
      .map((part) => part.trim())
      .filter((part) => part.length > 0);
    if (hops.length > 0) {
      // Rightmost hop is appended by Google Front End / Cloud Run; leftmost is client-spoofable.
      const rightmostHop = hops[hops.length - 1];
      return normalizeAndValidateIp(rightmostHop);
    }
  }

  const reqIp = normalizeAndValidateIp(rawReq.ip);
  if (reqIp) {
    return reqIp;
  }

  const remoteAddress = normalizeAndValidateIp(rawReq.socket?.remoteAddress);
  if (remoteAddress) {
    return remoteAddress;
  }

  return null;
}
