import { Timestamp } from "firebase-admin/firestore";

export type LinkingCodeStatus =
  | "active"
  | "redeemed"
  | "locked"
  | "expired"
  | "revoked";

export type AccountLinkStatus =
  | "pending"
  | "active"
  | "rejected"
  | "unlinked"
  | "expired";

export interface LinkingCodeDocument {
  codeHash: string;
  studentUid: string;
  status: LinkingCodeStatus;
  createdAt: Timestamp;
  expiresAt: Timestamp;
  failedAttempts: number;
  redeemedAt: Timestamp | null;
  redeemedByParentUid: string | null;
  attemptId: string | null;
}

export type ParentRelationship = "Parent" | "Guardian";

export interface AccountLinkDocument {
  pairId: string;
  studentUid: string;
  parentUid: string;
  status: AccountLinkStatus;
  attemptId: string;
  requestedAt: Timestamp;
  expiresAt: Timestamp;
  updatedAt: Timestamp;
  approvedAt: Timestamp | null;
  rejectedAt: Timestamp | null;
  unlinkedAt: Timestamp | null;
  unlinkedByUid: string | null;
  parentFullName?: string | null;
  parentRelationship?: ParentRelationship | null;
}

export interface StudentLinkStateDocument {
  studentUid: string;
  fullName?: string;
  campus?: string;
  activeParentUids: string[];
  createdAt?: Timestamp;
  updatedAt: Timestamp;
}

export interface ParentProfileDocument {
  parentUid: string;
  fullName: string;
  relationship: ParentRelationship | null;
  createdAt: Timestamp;
  updatedAt: Timestamp;
}

export interface RateLimitDocument {
  key: string;
  count: number;
  windowStart: Timestamp;
  windowExpiresAt: Timestamp;
  updatedAt: Timestamp;
}

export interface CreateLinkingCodeResponse {
  code: string;
  expiresAt: number;
}

export interface RedeemLinkingCodeResponse {
  pairId: string;
  studentUid: string;
  parentUid: string;
  attemptId: string;
  status: "pending";
  expiresAt: number;
}

export interface ApproveLinkingRequestResponse {
  pairId: string;
  studentUid: string;
  parentUid: string;
  status: "active";
  activeParentCount: number;
}

export interface RejectLinkingRequestResponse {
  pairId: string;
  studentUid: string;
  parentUid: string;
  status: "rejected";
}

export interface UnlinkParentResponse {
  pairId: string;
  studentUid: string;
  parentUid: string;
  status: "unlinked";
  activeParentCount: number;
}

export interface UpsertStudentProfileResponse {
  studentUid: string;
  fullName: string;
  campus: string;
  updatedAt: number;
}

export interface UpsertParentProfileResponse {
  parentUid: string;
  fullName: string;
  relationship: ParentRelationship | null;
  updatedAt: number;
}
