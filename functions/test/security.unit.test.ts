import { CallableRequest } from "firebase-functions/v2/https";
import {
  getCallableOptions,
  getSeparatedHmacSecrets,
  IP_HASH_HMAC_SECRET,
  LINKING_CODE_HMAC_SECRET,
  SECURITY_LIMITS,
} from "../src/config";
import { extractTrustedClientIp } from "../src/utils/validation";

function makeRequest(overrides: {
  data?: Record<string, unknown>;
  rawRequest?: Record<string, unknown> | undefined;
}): CallableRequest<unknown> {
  return {
    data: overrides.data ?? {},
    rawRequest: overrides.rawRequest,
  } as unknown as CallableRequest<unknown>;
}

describe("Step 4.2A.2 — Security unit tests (IP extraction, secrets, App Check, limits)", () => {
  describe("extractTrustedClientIp", () => {
    test("returns null when rawRequest is missing or contains no valid IP (never 'unknown')", () => {
      expect(extractTrustedClientIp(makeRequest({ rawRequest: undefined }))).toBeNull();
      expect(extractTrustedClientIp(makeRequest({ rawRequest: {} }))).toBeNull();
      expect(
        extractTrustedClientIp(
          makeRequest({
            rawRequest: {
              ip: "unknown",
              headers: { "x-forwarded-for": "not-an-ip" },
              socket: { remoteAddress: "" },
            },
          })
        )
      ).toBeNull();
    });

    test("ignores client-supplied IP in request.data", () => {
      const req = makeRequest({
        data: { code: "123456", ip: "9.9.9.9", clientIp: "8.8.8.8" },
        rawRequest: {},
      });
      expect(extractTrustedClientIp(req)).toBeNull();
    });

    test("rejects spoofed leftmost X-Forwarded-For and selects rightmost GFE-appended IP", () => {
      const reqTwoHops = makeRequest({
        data: { ip: "1.1.1.1" },
        rawRequest: {
          ip: "1.1.1.1", // Express with trust proxy=true would wrongly expose leftmost
          headers: {
            "x-forwarded-for": "1.1.1.1, 203.0.113.42",
          },
        },
      });
      expect(extractTrustedClientIp(reqTwoHops)).toBe("203.0.113.42");

      const reqMultiHop = makeRequest({
        rawRequest: {
          ip: "1.1.1.1",
          headers: {
            "x-forwarded-for": ["1.1.1.1, 2.2.2.2", "198.51.100.77"],
          },
        },
      });
      expect(extractTrustedClientIp(reqMultiHop)).toBe("198.51.100.77");
    });

    test("extracts and normalizes trusted rawRequest.ip and socket.remoteAddress when XFF is absent", () => {
      expect(
        extractTrustedClientIp(
          makeRequest({
            rawRequest: { ip: "::ffff:198.51.100.5" },
          })
        )
      ).toBe("198.51.100.5");

      expect(
        extractTrustedClientIp(
          makeRequest({
            rawRequest: { ip: "2001:db8::1" },
          })
        )
      ).toBe("2001:db8::1");

      expect(
        extractTrustedClientIp(
          makeRequest({
            rawRequest: { socket: { remoteAddress: "::ffff:127.0.0.1" } },
          })
        )
      ).toBe("127.0.0.1");
    });
  });

  describe("Secret separation (getSeparatedHmacSecrets)", () => {
    const origCodeSecret = process.env.LINKING_CODE_HMAC_SECRET;
    const origIpSecret = process.env.IP_HASH_HMAC_SECRET;

    afterEach(() => {
      if (origCodeSecret === undefined) {
        delete process.env.LINKING_CODE_HMAC_SECRET;
      } else {
        process.env.LINKING_CODE_HMAC_SECRET = origCodeSecret;
      }
      if (origIpSecret === undefined) {
        delete process.env.IP_HASH_HMAC_SECRET;
      } else {
        process.env.IP_HASH_HMAC_SECRET = origIpSecret;
      }
    });

    test("throws internal error when either secret is missing", () => {
      delete process.env.LINKING_CODE_HMAC_SECRET;
      delete process.env.IP_HASH_HMAC_SECRET;
      expect(() => getSeparatedHmacSecrets()).toThrow(/required HMAC secrets/i);

      process.env.LINKING_CODE_HMAC_SECRET = "only-code-secret";
      expect(() => getSeparatedHmacSecrets()).toThrow(/required HMAC secrets/i);
    });

    test("throws internal error when linking-code secret and IP-hash secret are identical", () => {
      process.env.LINKING_CODE_HMAC_SECRET = "identical-secret-value";
      process.env.IP_HASH_HMAC_SECRET = "identical-secret-value";
      expect(() => getSeparatedHmacSecrets()).toThrow(/must be distinct/i);
    });

    test("returns both secrets when configured and distinct", () => {
      process.env.LINKING_CODE_HMAC_SECRET = "distinct-code-secret";
      process.env.IP_HASH_HMAC_SECRET = "distinct-ip-secret";
      expect(getSeparatedHmacSecrets()).toEqual({
        linkingCodeSecret: "distinct-code-secret",
        ipHashSecret: "distinct-ip-secret",
      });
    });
  });

  describe("App Check callable options (getCallableOptions)", () => {
    const origEmulator = process.env.FUNCTIONS_EMULATOR;

    afterEach(() => {
      if (origEmulator === undefined) {
        delete process.env.FUNCTIONS_EMULATOR;
      } else {
        process.env.FUNCTIONS_EMULATOR = origEmulator;
      }
    });

    test("enforces App Check in production (FUNCTIONS_EMULATOR unset or false)", () => {
      delete process.env.FUNCTIONS_EMULATOR;
      const prodOpts = getCallableOptions([LINKING_CODE_HMAC_SECRET, IP_HASH_HMAC_SECRET]);
      expect(prodOpts.enforceAppCheck).toBe(true);
      expect(prodOpts.secrets).toEqual([LINKING_CODE_HMAC_SECRET, IP_HASH_HMAC_SECRET]);

      process.env.FUNCTIONS_EMULATOR = "false";
      expect(getCallableOptions().enforceAppCheck).toBe(true);
    });

    test("relaxes App Check only in local Functions Emulator (FUNCTIONS_EMULATOR=true)", () => {
      process.env.FUNCTIONS_EMULATOR = "true";
      const emuOpts = getCallableOptions([LINKING_CODE_HMAC_SECRET]);
      expect(emuOpts.enforceAppCheck).toBe(false);
      expect(emuOpts.secrets).toEqual([LINKING_CODE_HMAC_SECRET]);
    });
  });

  describe("Approved Step 4.1.1 numerical rate-limit constants", () => {
    test("matches exact approved thresholds and windows", () => {
      expect(SECURITY_LIMITS.MAX_GENERATIONS_PER_STUDENT_WINDOW).toBe(5);
      expect(SECURITY_LIMITS.STUDENT_GENERATION_WINDOW_MS).toBe(60 * 60 * 1000); // 60 minutes

      expect(SECURITY_LIMITS.MAX_REDEEM_FAILURES_PER_UID_WINDOW).toBe(5);
      expect(SECURITY_LIMITS.REDEEM_UID_WINDOW_MS).toBe(10 * 60 * 1000); // 10 minutes

      expect(SECURITY_LIMITS.MAX_REDEEM_FAILURES_PER_IP_WINDOW).toBe(15);
      expect(SECURITY_LIMITS.REDEEM_IP_WINDOW_MS).toBe(10 * 60 * 1000); // 10 minutes

      expect(SECURITY_LIMITS.MAX_FAILED_ATTEMPTS_PER_CODE).toBe(5);
      expect(SECURITY_LIMITS.MAX_ACTIVE_PARENTS_PER_STUDENT).toBe(5);
      expect(SECURITY_LIMITS.CODE_TTL_MS).toBe(10 * 60 * 1000); // 10 minutes
    });
  });
});
