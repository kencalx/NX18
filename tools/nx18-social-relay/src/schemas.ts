import "./arkConfig";
import { type } from "arktype";

export const FRIEND_CODE_RE = /^NX-\d{4}-\d{4}-\d{4}$/i;
export const ENVELOPE_ID_RE = /^[0-9A-Za-z_-]{8,80}$/;
export const HOST_ID_RE = /^[0-9A-Za-z_-]{16,80}$/;

export const FriendCodeSchema = type(/^NX-\d{4}-\d{4}-\d{4}$/i);
export const EnvelopeIdSchema = type(/^[0-9A-Za-z_-]{8,80}$/);
export const HostIdSchema = type(/^[0-9A-Za-z_-]{16,80}$/);

export const PlayActivityItemSchema = type({
  "+": "reject",
  titleID: "0 < string <= 64",
  gameName: "string <= 160",
  totalMinutes: "number",
  lastPlayed: "number",
});

/**
 * Wire-compatible with both Swift `SocialPublicProfile` (`beam/Sources/Model/SocialModels.swift`)
 * and Rust `SocialPublicProfile` (`ray/crates/ray-core/src/social.rs`).
 * Optional fields accept either omitted keys or explicit JSON `null`.
 */
export const PublicProfileSchema = type({
  "+": "reject",
  friendCode: FRIEND_CODE_RE,
  displayName: "string <= 64",
  signingPublicKeyBase64: "20 <= string <= 128",
  agreementPublicKeyBase64: "20 <= string <= 128",
  "presence?": "string <= 32 | null",
  "currentTitleID?": "string <= 64 | null",
  "currentGameName?": "string <= 160 | null",
  "lastSeen?": "number | string | null",
  "playActivity?": PlayActivityItemSchema.array().or("null"),
});

export type PublicProfile = typeof PublicProfileSchema.infer;

/**
 * Wire-compatible with Swift `SocialSignedEnvelope` and Rust `SocialSignedEnvelope`.
 */
export const SignedEnvelopeSchema = type({
  "+": "reject",
  "version?": "number",
  id: ENVELOPE_ID_RE,
  envelopeType: "0 < string <= 64",
  senderCode: FRIEND_CODE_RE,
  recipientCode: FRIEND_CODE_RE,
  senderSigningPubKey: "20 <= string <= 128",
  senderAgreementPubKey: "20 <= string <= 128",
  senderName: "string <= 64",
  timestamp: "number",
  "ciphertextBase64?": "string <= 81920 | null",
  "plainPayloadBase64?": "string <= 81920 | null",
  signatureBase64: "40 <= string <= 256",
});

export type SignedEnvelope = typeof SignedEnvelopeSchema.infer;

/**
 * Wire-compatible with `POST /v1/ack` from Beam and Ray clients.
 */
export const AckRequestSchema = type({
  "+": "reject",
  code: FRIEND_CODE_RE,
  ids: "string[]",
});

export type AckRequest = typeof AckRequestSchema.infer;

export function isValidationError(value: unknown): value is type.errors {
  return value instanceof type.errors;
}
