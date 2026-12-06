import { createHash } from "crypto";
import {
  computePairId,
  generateAttemptId,
  generateSixDigitCode,
  hashClientIp,
  hashLinkingCode,
  safeStringEqual,
} from "../src/utils/crypto";

describe("Cryptographic & security utilities", () => {
  test("computePairId uses deterministic SHA-256 of length-prefixed canonical tuple", () => {
    const studentUid = "student_abc_123";
    const parentUid = "parent_xyz_456";
    const expected = createHash("sha256")
      .update(`${studentUid.length}:${studentUid}|${parentUid.length}:${parentUid}`, "utf8")
      .digest("hex");

    expect(computePairId(studentUid, parentUid)).toBe(expected);
    expect(computePairId(studentUid, parentUid)).toMatch(/^[0-9a-f]{64}$/);
  });

  test("computePairId prevents delimiter-injection collisions and preserves role order", () => {
    const pairA = computePairId("a|b", "c");
    const pairB = computePairId("a", "b|c");
    expect(pairA).not.toBe(pairB);

    const forward = computePairId("uid1", "uid2");
    const reversed = computePairId("uid2", "uid1");
    expect(forward).not.toBe(reversed);
  });

  test("hashLinkingCode and hashClientIp produce distinct HMAC-SHA256 digests with separate secrets", () => {
    const codeSecret = "code-secret-1";
    const ipSecret = "ip-secret-2";
    const codeHash = hashLinkingCode("123456", codeSecret);
    const ipHash = hashClientIp("123456", ipSecret);

    expect(codeHash).toMatch(/^[0-9a-f]{64}$/);
    expect(ipHash).toMatch(/^[0-9a-f]{64}$/);
    expect(codeHash).not.toBe(ipHash);
    expect(codeHash).not.toContain("123456");
  });

  test("generateSixDigitCode produces 6-digit numeric strings", () => {
    for (let i = 0; i < 50; i++) {
      const code = generateSixDigitCode();
      expect(code).toMatch(/^\d{6}$/);
    }
  });

  test("generateAttemptId produces unique 32-char hex tokens", () => {
    const a = generateAttemptId();
    const b = generateAttemptId();
    expect(a).toMatch(/^[0-9a-f]{32}$/);
    expect(b).toMatch(/^[0-9a-f]{32}$/);
    expect(a).not.toBe(b);
  });

  test("safeStringEqual compares strings accurately in constant time", () => {
    expect(safeStringEqual("abcdef1234", "abcdef1234")).toBe(true);
    expect(safeStringEqual("abcdef1234", "abcdef1235")).toBe(false);
    expect(safeStringEqual("short", "longer")).toBe(false);
  });
});
