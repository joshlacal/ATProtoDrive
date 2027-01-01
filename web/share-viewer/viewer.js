import {
  BLOCK_COLLECTION,
  MANIFEST_COLLECTION,
  MANIFEST_RKEY,
  PublicLinkError,
  deriveSubkeys,
  extractRecordBytes,
  openBlock,
  openManifest,
  parseShareURL,
  unwrapContentKey,
} from './crypto.js';

const state = {
  payload: null,
  pdsURL: null,
  envelope: null,
  contentKey: null,
  manifest: null,
  downloading: false,
};

const els = {
  title: document.getElementById('sheet-title'),
  subtitle: document.getElementById('sheet-subtitle'),
  openAppBtn: document.getElementById('open-app-btn'),
  viewLoading: document.getElementById('view-loading'),
  viewPassword: document.getElementById('view-password'),
  viewFiles: document.getElementById('view-files'),
  viewError: document.getElementById('view-error'),
  loadingText: document.getElementById('loading-text'),
  passwordForm: document.getElementById('password-form'),
  passwordInput: document.getElementById('password-input'),
  toggleVisBtn: document.getElementById('toggle-visibility-btn'),
  unlockBtn: document.getElementById('unlock-btn'),
  passwordError: document.getElementById('password-error'),
  fileList: document.getElementById('file-list'),
  fileCountMeta: document.getElementById('file-count-meta'),
  expiryMeta: document.getElementById('expiry-meta'),
  downloadStatus: document.getElementById('download-status'),
  errorHeading: document.getElementById('error-heading'),
  errorBody: document.getElementById('error-body'),
};

function showView(name) {
  els.viewLoading.hidden = name !== 'loading';
  els.viewPassword.hidden = name !== 'password';
  els.viewFiles.hidden = name !== 'files';
  els.viewError.hidden = name !== 'error';
}

function showError(heading, body) {
  els.errorHeading.textContent = heading;
  els.errorBody.textContent = body;
  showView('error');
}

