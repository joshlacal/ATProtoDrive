import test from 'node:test';
import assert from 'node:assert/strict';
import {
  PROTOCOL_VERSION,
  SPACE_TYPE,
  base64URLEncode,
  deriveSubkeys,
  opaqueBlockRecordKey,
  openBlock,
  openManifest,
  parseShareURL,
  sealBlock,
  sealManifest,
  sha256Hex,
  unwrapContentKey,
  wrapContentKey,
} from '../crypto.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();

const SAMPLE_DID = 'did:plc:7x9k2mabcdefghijklmno123';
const SAMPLE_SKEY = '8c9d0e1f-2a3b-4c5d-6e7f-8a9b0c1d2e3f';
const SAMPLE_URI = `at:space/${SAMPLE_DID}/${SPACE_TYPE}/${SAMPLE_SKEY}`;

test('parseShareURL parses direct key and password-wrapped fragment links without touching query/path', () => {
  const cek = globalThis.crypto.getRandomValues(new Uint8Array(32));
  const url = `https://share.atprotodrive.app/#s=${SAMPLE_DID}/${SAMPLE_SKEY}&k=${base64URLEncode(cek)}`;
  const parsed = parseShareURL(url);
  assert.ok(parsed);
  assert.equal(parsed.spaceDID, SAMPLE_DID);
  assert.equal(parsed.skey, SAMPLE_SKEY);
  assert.equal(parsed.spaceURI, SAMPLE_URI);
  assert.equal(parsed.passwordProtected, false);
  assert.deepEqual(parsed.contentKey, cek);

  // Query string must not contain key material
  const parsedURL = new URL(url);
  assert.equal(parsedURL.search, '');
  assert.ok(parsedURL.hash.includes('k='));

  // Missing fragment or malformed key is rejected
  assert.equal(parseShareURL('https://share.atprotodrive.app/'), null);
  assert.equal(parseShareURL(`https://share.atprotodrive.app/#s=${SAMPLE_DID}/${SAMPLE_SKEY}&k=short`), null);
});

test('password wrap/unwrap succeeds with correct password and rejects wrong password or wrong spaceURI', async () => {
  const cek = globalThis.crypto.getRandomValues(new Uint8Array(32));
  const wrapped = await wrapContentKey(cek, 'CorrectHorseBatteryStaple!', SAMPLE_URI, 10_000);
  assert.equal(wrapped.length, 81);
  assert.equal(wrapped[0], PROTOCOL_VERSION);

  const url = `https://share.atprotodrive.app/#s=${SAMPLE_DID}/${SAMPLE_SKEY}&w=${base64URLEncode(wrapped)}`;
  const parsed = parseShareURL(url);
  assert.ok(parsed);
  assert.equal(parsed.passwordProtected, true);
  assert.deepEqual(parsed.wrappedKey, wrapped);

  const unwrapped = await unwrapContentKey(wrapped, 'CorrectHorseBatteryStaple!', SAMPLE_URI);
  assert.deepEqual(unwrapped, cek);

  await assert.rejects(
    () => unwrapContentKey(wrapped, 'WrongPassword!', SAMPLE_URI),
    (err) => err.code === 'incorrectPassword'
  );

  await assert.rejects(
    () => unwrapContentKey(wrapped, 'CorrectHorseBatteryStaple!', `${SAMPLE_URI}-other`),
    (err) => err.code === 'incorrectPassword'
  );
});

test('manifest & block encryption hides plaintext, verifies SHA-256, and binds expiresAt in AAD', async () => {
  const cek = globalThis.crypto.getRandomValues(new Uint8Array(32));
  const { blockKey, blockHmacKey } = await deriveSubkeys(cek, SAMPLE_URI);

  const fileBytes = encoder.encode('Confidential Q4 Architecture Review contents — zero knowledge!');
  const plainHash = await sha256Hex(fileBytes);
  const rkey = await opaqueBlockRecordKey(blockHmacKey, 0, plainHash);
  assert.equal(rkey.length, 32);
  assert.notEqual(rkey, plainHash.slice(0, 32));

  const sealedBlock = await sealBlock(fileBytes, blockKey, SAMPLE_URI, rkey);
  assert.ok(!decoder.decode(sealedBlock).includes('Confidential'));

  const openedBlock = await openBlock(sealedBlock, blockKey, SAMPLE_URI, rkey, fileBytes.length, plainHash);
  assert.deepEqual(openedBlock, fileBytes);

  // Tampered rkey AAD must fail
  await assert.rejects(
    () => openBlock(sealedBlock, blockKey, SAMPLE_URI, '00000000000000000000000000000000', fileBytes.length, plainHash),
    (err) => err.code === 'corruptedContent'
  );

  const createdAt = '2026-12-31T00:00:00Z';
  const expiresAt = '2027-01-07T00:00:00Z';
  const manifest = {
    version: PROTOCOL_VERSION,
    title: 'Q4 Architecture Review.pdf',
    createdAt,
    expiresAt,
    totalBytes: fileBytes.length,
    items: [
      {
        id: 'item-1',
        name: 'Q4 Architecture Review.pdf',
        path: 'Q4 Architecture Review.pdf',
        isFolder: false,
        size: fileBytes.length,
        modifiedAt: createdAt,
        mimeType: 'application/pdf',
        blocks: [{ rkey, size: fileBytes.length, sha256: plainHash }],
      },
    ],
  };

  const envelope = await sealManifest(manifest, cek, SAMPLE_URI, true);
  assert.ok(!decoder.decode(envelope.ciphertext).includes('Q4 Architecture Review.pdf'));

  // Valid before expiration
  const decrypted = await openManifest(envelope, cek, SAMPLE_URI, new Date('2027-01-02T00:00:00Z'));
  assert.deepEqual(decrypted, manifest);

  // Refuses to render after expiration timestamp
  await assert.rejects(
    () => openManifest(envelope, cek, SAMPLE_URI, new Date('2027-01-08T00:00:00Z')),
    (err) => err.code === 'expired'
  );

  // PDS cannot tamper with expiresAt to extend a link (AAD mismatch)
  const tamperedEnvelope = { ...envelope, expiresAt: '2099-01-01T00:00:00Z' };
  await assert.rejects(
    () => openManifest(tamperedEnvelope, cek, SAMPLE_URI, new Date('2027-01-02T00:00:00Z')),
    (err) => err.code === 'corruptedContent'
  );
});
