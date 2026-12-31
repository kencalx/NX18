import assert from "node:assert/strict";
import test from "node:test";
import {
  AckRequestSchema,
  PublicProfileSchema,
  SignedEnvelopeSchema,
  isValidationError,
} from "../src/schemas";

const VALID_B64_32 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
const VALID_SIG_64 =
  "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==";

test("PublicProfileSchema accepts Swift & Rust profiles with omitted or null optional fields", () => {
  const swiftStyle = {
    friendCode: "NX-1234-5678-9012",
    displayName: "Ken",
    signingPublicKeyBase64: VALID_B64_32,
    agreementPublicKeyBase64: VALID_B64_32,
    presence: "inGame",
    currentTitleID: "010015100B514000",
    currentGameName: "Super Mario Bros. Wonder",
    lastSeen: 1798740000.5,
    playActivity: [
      {
        titleID: "010015100B514000",
        gameName: "Super Mario Bros. Wonder",
        totalMinutes: 145,
        lastPlayed: 1798740000,
      },
    ],
  };
  const out1 = PublicProfileSchema(swiftStyle);
  assert.equal(isValidationError(out1), false);

  const nullableStyle = {
    friendCode: "nx-0001-0002-0003",
    displayName: "RayPlayer",
    signingPublicKeyBase64: VALID_B64_32,
    agreementPublicKeyBase64: VALID_B64_32,
    presence: "online",
    currentTitleID: null,
    currentGameName: null,
    playActivity: null,
  };
  const out2 = PublicProfileSchema(nullableStyle);
  assert.equal(isValidationError(out2), false);
});

test("PublicProfileSchema rejects invalid friend codes, oversized display names, and malformed playActivity", () => {
  const badCode = PublicProfileSchema({
    friendCode: "BAD-CODE",
    displayName: "Ken",
    signingPublicKeyBase64: VALID_B64_32,
    agreementPublicKeyBase64: VALID_B64_32,
  });
  assert.equal(isValidationError(badCode), true);

  const badName = PublicProfileSchema({
    friendCode: "NX-1234-5678-9012",
    displayName: "X".repeat(120),
    signingPublicKeyBase64: VALID_B64_32,
    agreementPublicKeyBase64: VALID_B64_32,
  });
  assert.equal(isValidationError(badName), true);

  const badActivity = PublicProfileSchema({
    friendCode: "NX-1234-5678-9012",
    displayName: "Ken",
    signingPublicKeyBase64: VALID_B64_32,
    agreementPublicKeyBase64: VALID_B64_32,
    playActivity: "not-an-array",
  });
  assert.equal(isValidationError(badActivity), true);
});

test("SignedEnvelopeSchema accepts valid E2EE envelopes and rejects invalid IDs or missing signatures", () => {
  const validEnv = {
    version: 1,
    id: "550e8400-e29b-41d4-a716-446655440000",
    envelopeType: "chat",
    senderCode: "NX-1111-2222-3333",
    recipientCode: "NX-4444-5555-6666",
    senderSigningPubKey: VALID_B64_32,
    senderAgreementPubKey: VALID_B64_32,
    senderName: "Ken",
    timestamp: 1798740123,
    ciphertextBase64: "AQIDBA==",
    plainPayloadBase64: null,
    signatureBase64: VALID_SIG_64,
  };
  assert.equal(isValidationError(SignedEnvelopeSchema(validEnv)), false);

  const badId = SignedEnvelopeSchema({ ...validEnv, id: "short" });
  assert.equal(isValidationError(badId), true);

  const missingSig = SignedEnvelopeSchema({ ...validEnv, signatureBase64: "" });
  assert.equal(isValidationError(missingSig), true);
});

test("AckRequestSchema accepts valid ack payloads and rejects non-array ids", () => {
  const ok = AckRequestSchema({
    code: "NX-1234-5678-9012",
    ids: ["550e8400-e29b-41d4-a716-446655440000"],
  });
  assert.equal(isValidationError(ok), false);

  const bad = AckRequestSchema({
    code: "NX-1234-5678-9012",
    ids: "550e8400-e29b-41d4-a716-446655440000",
  });
  assert.equal(isValidationError(bad), true);
});

test("Schemas reject undeclared extra keys on top-level and nested objects", () => {
  const extraProfile = PublicProfileSchema({
    friendCode: "NX-1234-5678-9012",
    displayName: "Ken",
    signingPublicKeyBase64: VALID_B64_32,
    agreementPublicKeyBase64: VALID_B64_32,
    extra: "nope",
  });
  assert.equal(isValidationError(extraProfile), true);

  const extraActivity = PublicProfileSchema({
    friendCode: "NX-1234-5678-9012",
    displayName: "Ken",
    signingPublicKeyBase64: VALID_B64_32,
    agreementPublicKeyBase64: VALID_B64_32,
    playActivity: [
      {
        titleID: "010015100B514000",
        gameName: "Mario",
        totalMinutes: 10,
        lastPlayed: 1798740000,
        smuggled: true,
      },
    ],
  });
  assert.equal(isValidationError(extraActivity), true);

  const extraEnv = SignedEnvelopeSchema({
    version: 1,
    id: "550e8400-e29b-41d4-a716-446655440000",
    envelopeType: "chat",
    senderCode: "NX-1111-2222-3333",
    recipientCode: "NX-4444-5555-6666",
    senderSigningPubKey: VALID_B64_32,
    senderAgreementPubKey: VALID_B64_32,
    senderName: "Ken",
    timestamp: 1798740123,
    ciphertextBase64: "AQIDBA==",
    signatureBase64: VALID_SIG_64,
    unexpected: 123,
  });
  assert.equal(isValidationError(extraEnv), true);

  const extraAck = AckRequestSchema({
    code: "NX-1234-5678-9012",
    ids: ["550e8400-e29b-41d4-a716-446655440000"],
    extra: "bad",
  });
  assert.equal(isValidationError(extraAck), true);
});