function formatBytes(bytes) {
  if (bytes === 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const i = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
  const val = bytes / Math.pow(1024, i);
  return `${val >= 10 || i === 0 ? val.toFixed(0) : val.toFixed(1)} ${units[i]}`;
}

function formatDate(date) {
  return date.toLocaleString(undefined, {
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    hour: 'numeric',
    minute: '2-digit',
  });
}

async function resolvePDS(did) {
  let docURL;
  if (did.startsWith('did:plc:')) {
    docURL = `https://plc.directory/${encodeURIComponent(did)}`;
  } else if (did.startsWith('did:web:')) {
    const host = did.slice('did:web:'.length).replace(/:/g, '/');
    docURL = `https://${host}/.well-known/did.json`;
  } else {
    throw new PublicLinkError('invalidLink', 'Unsupported DID method in share link.');
  }
  const resp = await fetch(docURL, { headers: { Accept: 'application/json' } });
  if (!resp.ok) {
    throw new PublicLinkError('unavailable', 'Could not resolve the sender’s AT Protocol server.');
  }
  const doc = await resp.json();
  const service = (doc.service || []).find(
    (s) => s.id === '#atproto_pds' || s.type === 'AtprotoPersonalDataServer'
  );
  if (!service || !service.serviceEndpoint) {
    throw new PublicLinkError('unavailable', 'Sender’s DID document does not advertise a PDS endpoint.');
  }
  return service.serviceEndpoint.replace(/\/+$/, '');
}

async function fetchSpaceRecord(pdsURL, payload, collection, rkey) {
  const url = new URL(`${pdsURL}/xrpc/com.atproto.space.getRecord`);
  url.searchParams.set('space', payload.spaceURI);
  url.searchParams.set('repo', payload.spaceDID);
  url.searchParams.set('collection', collection);
  url.searchParams.set('rkey', rkey);

  const resp = await fetch(url.toString(), { headers: { Accept: 'application/json' } });
  if (resp.status === 401 || resp.status === 403 || resp.status === 404 || resp.status === 410) {
    throw new PublicLinkError(
      'unavailable',
      'This share link is no longer available. It may have been revoked or deleted by the sender.'
    );
  }
  if (!resp.ok) {
    throw new PublicLinkError('unavailable', `Server returned HTTP ${resp.status} while loading encrypted records.`);
  }
  return resp.json();
}

function parseEnvelope(recordResponse) {
  const value = recordResponse && recordResponse.value;
  if (!value || value.$type !== MANIFEST_COLLECTION) {
    throw new PublicLinkError('corruptedContent', 'Invalid encrypted manifest record on server.');
  }
  const ciphertext = extractRecordBytes(value.ciphertext);
  if (!ciphertext) {
    throw new PublicLinkError('corruptedContent', 'Missing encrypted manifest payload.');
  }
  return {
    version: value.version,
    createdAt: value.createdAt,
    expiresAt: value.expiresAt || null,
    passwordProtected: Boolean(value.passwordProtected),
    ciphertext,
  };
}

function renderManifest(manifest) {
  els.title.textContent = manifest.title || 'Shared Files';
  const files = manifest.items.filter((i) => !i.isFolder);
  const countLabel = `${files.length} ${files.length === 1 ? 'file' : 'files'}`;
  els.subtitle.textContent = `${countLabel} · ${formatBytes(manifest.totalBytes || 0)}`;
  els.fileCountMeta.textContent = 'Decrypted locally in your browser. Zero plaintext was sent to any server.';

  if (manifest.expiresAt) {
    const expDate = new Date(manifest.expiresAt);
    els.expiryMeta.textContent = `Expires ${formatDate(expDate)}`;
  } else {
    els.expiryMeta.textContent = 'Does not expire';
  }

  els.fileList.innerHTML = '';
  for (const item of manifest.items) {
    const row = document.createElement('div');
    row.className = 'file-row';

    const left = document.createElement('div');
    left.className = 'file-info';

    const icon = document.createElement('span');
    icon.className = item.isFolder ? 'file-icon folder' : 'file-icon doc';
    icon.textContent = item.isFolder ? '📁' : '📄';
    icon.setAttribute('aria-hidden', 'true');

    const textWrap = document.createElement('div');
    textWrap.className = 'file-text';

    const nameEl = document.createElement('div');
    nameEl.className = 'file-name';
    nameEl.textContent = item.path || item.name;

    const metaEl = document.createElement('div');
    metaEl.className = 'file-meta tabular-nums';
    metaEl.textContent = item.isFolder ? 'Folder' : formatBytes(item.size || 0);

    textWrap.appendChild(nameEl);
    textWrap.appendChild(metaEl);
    left.appendChild(icon);
    left.appendChild(textWrap);
    row.appendChild(left);

    if (!item.isFolder) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'btn btn-secondary';
      btn.textContent = 'Download';
      btn.addEventListener('click', () => downloadItem(item, btn));
      row.appendChild(btn);
    }

    els.fileList.appendChild(row);
  }

  showView('files');
}

async function downloadItem(item, button) {
  if (state.downloading) return;
  state.downloading = true;
  const originalLabel = button.textContent;
  button.disabled = true;
  button.textContent = 'Decrypting…';
  els.downloadStatus.textContent = '';

  try {
    const { blockKey } = await deriveSubkeys(state.contentKey, state.payload.spaceURI);
    const chunks = [];
    for (let i = 0; i < item.blocks.length; i++) {
      const blk = item.blocks[i];
      button.textContent = item.blocks.length > 1 ? `Decrypting ${i + 1}/${item.blocks.length}…` : 'Decrypting…';
      const rec = await fetchSpaceRecord(state.pdsURL, state.payload, BLOCK_COLLECTION, blk.rkey);
      const encrypted = extractRecordBytes(rec?.value?.data);
      if (!encrypted) {
        throw new PublicLinkError('corruptedContent', 'Encrypted file block is missing.');
      }
      const plain = await openBlock(encrypted, blockKey, state.payload.spaceURI, blk.rkey, blk.size, blk.sha256);
      chunks.push(plain);
    }

    const blob = new Blob(chunks, { type: item.mimeType || 'application/octet-stream' });
    const objectURL = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = objectURL;
    link.download = item.name;
    document.body.appendChild(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(objectURL), 5000);
    els.downloadStatus.textContent = `Downloaded and verified “${item.name}”.`;
  } catch (err) {
    els.downloadStatus.textContent = err.message || 'Failed to decrypt file.';
  } finally {
    button.disabled = false;
    button.textContent = originalLabel;
    state.downloading = false;
  }
}

