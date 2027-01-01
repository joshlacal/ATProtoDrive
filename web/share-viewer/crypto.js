/**
 * Zero-knowledge client-side cryptography for ATProtoDrive public-read Space links.
 * Byte-for-byte compatible with ATProtoDrive's Swift `DrivePublicLinkCrypto`.
 */

const subtle = globalThis.crypto.subtle;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

export const PROTOCOL_VERSION = 1;
export const SPACE_TYPE = 'blue.catbird.drive.link';
export const MANIFEST_COLLECTION = 'blue.catbird.drive.linkManifest';
export const MANIFEST_RKEY = 'self';
export const BLOCK_COLLECTION = 'blue.catbird.drive.linkBlock';
export const DEFAULT_PBKDF2_ITERATIONS = 600_000;
export const MIN_PBKDF2_ITERATIONS = 10_000;
export const MAX_PBKDF2_ITERATIONS = 5_000_000;

const KEY_LENGTH = 32;
const SALT_LENGTH = 16;
const NONCE_LENGTH = 12;
const TAG_LENGTH = 16;
const WRAPPED_LENGTH = 1 + 4 + SALT_LENGTH + NONCE_LENGTH + KEY_LENGTH + TAG_LENGTH; // 81 bytes

export class PublicLinkError extends Error {
  constructor(code, message, detail = {}) {
    super(message);
    this.name = 'PublicLinkError';
    this.code = code;
    Object.assign(this, detail);
  }
}

export function base64URLEncode(bytes) {
  let binary = '';
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export function base64URLDecode(str) {
  if (typeof str !== 'string' || str.length === 0) return null;
  let base64 = str.replace(/-/g, '+').replace(/_/g, '/');
  const rem = base64.length % 4;
  if (rem > 0) base64 += '='.repeat(4 - rem);
  try {
    const binary = atob(base64);
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      out[i] = binary.charCodeAt(i);
    }
    return out;
  } catch {
    return null;
  }
}

