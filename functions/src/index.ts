import { getApps, initializeApp } from "firebase-admin/app";

if (getApps().length === 0) {
  initializeApp();
}

export { createLinkingCode } from "./functions/createLinkingCode";
export { redeemLinkingCode } from "./functions/redeemLinkingCode";
export { approveLinkingRequest } from "./functions/approveLinkingRequest";
export { rejectLinkingRequest } from "./functions/rejectLinkingRequest";
export { unlinkParent } from "./functions/unlinkParent";
export { upsertStudentProfile } from "./functions/upsertStudentProfile";
export { upsertParentProfile } from "./functions/upsertParentProfile";