async function handleUnlockSubmit(event) {
  event.preventDefault();
  const password = els.passwordInput.value;
  if (!password) return;

  els.passwordError.hidden = true;
  els.unlockBtn.disabled = true;
  els.unlockBtn.textContent = 'Decrypting…';

  try {
    const contentKey = await unwrapContentKey(state.payload.wrappedKey, password, state.payload.spaceURI);
    const manifest = await openManifest(state.envelope, contentKey, state.payload.spaceURI);
    state.contentKey = contentKey;
    state.manifest = manifest;
    renderManifest(manifest);
  } catch (err) {
    if (err.code === 'expired') {
      showError('Link Expired', `This share link expired on ${formatDate(err.expiresAt)}. Ask the sender for a new link.`);
    } else {
      els.passwordError.textContent = err.message || 'Incorrect password.';
      els.passwordError.hidden = false;
    }
  } finally {
    els.unlockBtn.disabled = false;
    els.unlockBtn.textContent = 'Unlock';
  }
}

async function init() {
  els.title.textContent = 'Encrypted Share Link';
  els.fileCountMeta.textContent = 'The decryption key stays in the URL fragment and is never sent to a server.';
  els.expiryMeta.textContent = '';
  els.downloadStatus.textContent = '';
  els.passwordError.hidden = true;
  els.passwordInput.value = '';

  const payload = parseShareURL(window.location.href);
  if (!payload) {
    els.title.textContent = 'ATProtoDrive Share Link';
    els.subtitle.textContent = 'Zero-knowledge encrypted file sharing';
    showError(
      'Invalid Share Link',
      'This URL is missing its Space reference or decryption key fragment. Make sure you opened the complete link.'
    );
    return;
  }

  state.payload = payload;
  els.openAppBtn.href = `blue.catbird.atprotodrive://link#${payload.fragment}`;
  els.openAppBtn.hidden = false;
  els.subtitle.textContent = payload.spaceDID;

  showView('loading');
  els.loadingText.textContent = 'Resolving sender’s AT Protocol server…';

  try {
    const pdsURL = payload.pdsOverride
      ? payload.pdsOverride.replace(/\/+$/, '')
      : await resolvePDS(payload.spaceDID);
    state.pdsURL = pdsURL;

    els.loadingText.textContent = 'Fetching encrypted snapshot…';
    const rawRecord = await fetchSpaceRecord(pdsURL, payload, MANIFEST_COLLECTION, MANIFEST_RKEY);
    const envelope = parseEnvelope(rawRecord);
    state.envelope = envelope;

    if (envelope.expiresAt) {
      const expDate = new Date(envelope.expiresAt);
      if (Number.isNaN(expDate.getTime()) || Date.now() >= expDate.getTime()) {
        showError('Link Expired', `This share link expired on ${formatDate(expDate)}. Ask the sender for a new link.`);
        return;
      }
    }

    if (payload.passwordProtected) {
      els.title.textContent = 'Password Protected Link';
      els.subtitle.textContent = envelope.expiresAt
        ? `Expires ${formatDate(new Date(envelope.expiresAt))}`
        : 'Encrypted snapshot';
      showView('password');
      els.passwordInput.focus();
      return;
    }

    const manifest = await openManifest(envelope, payload.contentKey, payload.spaceURI);
    state.contentKey = payload.contentKey;
    state.manifest = manifest;
    renderManifest(manifest);
  } catch (err) {
    if (err.code === 'unavailable') {
      showError('Link Unavailable', err.message);
    } else if (err.code === 'expired') {
      showError('Link Expired', `This share link expired on ${formatDate(err.expiresAt)}. Ask the sender for a new link.`);
    } else {
      showError('Cannot Open Link', err.message || 'An unexpected error occurred while decrypting this link.');
    }
  }
}

els.passwordForm.addEventListener('submit', handleUnlockSubmit);
els.toggleVisBtn.addEventListener('click', () => {
  const hidden = els.passwordInput.type === 'password';
  els.passwordInput.type = hidden ? 'text' : 'password';
  els.toggleVisBtn.textContent = hidden ? 'Hide' : 'Show';
});

window.addEventListener('hashchange', () => {
  init();
});

init();