export function base64Decode(str) {
  const binary = atob(str);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

export function extractRecordBytes(raw) {
  if (raw && typeof raw === 'object' && typeof raw.$bytes === 'string') {
    return base64Decode(raw.$bytes);
  }
  if (typeof raw === 'string') {
    return base64Decode(raw);
  }
  return null;
}

export async function sha256Hex(bytes) {
  const digest = new Uint8Array(await subtle.digest('SHA-256', bytes));
  return Array.from(digest, (b) => b.toString(16).padStart(2, '0')).join('');
}

export function parseShareURL(urlString) {
  let url;
  try {
    url = new URL(urlString);
  } catch {
    return null;
  }
  const rawFragment = url.hash.startsWith('#') ? url.hash.slice(1) : url.hash;
  if (!rawFragment) return null;

  const params = new Map();
  for (const part of rawFragment.split('&')) {
    const idx = part.indexOf('=');
    if (idx <= 0) continue;
    const k = part.slice(0, idx);
    const v = decodeURIComponent(part.slice(idx + 1));
    params.set(k, v);
  }

  const rawSpace = params.get('s');
  if (!rawSpace) return null;
  const slash = rawSpace.indexOf('/');
  if (slash <= 0 || slash === rawSpace.length - 1) return null;

  const spaceDID = rawSpace.slice(0, slash);
  const skey = rawSpace.slice(slash + 1);
  if (!spaceDID.startsWith('did:') || !skey) return null;

  const spaceURI = `at:space/${spaceDID}/${SPACE_TYPE}/${skey}`;
  const pdsOverride = url.searchParams.get('pds') || null;

  const rawWrapped = params.get('w');
  const rawKey = params.get('k');

  if (rawWrapped) {
    const wrapped = base64URLDecode(rawWrapped);
    if (!wrapped || wrapped.length !== WRAPPED_LENGTH) return null;
    return {
      spaceDID,
      skey,
      spaceURI,
      passwordProtected: true,
      wrappedKey: wrapped,
      contentKey: null,
      fragment: rawFragment,
      pdsOverride,
    };
  }

  if (rawKey) {
    const key = base64URLDecode(rawKey);
    if (!key || key.length !== KEY_LENGTH) return null;
    return {
      spaceDID,
      skey,
      spaceURI,
      passwordProtected: false,
      wrappedKey: null,
      contentKey: key,
      fragment: rawFragment,
      pdsOverride,
    };
  }

  return null;
}

export async function deriveSubkeys(contentKey, spaceURI) {
  if (!(contentKey instanceof Uint8Array) || contentKey.length !== KEY_LENGTH) {
    throw new PublicLinkError('invalidLink', 'Invalid decryption key.');
  }
  const baseKey = await subtle.importKey('raw', contentKey, 'HKDF', false, ['deriveBits']);
  const salt = encoder.encode(spaceURI);

  const manifestBits = await subtle.deriveBits(
    { name: 'HKDF', hash: 'SHA-256', salt, info: encoder.encode('atprotodrive-link-v1-manifest') },
    baseKey,
    KEY_LENGTH * 8
  );
  const blockBits = await subtle.deriveBits(
    { name: 'HKDF', hash: 'SHA-256', salt, info: encoder.encode('atprotodrive-link-v1-blocks') },
    baseKey,
    KEY_LENGTH * 8
  );

  const manifestKey = await subtle.importKey('raw', manifestBits, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']);
  const blockKeyRaw = new Uint8Array(blockBits);
  const blockKey = await subtle.importKey('raw', blockKeyRaw, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']);
  const blockHmacKey = await subtle.importKey('raw', blockKeyRaw, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);

  return { manifestKey, blockKey, blockHmacKey };
}

async function derivePasswordKEK(password, salt, iterations) {
  if (!password) {
    throw new PublicLinkError('passwordRequired', 'Enter the password to decrypt this link.');
  }
  if (salt.length !== SALT_LENGTH || iterations < MIN_PBKDF2_ITERATIONS || iterations > MAX_PBKDF2_ITERATIONS) {
    throw new PublicLinkError('invalidLink', 'Invalid password-protected key parameters.');
  }
  const keyMaterial = await subtle.importKey('raw', encoder.encode(password), 'PBKDF2', false, ['deriveKey']);
  return subtle.deriveKey(
    { name: 'PBKDF2', salt, iterations, hash: 'SHA-256' },
    keyMaterial,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt', 'decrypt']
  );
}

export async function wrapContentKey(contentKey, password, spaceURI, iterations = DEFAULT_PBKDF2_ITERATIONS) {
  const salt = globalThis.crypto.getRandomValues(new Uint8Array(SALT_LENGTH));
  const nonce = globalThis.crypto.getRandomValues(new Uint8Array(NONCE_LENGTH));
  const kek = await derivePasswordKEK(password, salt, iterations);
  const aad = encoder.encode(`atprotodrive-link-v1-wrap|${spaceURI}`);
  const sealed = new Uint8Array(
    await subtle.encrypt({ name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 }, kek, contentKey)
  );
  const out = new Uint8Array(WRAPPED_LENGTH);
  const view = new DataView(out.buffer);
  out[0] = PROTOCOL_VERSION;
  view.setUint32(1, iterations, false);
  out.set(salt, 5);
  out.set(nonce, 21);
  out.set(sealed, 33);
  return out;
}

export async function unwrapContentKey(wrapped, password, spaceURI) {
  if (!(wrapped instanceof Uint8Array) || wrapped.length !== WRAPPED_LENGTH) {
    throw new PublicLinkError('invalidLink', 'Invalid wrapped key.');
  }
  const version = wrapped[0];
  if (version !== PROTOCOL_VERSION) {
    throw new PublicLinkError('unsupportedVersion', 'Unsupported share link version.');
  }
  const view = new DataView(wrapped.buffer, wrapped.byteOffset, wrapped.byteLength);
  const iterations = view.getUint32(1, false);
  const salt = wrapped.slice(5, 21);
  const nonce = wrapped.slice(21, 33);
  const ciphertextAndTag = wrapped.slice(33, 81);

  const kek = await derivePasswordKEK(password, salt, iterations);
  const aad = encoder.encode(`atprotodrive-link-v1-wrap|${spaceURI}`);
  try {
    const plaintext = new Uint8Array(
      await subtle.decrypt({ name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 }, kek, ciphertextAndTag)
    );
    if (plaintext.length !== KEY_LENGTH) {
      throw new PublicLinkError('corruptedContent', 'Decrypted key length mismatch.');
    }
    return plaintext;
  } catch (err) {
    if (err instanceof PublicLinkError) throw err;
    throw new PublicLinkError('incorrectPassword', 'Incorrect password. Check with the sender and try again.');
  }
}

export function manifestAAD(spaceURI, expiresAt, passwordProtected) {
  const exp = expiresAt || 'never';
  const pwd = passwordProtected ? '1' : '0';
  return encoder.encode(`atprotodrive-link-v1-manifest|${spaceURI}|${exp}|${pwd}`);
}

export async function sealManifest(manifest, contentKey, spaceURI, passwordProtected) {
  const { manifestKey } = await deriveSubkeys(contentKey, spaceURI);
  const plaintext = encoder.encode(JSON.stringify(manifest));
  const nonce = globalThis.crypto.getRandomValues(new Uint8Array(NONCE_LENGTH));
  const aad = manifestAAD(spaceURI, manifest.expiresAt, passwordProtected);
  const sealed = new Uint8Array(
    await subtle.encrypt({ name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 }, manifestKey, plaintext)
  );
  const combined = new Uint8Array(NONCE_LENGTH + sealed.length);
  combined.set(nonce, 0);
  combined.set(sealed, NONCE_LENGTH);
  return {
    version: PROTOCOL_VERSION,
    createdAt: manifest.createdAt,
    expiresAt: manifest.expiresAt || null,
    passwordProtected: Boolean(passwordProtected),
    ciphertext: combined,
  };
}

export async function openManifest(envelope, contentKey, spaceURI, now = new Date()) {
  if (!envelope || envelope.version !== PROTOCOL_VERSION) {
    throw new PublicLinkError('unsupportedVersion', 'This share link uses an unsupported format.');
  }
  if (envelope.expiresAt) {
    const expDate = new Date(envelope.expiresAt);
    if (Number.isNaN(expDate.getTime()) || now.getTime() >= expDate.getTime()) {
      throw new PublicLinkError('expired', 'This share link has expired.', { expiresAt: expDate });
    }
  }
  const { manifestKey } = await deriveSubkeys(contentKey, spaceURI);
  const aad = manifestAAD(spaceURI, envelope.expiresAt, envelope.passwordProtected);
  const combined = envelope.ciphertext;
  if (!(combined instanceof Uint8Array) || combined.length < NONCE_LENGTH + TAG_LENGTH) {
    throw new PublicLinkError('corruptedContent', 'Encrypted manifest is truncated.');
  }
  const nonce = combined.slice(0, NONCE_LENGTH);
  const ciphertextAndTag = combined.slice(NONCE_LENGTH);

  let plaintext;
  try {
    plaintext = new Uint8Array(
      await subtle.decrypt({ name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 }, manifestKey, ciphertextAndTag)
    );
  } catch {
    throw new PublicLinkError('corruptedContent', 'Could not verify the encrypted manifest.');
  }

  let manifest;
  try {
    manifest = JSON.parse(decoder.decode(plaintext));
  } catch {
    throw new PublicLinkError('corruptedContent', 'Manifest JSON is malformed.');
  }

  if (manifest.version !== PROTOCOL_VERSION) {
    throw new PublicLinkError('unsupportedVersion', 'Unsupported manifest version.');
  }
  const innerExp = manifest.expiresAt || null;
  const outerExp = envelope.expiresAt || null;
  if (innerExp !== outerExp) {
    throw new PublicLinkError('corruptedContent', 'Manifest expiration mismatch.');
  }
  if (innerExp) {
    const expDate = new Date(innerExp);
    if (Number.isNaN(expDate.getTime()) || now.getTime() >= expDate.getTime()) {
      throw new PublicLinkError('expired', 'This share link has expired.', { expiresAt: expDate });
    }
  }
  return manifest;
}

export async function opaqueBlockRecordKey(blockHmacKey, index, plainSHA256) {
  const sig = new Uint8Array(await subtle.sign('HMAC', blockHmacKey, encoder.encode(`rkey|${index}|${plainSHA256}`)));
  return Array.from(sig.slice(0, 16), (b) => b.toString(16).padStart(2, '0')).join('');
}

export async function sealBlock(plaintext, blockKey, spaceURI, rkey) {
  const nonce = globalThis.crypto.getRandomValues(new Uint8Array(NONCE_LENGTH));
  const aad = encoder.encode(`atprotodrive-link-v1-block|${spaceURI}|${rkey}`);
  const sealed = new Uint8Array(
    await subtle.encrypt({ name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 }, blockKey, plaintext)
  );
  const combined = new Uint8Array(NONCE_LENGTH + sealed.length);
  combined.set(nonce, 0);
  combined.set(sealed, NONCE_LENGTH);
  return combined;
}

export async function openBlock(combined, blockKey, spaceURI, rkey, expectedSize, expectedSHA256) {
  if (!(combined instanceof Uint8Array) || combined.length < NONCE_LENGTH + TAG_LENGTH) {
    throw new PublicLinkError('corruptedContent', 'Encrypted file block is truncated.');
  }
  const nonce = combined.slice(0, NONCE_LENGTH);
  const ciphertextAndTag = combined.slice(NONCE_LENGTH);
  const aad = encoder.encode(`atprotodrive-link-v1-block|${spaceURI}|${rkey}`);

  let plaintext;
  try {
    plaintext = new Uint8Array(
      await subtle.decrypt({ name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 }, blockKey, ciphertextAndTag)
    );
  } catch {
    throw new PublicLinkError('corruptedContent', 'File block authentication failed.');
  }

  if (plaintext.length !== expectedSize) {
    throw new PublicLinkError('corruptedContent', 'Decrypted block size mismatch.');
  }
  const actualHash = await sha256Hex(plaintext);
  if (actualHash !== expectedSHA256) {
    throw new PublicLinkError('corruptedContent', 'Decrypted block SHA-256 verification failed.');
  }
  return plaintext;
}
