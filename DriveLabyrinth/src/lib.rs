//! A narrow macOS bridge to the sibling Labyrinth package.

#[cfg(feature = "recovery-cli")]
pub mod recovery;
use aes::cipher::{KeyInit, inout::InOutBuf};
use aes_gcm::{Aes256Gcm, aead::AeadInOut};
use labyrinth::{
    aead::{
        self,
        dndk_gcm::{self, KC_LEN, NONCE_LEN, TAG_LEN},
    },
    encoding,
    recovery_code::{CodeVersion, RecoveryCode},
};
use subtle::ConstantTimeEq;
use zeroize::{Zeroize, Zeroizing};

const MAGIC: &[u8; 8] = b"ATDLOCK\x01";
const HEADER_LEN: usize = 24;
const MAX_FRAME: usize = 1 << 20;
const OVERHEAD: usize = 73;
const DOMAIN: &[u8] = b"blue.catbird.drive.archive.v1";
const SPACE_SALT_LEN: usize = 16;
const SPACE_ENC_PREFIX: &[u8] = b"blue.catbird.drive.space.v2.enc|";
const SPACE_RKEY_PREFIX: &[u8] = b"blue.catbird.drive.space.v2.rkey|";
const SPACE_V3_WRAP_PREFIX: &[u8] = b"blue.catbird.drive.space.v3.wrap|";
const MAX_V3_INPUT: usize = 4 << 20;
const MAX_SPACE_URI: usize = 1024;
const MAX_LABEL: usize = 1024;
const MAX_AAD: usize = 2048;
const MAX_CLEAR_LEN: usize = 64 * 1024;

fn ffi_guard<F: FnOnce() -> usize>(f: F) -> usize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or(0)
}

fn ffi_guard_ptr<T, F: FnOnce() -> *mut T>(f: F) -> *mut T {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or(std::ptr::null_mut())
}

const _: () = assert!(1 + NONCE_LEN + TAG_LEN + KC_LEN == OVERHEAD);

fn encode_hex_32(bytes: &[u8; 32], output: &mut [u8]) -> Option<usize> {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    if output.len() < 64 {
        return None;
    }
    for (i, &b) in bytes.iter().enumerate() {
        output[2 * i] = HEX[(b >> 4) as usize];
        output[2 * i + 1] = HEX[(b & 0x0f) as usize];
    }
    Some(64)
}

fn seal_dndk_into(key: &[u8; 32], aad: &[u8], pt: &[u8], out: &mut [u8]) -> Option<usize> {
    let total = pt.len().checked_add(OVERHEAD)?;
    if out.len() < total {
        return None;
    }
    let mut nonce = [0u8; NONCE_LEN];
    encoding::random(&mut nonce).ok()?;
    let derived = dndk_gcm::derive(true, key, &nonce).ok()?;
    let kc = derived.key_commit.as_ref()?;
    let gcm = Aes256Gcm::new((&derived.derived_key).into());

    let ct_start = 1 + NONCE_LEN;
    let ct_end = ct_start + pt.len();
    let tag_end = ct_end + TAG_LEN;

    out[0] = aead::Suite::DndkGcm as u8;
    out[1..ct_start].copy_from_slice(&nonce);

    let inout = InOutBuf::new(pt, &mut out[ct_start..ct_end]).ok()?;
    let tag = match gcm.encrypt_inout_detached((&derived.gcm_iv).into(), aad, inout) {
        Ok(tag) => tag,
        Err(_) => {
            out[..total].zeroize();
            return None;
        }
    };
    out[ct_end..tag_end].copy_from_slice(tag.as_slice());
    out[tag_end..total].copy_from_slice(kc);
    Some(total)
}

fn open_dndk_into(key: &[u8; 32], aad: &[u8], ct: &[u8], out: &mut [u8]) -> Option<usize> {
    let pt_len = ct.len().checked_sub(OVERHEAD)?;
    if out.len() < pt_len || ct[0] != aead::Suite::DndkGcm as u8 {
        return None;
    }
    let nonce_end = 1 + NONCE_LEN;
    let body_end = ct.len() - TAG_LEN - KC_LEN;
    let tag_end = ct.len() - KC_LEN;

    let nonce = &ct[1..nonce_end];
    let body = &ct[nonce_end..body_end];
    let tag: &[u8; TAG_LEN] = ct[body_end..tag_end].try_into().ok()?;
    let kc = &ct[tag_end..];

    let derived = dndk_gcm::derive(true, key, nonce).ok()?;
    let expected_kc = derived.key_commit.as_ref()?;
    if !bool::from(expected_kc[..].ct_eq(kc)) {
        return None;
    }

    let gcm = Aes256Gcm::new((&derived.derived_key).into());
    let inout = InOutBuf::new(body, &mut out[..pt_len]).ok()?;
    if gcm
        .decrypt_inout_detached((&derived.gcm_iv).into(), aad, inout, tag.into())
        .is_err()
    {
        out[..pt_len].zeroize();
        return None;
    }
    Some(pt_len)
}

fn aead_dndk_into(
    open: bool,
    key: &[u8; 32],
    aad: &[u8],
    input: &[u8],
    out: &mut [u8],
) -> Option<usize> {
    if open {
        open_dndk_into(key, aad, input, out)
    } else {
        seal_dndk_into(key, aad, input, out)
    }
}

fn parse_v2_code(recovery: &[u8]) -> Option<RecoveryCode> {
    let code = RecoveryCode::parse(std::str::from_utf8(recovery).ok()?).ok()?;
    if code.version() != CodeVersion::V2 {
        return None;
    }
    Some(code)
}

fn derive_space_key_from_code(
    code: &RecoveryCode,
    salt: &[u8],
    space_uri: &[u8],
    prefix: &[u8],
) -> Option<Zeroizing<[u8; 32]>> {
    if salt.len() != SPACE_SALT_LEN || !(1..=MAX_SPACE_URI).contains(&space_uri.len()) {
        return None;
    }
    let mut info = Zeroizing::new(Vec::with_capacity(prefix.len() + space_uri.len()));
    info.extend_from_slice(prefix);
    info.extend_from_slice(space_uri);
    let mut key = Zeroizing::new([0u8; 32]);
    encoding::kdf(code.entropy_chars(), Some(salt), &info, key.as_mut());
    Some(key)
}

fn derive_space_key(
    recovery: &[u8],
    salt: &[u8],
    space_uri: &[u8],
    prefix: &[u8],
) -> Option<Zeroizing<[u8; 32]>> {
    if salt.len() != SPACE_SALT_LEN || !(1..=MAX_SPACE_URI).contains(&space_uri.len()) {
        return None;
    }
    let code = parse_v2_code(recovery)?;
    derive_space_key_from_code(&code, salt, space_uri, prefix)
}

/// Session-scoped archive key derived once from a recovery code and archive header.
/// Automatically zeroizes the derived key material on drop.
pub struct AtdArchiveSession {
    header: [u8; HEADER_LEN],
    key: Zeroizing<[u8; 32]>,
}

impl AtdArchiveSession {
    pub(crate) fn new(recovery: &[u8], header: &[u8]) -> Option<Self> {
        if header.len() != HEADER_LEN || !header.starts_with(MAGIC) {
            return None;
        }
        let code = parse_v2_code(recovery)?;
        let mut header_arr = [0u8; HEADER_LEN];
        header_arr.copy_from_slice(header);
        let mut key = Zeroizing::new([0u8; 32]);
        encoding::kdf(
            code.entropy_chars(),
            Some(&header_arr[MAGIC.len()..]),
            DOMAIN,
            key.as_mut(),
        );
        Some(Self {
            header: header_arr,
            key,
        })
    }

    pub(crate) fn transform_into(
        &self,
        open: bool,
        index: u64,
        kind: u8,
        input: &[u8],
        output: &mut [u8],
    ) -> Option<usize> {
        if !(1..=4).contains(&kind) {
            return None;
        }
        let length = input.len().checked_sub(if open { OVERHEAD } else { 0 })?;
        if !(1..=MAX_FRAME).contains(&length) {
            return None;
        }
        let mut aad = [0u8; HEADER_LEN + 8 + 1 + 4];
        aad[..HEADER_LEN].copy_from_slice(&self.header);
        aad[HEADER_LEN..HEADER_LEN + 8].copy_from_slice(&index.to_be_bytes());
        aad[HEADER_LEN + 8] = kind;
        aad[HEADER_LEN + 9..HEADER_LEN + 13].copy_from_slice(&(length as u32).to_be_bytes());
        aead_dndk_into(open, &self.key, &aad, input, output)
    }

    #[cfg(test)]
    pub(crate) fn transform(
        &self,
        open: bool,
        index: u64,
        kind: u8,
        input: &[u8],
    ) -> Option<Zeroizing<Vec<u8>>> {
        let out_len = if open {
            input.len().checked_sub(OVERHEAD)?
        } else {
            input.len().checked_add(OVERHEAD)?
        };
        let mut out = Zeroizing::new(vec![0u8; out_len]);
        let written = self.transform_into(open, index, kind, input, &mut out)?;
        out.truncate(written);
        Some(out)
    }
}

/// Session-scoped live Space keys derived once from a recovery code, salt, and Space URI.
/// Automatically zeroizes derived encryption and record-key material on drop.
pub struct AtdSpaceSession {
    enc_key: Zeroizing<[u8; 32]>,
    rkey_key: Zeroizing<[u8; 32]>,
}

impl AtdSpaceSession {
    pub(crate) fn new(recovery: &[u8], salt: &[u8], space_uri: &[u8]) -> Option<Self> {
        if salt.len() != SPACE_SALT_LEN || !(1..=MAX_SPACE_URI).contains(&space_uri.len()) {
            return None;
        }
        let code = parse_v2_code(recovery)?;
        let enc_key = derive_space_key_from_code(&code, salt, space_uri, SPACE_ENC_PREFIX)?;
        let rkey_key = derive_space_key_from_code(&code, salt, space_uri, SPACE_RKEY_PREFIX)?;
        Some(Self { enc_key, rkey_key })
    }

    pub(crate) fn rkey_into(&self, label: &[u8], output: &mut [u8]) -> Option<usize> {
        if !(1..=MAX_LABEL).contains(&label.len()) {
            return None;
        }
        let tag = encoding::mac(label, &*self.rkey_key);
        encode_hex_32(&tag, output)
    }

    pub(crate) fn aead_into(
        &self,
        open: bool,
        aad: &[u8],
        input: &[u8],
        output: &mut [u8],
    ) -> Option<usize> {
        if !(1..=MAX_AAD).contains(&aad.len()) {
            return None;
        }
        let plain_len = input.len().checked_sub(if open { OVERHEAD } else { 0 })?;
        if !(1..=MAX_FRAME).contains(&plain_len) {
            return None;
        }
        aead_dndk_into(open, &self.enc_key, aad, input, output)
    }
}

fn space_rkey_into(
    recovery: &[u8],
    salt: &[u8],
    space_uri: &[u8],
    label: &[u8],
    output: &mut [u8],
) -> Option<usize> {
    if !(1..=MAX_LABEL).contains(&label.len()) || output.len() < 64 {
        return None;
    }
    let key = derive_space_key(recovery, salt, space_uri, SPACE_RKEY_PREFIX)?;
    let tag = encoding::mac(label, &*key);
    encode_hex_32(&tag, output)
}

#[cfg(test)]
fn space_rkey(
    recovery: &[u8],
    salt: &[u8],
    space_uri: &[u8],
    label: &[u8],
) -> Option<Zeroizing<String>> {
    let mut buf = [0u8; 64];
    space_rkey_into(recovery, salt, space_uri, label, &mut buf)?;
    Some(Zeroizing::new(String::from_utf8(buf.to_vec()).ok()?))
}

fn space_aead_into(
    open: bool,
    recovery: &[u8],
    salt: &[u8],
    space_uri: &[u8],
    aad: &[u8],
    input: &[u8],
    output: &mut [u8],
) -> Option<usize> {
    if !(1..=MAX_AAD).contains(&aad.len()) {
        return None;
    }
    let plain_len = input.len().checked_sub(if open { OVERHEAD } else { 0 })?;
    if !(1..=MAX_FRAME).contains(&plain_len) {
        return None;
    }
    let key = derive_space_key(recovery, salt, space_uri, SPACE_ENC_PREFIX)?;
    aead_dndk_into(open, &key, aad, input, output)
}

#[cfg(test)]
fn space_aead(
    open: bool,
    recovery: &[u8],
    salt: &[u8],
    space_uri: &[u8],
    aad: &[u8],
    input: &[u8],
) -> Option<Zeroizing<Vec<u8>>> {
    let out_len = if open {
        input.len().checked_sub(OVERHEAD)?
    } else {
        input.len().checked_add(OVERHEAD)?
    };
    let mut out = Zeroizing::new(vec![0u8; out_len]);
    let written = space_aead_into(open, recovery, salt, space_uri, aad, input, &mut out)?;
    out.truncate(written);
    Some(out)
}

fn v3_aead_into(
    open: bool,
    key: &[u8; 32],
    aad: &[u8],
    input: &[u8],
    output: &mut [u8],
) -> Option<usize> {
    let plain_len = input.len().checked_sub(if open { OVERHEAD } else { 0 })?;
    if !(1..=MAX_V3_INPUT).contains(&plain_len) {
        return None;
    }
    aead_dndk_into(open, key, aad, input, output)
}

fn code() -> Option<Zeroizing<String>> {
    Some(Zeroizing::new(
        RecoveryCode::generate_v2().ok()?.format_grouped(),
    ))
}

#[cfg(test)]
fn transform(
    open: bool,
    recovery: &[u8],
    header: &[u8],
    index: u64,
    kind: u8,
    input: &[u8],
) -> Option<Zeroizing<Vec<u8>>> {
    let session = AtdArchiveSession::new(recovery, header)?;
    session.transform(open, index, kind, input)
}

/// Erase a temporary caller-owned secret buffer after use, up to 64 KiB (`MAX_CLEAR_LEN`).
///
/// # Safety
/// `bytes` must be exclusively writable for at least `len.min(65_536)` bytes when non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_clear(bytes: *mut u8, len: usize) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !bytes.is_null() && len > 0 {
            let clear_len = len.min(MAX_CLEAR_LEN);
            // SAFETY: The secret buffer is lent exclusively by the caller for at least `clear_len` bytes.
            unsafe { std::slice::from_raw_parts_mut(bytes, clear_len) }.zeroize();
        }
    }));
}

/// Generate a grouped offline code into a caller-owned buffer. No NUL appended.
///
/// # Safety
/// `output` must be writable for `capacity` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_generate(output: *mut u8, capacity: usize) -> usize {
    ffi_guard(|| {
        if output.is_null() || capacity < 49 {
            return 0;
        }
        let Some(grouped) = code() else {
            return 0;
        };
        if grouped.len() != 49 {
            return 0;
        }
        // SAFETY: The caller provides capacity bytes, checked against the exact length.
        unsafe { std::ptr::copy_nonoverlapping(grouped.as_ptr(), output, grouped.len()) };
        grouped.len()
    })
}

/// Derive a session-scoped archive key from a recovery code and 24-byte archive header.
/// Returns NULL on any error. Caller must release with `atd_labyrinth_archive_session_free`.
///
/// # Safety
/// `recovery` and `header` must be readable for their indicated lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_archive_session_new(
    recovery: *const u8,
    recovery_len: usize,
    header: *const u8,
    header_len: usize,
) -> *mut AtdArchiveSession {
    ffi_guard_ptr(|| {
        if recovery.is_null()
            || header.is_null()
            || !(1..=256).contains(&recovery_len)
            || header_len != HEADER_LEN
        {
            return std::ptr::null_mut();
        }
        // SAFETY: Caller lends non-null input slices only for the duration of this call.
        let session = unsafe {
            AtdArchiveSession::new(
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(header, header_len),
            )
        };
        match session {
            Some(s) => Box::into_raw(Box::new(s)),
            None => std::ptr::null_mut(),
        }
    })
}

/// Seal or open an archive frame using a pre-derived archive session key, writing
/// directly into `output` without intermediate heap allocation.
/// Returns the number of output bytes written, or 0 on any error.
///
/// # Safety
/// `session` must be a valid pointer returned by `atd_labyrinth_archive_session_new`
/// and not yet freed. `input` must be readable for `input_len` bytes and `output`
/// exclusively writable for `capacity` bytes without overlapping `input`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_archive_session_frame(
    session: *const AtdArchiveSession,
    open: bool,
    index: u64,
    kind: u8,
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    ffi_guard(|| {
        if session.is_null()
            || input.is_null()
            || output.is_null()
            || input_len == 0
            || input_len > MAX_FRAME + OVERHEAD
        {
            return 0;
        }
        // SAFETY: Caller guarantees valid session pointer and disjoint input/output slices.
        unsafe {
            (&*session)
                .transform_into(
                    open,
                    index,
                    kind,
                    std::slice::from_raw_parts(input, input_len),
                    std::slice::from_raw_parts_mut(output, capacity),
                )
                .unwrap_or(0)
        }
    })
}

/// Zeroize and free an archive session created by `atd_labyrinth_archive_session_new`.
///
/// # Safety
/// `session` must be NULL or a pointer returned by `atd_labyrinth_archive_session_new`
/// that has not yet been freed and is no longer referenced by any thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_archive_session_free(session: *mut AtdArchiveSession) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !session.is_null() {
            // SAFETY: Reconstructs the Box allocated in atd_labyrinth_archive_session_new and drops it,
            // zeroizing the inner Zeroizing<[u8; 32]> key.
            unsafe { drop(Box::from_raw(session)) };
        }
    }));
}

/// Return the number of output bytes, or zero on any error. Empty frames are invalid.
///
/// # Safety
/// The three input buffers must be readable for their indicated lengths and
/// `output` writable for `capacity` bytes. No pointer is retained after return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_frame(
    open: bool,
    recovery: *const u8,
    recovery_len: usize,
    header: *const u8,
    header_len: usize,
    index: u64,
    kind: u8,
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    ffi_guard(|| {
        if recovery.is_null()
            || header.is_null()
            || input.is_null()
            || output.is_null()
            || !(1..=256).contains(&recovery_len)
            || header_len != HEADER_LEN
            || input_len == 0
            || input_len > MAX_FRAME + OVERHEAD
        {
            return 0;
        }
        // SAFETY: Swift lends non-null buffers only for the duration of this call.
        unsafe {
            let Some(session) = AtdArchiveSession::new(
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(header, header_len),
            ) else {
                return 0;
            };
            session
                .transform_into(
                    open,
                    index,
                    kind,
                    std::slice::from_raw_parts(input, input_len),
                    std::slice::from_raw_parts_mut(output, capacity),
                )
                .unwrap_or(0)
        }
    })
}

/// Derive session-scoped live Space keys from a recovery code, 16-byte salt, and Space URI.
/// Returns NULL on any error. Caller must release with `atd_labyrinth_space_session_free`.
///
/// # Safety
/// All input buffers must be readable for their indicated lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_space_session_new(
    recovery: *const u8,
    recovery_len: usize,
    salt: *const u8,
    salt_len: usize,
    space_uri: *const u8,
    space_uri_len: usize,
) -> *mut AtdSpaceSession {
    ffi_guard_ptr(|| {
        if recovery.is_null()
            || salt.is_null()
            || space_uri.is_null()
            || !(1..=256).contains(&recovery_len)
            || salt_len != SPACE_SALT_LEN
            || !(1..=MAX_SPACE_URI).contains(&space_uri_len)
        {
            return std::ptr::null_mut();
        }
        // SAFETY: Caller lends non-null input slices only for the duration of this call.
        let session = unsafe {
            AtdSpaceSession::new(
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(salt, salt_len),
                std::slice::from_raw_parts(space_uri, space_uri_len),
            )
        };
        match session {
            Some(s) => Box::into_raw(Box::new(s)),
            None => std::ptr::null_mut(),
        }
    })
}

/// Derive a 64-byte lowercase hex HMAC-SHA256 record key using a pre-derived Space session.
/// Returns 64 on success or 0 on any error. No NUL terminator is appended.
///
/// # Safety
/// `session` must be a valid pointer returned by `atd_labyrinth_space_session_new`
/// and not yet freed. `label` must be readable for `label_len` bytes and `output`
/// writable for `capacity` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_space_session_rkey(
    session: *const AtdSpaceSession,
    label: *const u8,
    label_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    ffi_guard(|| {
        if session.is_null()
            || label.is_null()
            || output.is_null()
            || !(1..=MAX_LABEL).contains(&label_len)
            || capacity < 64
        {
            return 0;
        }
        // SAFETY: Caller guarantees valid session pointer and buffer bounds.
        unsafe {
            (&*session)
                .rkey_into(
                    std::slice::from_raw_parts(label, label_len),
                    std::slice::from_raw_parts_mut(output, capacity),
                )
                .unwrap_or(0)
        }
    })
}

/// Seal or open a live encrypted Space payload using a pre-derived Space session,
/// writing directly into `output` without intermediate heap allocation.
/// Returns the number of output bytes written, or 0 on any error.
///
/// # Safety
/// `session` must be a valid pointer returned by `atd_labyrinth_space_session_new`
/// and not yet freed. `aad` and `input` must be readable for their indicated lengths,
/// and `output` exclusively writable for `capacity` bytes without overlapping `input`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_space_session_aead(
    session: *const AtdSpaceSession,
    open: bool,
    aad: *const u8,
    aad_len: usize,
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    ffi_guard(|| {
        if session.is_null()
            || aad.is_null()
            || input.is_null()
            || output.is_null()
            || !(1..=MAX_AAD).contains(&aad_len)
            || input_len == 0
            || input_len > MAX_FRAME + OVERHEAD
        {
            return 0;
        }
        // SAFETY: Caller guarantees valid session pointer and disjoint input/output slices.
        unsafe {
            (&*session)
                .aead_into(
                    open,
                    std::slice::from_raw_parts(aad, aad_len),
                    std::slice::from_raw_parts(input, input_len),
                    std::slice::from_raw_parts_mut(output, capacity),
                )
                .unwrap_or(0)
        }
    })
}

/// Zeroize and free a Space session created by `atd_labyrinth_space_session_new`.
///
/// # Safety
/// `session` must be NULL or a pointer returned by `atd_labyrinth_space_session_new`
/// that has not yet been freed and is no longer referenced by any thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_space_session_free(session: *mut AtdSpaceSession) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !session.is_null() {
            // SAFETY: Reconstructs the Box allocated in atd_labyrinth_space_session_new and drops it,
            // zeroizing the inner Zeroizing<[u8; 32]> keys.
            unsafe { drop(Box::from_raw(session)) };
        }
    }));
}

/// Derive a 64-byte lowercase hex HMAC-SHA256 record key for a live encrypted Space.
/// Returns 64 on success or 0 on any error. No NUL terminator is appended.
///
/// # Safety
/// All input buffers must be readable for their indicated lengths and `output`
/// must be writable for `capacity` bytes. No pointer is retained after return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_space_rkey(
    recovery: *const u8,
    recovery_len: usize,
    salt: *const u8,
    salt_len: usize,
    space_uri: *const u8,
    space_uri_len: usize,
    label: *const u8,
    label_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    ffi_guard(|| {
        if recovery.is_null()
            || salt.is_null()
            || space_uri.is_null()
            || label.is_null()
            || output.is_null()
            || !(1..=256).contains(&recovery_len)
            || salt_len != SPACE_SALT_LEN
            || !(1..=MAX_SPACE_URI).contains(&space_uri_len)
            || !(1..=MAX_LABEL).contains(&label_len)
            || capacity < 64
        {
            return 0;
        }
        // SAFETY: Swift lends non-null buffers only for the duration of this call.
        unsafe {
            space_rkey_into(
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(salt, salt_len),
                std::slice::from_raw_parts(space_uri, space_uri_len),
                std::slice::from_raw_parts(label, label_len),
                std::slice::from_raw_parts_mut(output, capacity),
            )
            .unwrap_or(0)
        }
    })
}

/// Seal or open a live encrypted Space payload using Labyrinth v1.1 DNDK-GCM.
/// Returns the number of output bytes written, or 0 on any error.
///
/// # Safety
/// All input buffers must be readable for their indicated lengths and `output`
/// must be writable for `capacity` bytes. No pointer is retained after return.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_space_aead(
    open: bool,
    recovery: *const u8,
    recovery_len: usize,
    salt: *const u8,
    salt_len: usize,
    space_uri: *const u8,
    space_uri_len: usize,
    aad: *const u8,
    aad_len: usize,
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    ffi_guard(|| {
        if recovery.is_null()
            || salt.is_null()
            || space_uri.is_null()
            || aad.is_null()
            || input.is_null()
            || output.is_null()
            || !(1..=256).contains(&recovery_len)
            || salt_len != SPACE_SALT_LEN
            || !(1..=MAX_SPACE_URI).contains(&space_uri_len)
            || !(1..=MAX_AAD).contains(&aad_len)
            || input_len == 0
            || input_len > MAX_FRAME + OVERHEAD
        {
            return 0;
        }
        // SAFETY: Swift lends non-null buffers only for the duration of this call.
        unsafe {
            space_aead_into(
                open,
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(salt, salt_len),
                std::slice::from_raw_parts(space_uri, space_uri_len),
                std::slice::from_raw_parts(aad, aad_len),
                std::slice::from_raw_parts(input, input_len),
                std::slice::from_raw_parts_mut(output, capacity),
            )
            .unwrap_or(0)
        }
    })
}

/// Derive the 32-byte key that wraps a storage v3 drive key.
/// Returns 32 on success or 0 on any error. The caller must clear `output`.
///
/// # Safety
/// All input buffers must be readable for their indicated lengths and `output`
/// must be writable for `capacity` bytes. No pointer is retained after return.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_v3_wrapping_key(
    recovery: *const u8,
    recovery_len: usize,
    salt: *const u8,
    salt_len: usize,
    space_uri: *const u8,
    space_uri_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    ffi_guard(|| {
        if recovery.is_null()
            || salt.is_null()
            || space_uri.is_null()
            || output.is_null()
            || !(1..=256).contains(&recovery_len)
            || salt_len != SPACE_SALT_LEN
            || !(1..=MAX_SPACE_URI).contains(&space_uri_len)
            || capacity < 32
        {
            return 0;
        }
        // SAFETY: Swift lends non-null buffers only for the duration of this call.
        let result = unsafe {
            derive_space_key(
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(salt, salt_len),
                std::slice::from_raw_parts(space_uri, space_uri_len),
                SPACE_V3_WRAP_PREFIX,
            )
        };
        let Some(key) = result else {
            return 0;
        };
        // SAFETY: key is a fresh local array and output holds at least 32 bytes.
        unsafe { std::ptr::copy_nonoverlapping(key.as_ptr(), output, key.len()) };
        key.len()
    })
}

/// Seal or open a storage v3 record or part under a 32-byte key.
/// Returns the number of output bytes written, or 0 on any error.
///
/// # Safety
/// All input buffers must be readable for their indicated lengths and `output`
/// must be writable for `capacity` bytes. No pointer is retained after return.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_v3_aead(
    open: bool,
    key: *const u8,
    key_len: usize,
    aad: *const u8,
    aad_len: usize,
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    ffi_guard(|| {
        if key.is_null()
            || aad.is_null()
            || input.is_null()
            || output.is_null()
            || key_len != 32
            || !(1..=MAX_AAD).contains(&aad_len)
            || input_len == 0
            || input_len > MAX_V3_INPUT + OVERHEAD
        {
            return 0;
        }
        let mut secret = Zeroizing::new([0u8; 32]);
        // SAFETY: Swift lends non-null buffers only for the duration of this call.
        unsafe {
            secret.copy_from_slice(std::slice::from_raw_parts(key, key_len));
            v3_aead_into(
                open,
                &secret,
                std::slice::from_raw_parts(aad, aad_len),
                std::slice::from_raw_parts(input, input_len),
                std::slice::from_raw_parts_mut(output, capacity),
            )
            .unwrap_or(0)
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_matching_offline_code_and_context_open_a_frame() {
        let first = code().unwrap();
        assert_eq!(first.len(), 49);
        let recovery = first.as_bytes();
        let mut header = [0u8; HEADER_LEN];
        header[..8].copy_from_slice(MAGIC);
        let plain = b"sample data";
        let frame = transform(false, recovery, &header, 4, 1, plain).unwrap();
        assert_eq!(frame.len(), plain.len() + OVERHEAD);
        let again = transform(false, recovery, &header, 4, 1, plain).unwrap();
        assert_ne!(frame, again);
        assert_eq!(
            transform(true, recovery, &header, 4, 1, &frame)
                .unwrap()
                .as_slice(),
            plain
        );
        assert!(transform(true, code().unwrap().as_bytes(), &header, 4, 1, &frame).is_none());
        assert!(transform(true, recovery, &header, 5, 1, &frame).is_none());
        assert!(transform(true, recovery, &header, 4, 2, &frame).is_none());
        assert!(transform(true, recovery, &header, 4, 1, &frame[..frame.len() - 1]).is_none());
        header[12] ^= 1;
        assert!(transform(true, recovery, &header, 4, 1, &frame).is_none());
        assert!(
            transform(
                false,
                RecoveryCode::generate().unwrap().as_str().as_bytes(),
                &header,
                4,
                1,
                plain
            )
            .is_none()
        );
    }

    #[test]
    fn bridge_respects_output_capacity_and_rejects_invalid_lengths() {
        let mut out = [0u8; 49];
        // SAFETY: All non-null buffers are local arrays sized as indicated.
        unsafe {
            assert_eq!(atd_labyrinth_generate(out.as_mut_ptr(), 48), 0);
            assert_eq!(atd_labyrinth_generate(out.as_mut_ptr(), 49), 49);
            assert_eq!(
                atd_labyrinth_frame(
                    false,
                    out.as_ptr(),
                    out.len(),
                    std::ptr::null(),
                    0,
                    0,
                    3,
                    out.as_ptr(),
                    out.len(),
                    std::ptr::null_mut(),
                    0
                ),
                0
            );
        }
    }

    #[test]
    fn space_rkey_is_deterministic_domain_separated_and_v2_only() {
        let first = code().unwrap();
        let second = code().unwrap();
        let salt_a = [0x11u8; SPACE_SALT_LEN];
        let salt_b = [0x22u8; SPACE_SALT_LEN];
        let uri_a = b"at:space/did:plc:alice/blue.catbird.drive.library/self";
        let uri_b = b"at:space/did:plc:bob/blue.catbird.drive.library/self";
        let label_a = b"block|deadbeef";
        let label_b = b"block|cafebabe";

        let r1 = space_rkey(first.as_bytes(), &salt_a, uri_a, label_a).unwrap();
        let r2 = space_rkey(first.as_bytes(), &salt_a, uri_a, label_a).unwrap();
        assert_eq!(r1.as_str(), r2.as_str());
        assert_eq!(r1.len(), 64);
        assert!(
            r1.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        );

        assert_ne!(
            r1.as_str(),
            space_rkey(second.as_bytes(), &salt_a, uri_a, label_a)
                .unwrap()
                .as_str()
        );
        assert_ne!(
            r1.as_str(),
            space_rkey(first.as_bytes(), &salt_b, uri_a, label_a)
                .unwrap()
                .as_str()
        );
        assert_ne!(
            r1.as_str(),
            space_rkey(first.as_bytes(), &salt_a, uri_b, label_a)
                .unwrap()
                .as_str()
        );
        assert_ne!(
            r1.as_str(),
            space_rkey(first.as_bytes(), &salt_a, uri_a, label_b)
                .unwrap()
                .as_str()
        );
        assert!(space_rkey(first.as_bytes(), &[0u8; 15], uri_a, label_a).is_none());
        assert!(space_rkey(first.as_bytes(), &salt_a, b"", label_a).is_none());
        assert!(space_rkey(first.as_bytes(), &salt_a, uri_a, b"").is_none());
        assert!(
            space_rkey(
                RecoveryCode::generate().unwrap().as_str().as_bytes(),
                &salt_a,
                uri_a,
                label_a
            )
            .is_none()
        );

        let mut buf = [0u8; 64];
        // SAFETY: All local buffers match their stated sizes.
        unsafe {
            assert_eq!(
                atd_labyrinth_space_rkey(
                    first.as_ptr(),
                    first.len(),
                    salt_a.as_ptr(),
                    salt_a.len(),
                    uri_a.as_ptr(),
                    uri_a.len(),
                    label_a.as_ptr(),
                    label_a.len(),
                    buf.as_mut_ptr(),
                    63
                ),
                0
            );
            assert_eq!(
                atd_labyrinth_space_rkey(
                    first.as_ptr(),
                    first.len(),
                    salt_a.as_ptr(),
                    salt_a.len(),
                    uri_a.as_ptr(),
                    uri_a.len(),
                    label_a.as_ptr(),
                    label_a.len(),
                    buf.as_mut_ptr(),
                    64
                ),
                64
            );
            assert_eq!(&buf[..], r1.as_bytes());
        }
    }

    #[test]
    fn space_aead_binds_code_salt_uri_and_aad() {
        let first = code().unwrap();
        let second = code().unwrap();
        let salt_a = [0x33u8; SPACE_SALT_LEN];
        let salt_b = [0x44u8; SPACE_SALT_LEN];
        let uri_a = b"at:space/did:plc:alice/blue.catbird.drive.library/self";
        let uri_b = b"at:space/did:plc:alice/blue.catbird.drive.library/other";
        let aad = b"blue.catbird.drive.space.v2|block|ctx";
        let plain = b"classified live space bytes";

        let ct1 = space_aead(false, first.as_bytes(), &salt_a, uri_a, aad, plain).unwrap();
        let ct2 = space_aead(false, first.as_bytes(), &salt_a, uri_a, aad, plain).unwrap();
        assert_eq!(ct1.len(), plain.len() + OVERHEAD);
        assert_ne!(ct1.as_slice(), ct2.as_slice());

        let opened = space_aead(true, first.as_bytes(), &salt_a, uri_a, aad, &ct1).unwrap();
        assert_eq!(opened.as_slice(), plain);

        assert!(space_aead(true, second.as_bytes(), &salt_a, uri_a, aad, &ct1).is_none());
        assert!(space_aead(true, first.as_bytes(), &salt_b, uri_a, aad, &ct1).is_none());
        assert!(space_aead(true, first.as_bytes(), &salt_a, uri_b, aad, &ct1).is_none());
        assert!(space_aead(true, first.as_bytes(), &salt_a, uri_a, b"wrong-aad", &ct1).is_none());
        assert!(
            space_aead(
                true,
                first.as_bytes(),
                &salt_a,
                uri_a,
                aad,
                &ct1[..ct1.len() - 1]
            )
            .is_none()
        );
        assert!(
            space_aead(
                false,
                RecoveryCode::generate().unwrap().as_str().as_bytes(),
                &salt_a,
                uri_a,
                aad,
                plain
            )
            .is_none()
        );

        let mut ct_buf = vec![0u8; plain.len() + OVERHEAD];
        let mut pt_buf = vec![0u8; plain.len()];
        // SAFETY: All local buffers match their stated sizes.
        unsafe {
            assert_eq!(
                atd_labyrinth_space_aead(
                    false,
                    first.as_ptr(),
                    first.len(),
                    salt_a.as_ptr(),
                    salt_a.len(),
                    uri_a.as_ptr(),
                    uri_a.len(),
                    aad.as_ptr(),
                    aad.len(),
                    plain.as_ptr(),
                    plain.len(),
                    ct_buf.as_mut_ptr(),
                    ct_buf.len() - 1
                ),
                0
            );
            let n = atd_labyrinth_space_aead(
                false,
                first.as_ptr(),
                first.len(),
                salt_a.as_ptr(),
                salt_a.len(),
                uri_a.as_ptr(),
                uri_a.len(),
                aad.as_ptr(),
                aad.len(),
                plain.as_ptr(),
                plain.len(),
                ct_buf.as_mut_ptr(),
                ct_buf.len(),
            );
            assert_eq!(n, ct_buf.len());
            let m = atd_labyrinth_space_aead(
                true,
                first.as_ptr(),
                first.len(),
                salt_a.as_ptr(),
                salt_a.len(),
                uri_a.as_ptr(),
                uri_a.len(),
                aad.as_ptr(),
                aad.len(),
                ct_buf.as_ptr(),
                ct_buf.len(),
                pt_buf.as_mut_ptr(),
                pt_buf.len(),
            );
            assert_eq!(m, plain.len());
            assert_eq!(&pt_buf[..], plain);
        }
    }

    fn v3_key(code: &[u8], salt: &[u8], uri: &[u8]) -> (usize, [u8; 32]) {
        let mut out = [0u8; 32];
        // SAFETY: All buffers are local slices passed with their own lengths.
        let written = unsafe {
            atd_labyrinth_v3_wrapping_key(
                code.as_ptr(),
                code.len(),
                salt.as_ptr(),
                salt.len(),
                uri.as_ptr(),
                uri.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        (written, out)
    }

    #[test]
    fn v3_wrapping_key_binds_code_salt_and_space() {
        let (first, second) = (code().unwrap(), code().unwrap());
        let (salt, uri) = ([1u8; SPACE_SALT_LEN], b"at:space/did:plc:a/x/main");
        let base = v3_key(first.as_bytes(), &salt, uri);
        assert_eq!(base.0, 32);
        assert_eq!(base, v3_key(first.as_bytes(), &salt, uri));
        assert_ne!(base.1, v3_key(second.as_bytes(), &salt, uri).1);
        assert_ne!(
            base.1,
            v3_key(first.as_bytes(), &[2u8; SPACE_SALT_LEN], uri).1
        );
        assert_ne!(
            base.1,
            v3_key(first.as_bytes(), &salt, b"at:space/did:plc:b/x/main").1
        );
        assert_ne!(
            base.1,
            *derive_space_key(first.as_bytes(), &salt, uri, SPACE_ENC_PREFIX).unwrap()
        );
        assert_eq!(v3_key(b"not a code", &salt, uri).0, 0);
        assert_eq!(v3_key(first.as_bytes(), &salt[1..], uri).0, 0);
    }

    fn v3_aead(open: bool, key: &[u8], aad: &[u8], input: &[u8], capacity: usize) -> Vec<u8> {
        let mut out = vec![0u8; capacity];
        // SAFETY: All buffers are local slices passed with their own lengths.
        let written = unsafe {
            atd_labyrinth_v3_aead(
                open,
                key.as_ptr(),
                key.len(),
                aad.as_ptr(),
                aad.len(),
                input.as_ptr(),
                input.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        out.truncate(written);
        out
    }

    #[test]
    fn v3_aead_round_trips_a_full_part() {
        let plain = vec![7u8; 10 * 384 * 1024];
        let (key, aad) = ([3u8; 32], b"part");
        let room = plain.len() + OVERHEAD;
        let sealed = v3_aead(false, &key, aad, &plain, room);
        assert_eq!(sealed.len(), room);
        assert_eq!(v3_aead(true, &key, aad, &sealed, plain.len()), plain);

        assert!(v3_aead(true, &key, b"head", &sealed, room).is_empty());
        assert!(v3_aead(true, &[4u8; 32], aad, &sealed, room).is_empty());
        let mut damaged = sealed.clone();
        damaged[100] ^= 1;
        assert!(v3_aead(true, &key, aad, &damaged, room).is_empty());

        assert!(v3_aead(false, &key, aad, &plain, room - 1).is_empty());
        assert!(v3_aead(false, &key[1..], aad, &plain, room).is_empty());
        assert!(v3_aead(false, &key, aad, &[], room).is_empty());
        let large = vec![0u8; MAX_V3_INPUT + 1];
        assert!(v3_aead(false, &key, aad, &large, large.len() + OVERHEAD).is_empty());
    }

    #[test]
    fn archive_session_ffi_reuses_key_and_zeroizes_on_decrypt_failure() {
        let secret = code().unwrap();
        let mut header = [0u8; HEADER_LEN];
        header[..8].copy_from_slice(MAGIC);
        header[8..].copy_from_slice(&[0x5Au8; 16]);
        let plain = b"streaming archive block payload";

        // SAFETY: All pointers reference valid local buffers for the duration of each call.
        unsafe {
            assert!(
                atd_labyrinth_archive_session_new(
                    std::ptr::null(),
                    0,
                    header.as_ptr(),
                    header.len()
                )
                .is_null()
            );
            assert!(
                atd_labyrinth_archive_session_new(
                    b"invalid".as_ptr(),
                    7,
                    header.as_ptr(),
                    header.len()
                )
                .is_null()
            );
            atd_labyrinth_archive_session_free(std::ptr::null_mut());

            let session = atd_labyrinth_archive_session_new(
                secret.as_ptr(),
                secret.len(),
                header.as_ptr(),
                header.len(),
            );
            assert!(!session.is_null());

            let mut sealed = vec![0u8; plain.len() + OVERHEAD];
            // Capacity too small must fail cleanly.
            assert_eq!(
                atd_labyrinth_archive_session_frame(
                    session,
                    false,
                    7,
                    3,
                    plain.as_ptr(),
                    plain.len(),
                    sealed.as_mut_ptr(),
                    sealed.len() - 1,
                ),
                0
            );
            let n = atd_labyrinth_archive_session_frame(
                session,
                false,
                7,
                3,
                plain.as_ptr(),
                plain.len(),
                sealed.as_mut_ptr(),
                sealed.len(),
            );
            assert_eq!(n, sealed.len());

            // Must interoperate with one-shot transform.
            let opened_one_shot =
                transform(true, secret.as_bytes(), &header, 7, 3, &sealed).unwrap();
            assert_eq!(opened_one_shot.as_slice(), plain);

            // Session open succeeds.
            let mut opened = vec![0u8; plain.len()];
            let m = atd_labyrinth_archive_session_frame(
                session,
                true,
                7,
                3,
                sealed.as_ptr(),
                sealed.len(),
                opened.as_mut_ptr(),
                opened.len(),
            );
            assert_eq!(m, plain.len());
            assert_eq!(opened.as_slice(), plain);

            // Tampered ciphertext fails and zeroizes caller output buffer.
            let mut damaged = sealed.clone();
            damaged[30] ^= 0x01;
            let mut dirty = vec![0xAAu8; plain.len()];
            assert_eq!(
                atd_labyrinth_archive_session_frame(
                    session,
                    true,
                    7,
                    3,
                    damaged.as_ptr(),
                    damaged.len(),
                    dirty.as_mut_ptr(),
                    dirty.len(),
                ),
                0
            );
            assert!(dirty.iter().all(|&b| b == 0));

            atd_labyrinth_archive_session_free(session);
        }
    }

    #[test]
    fn space_session_ffi_matches_one_shot_and_reuses_keys() {
        let secret = code().unwrap();
        let salt = [0x77u8; SPACE_SALT_LEN];
        let uri = b"at:space/did:plc:alice/blue.catbird.drive.library/self";
        let label = b"block|0123456789abcdef";
        let aad = b"blue.catbird.drive.space.v2|block|ctx";
        let plain = b"live encrypted space block";

        let expected_rkey = space_rkey(secret.as_bytes(), &salt, uri, label).unwrap();

        // SAFETY: All pointers reference valid local buffers for the duration of each call.
        unsafe {
            assert!(
                atd_labyrinth_space_session_new(
                    std::ptr::null(),
                    0,
                    salt.as_ptr(),
                    salt.len(),
                    uri.as_ptr(),
                    uri.len()
                )
                .is_null()
            );
            atd_labyrinth_space_session_free(std::ptr::null_mut());

            let session = atd_labyrinth_space_session_new(
                secret.as_ptr(),
                secret.len(),
                salt.as_ptr(),
                salt.len(),
                uri.as_ptr(),
                uri.len(),
            );
            assert!(!session.is_null());

            let mut rkey_buf = [0u8; 64];
            assert_eq!(
                atd_labyrinth_space_session_rkey(
                    session,
                    label.as_ptr(),
                    label.len(),
                    rkey_buf.as_mut_ptr(),
                    63,
                ),
                0
            );
            assert_eq!(
                atd_labyrinth_space_session_rkey(
                    session,
                    label.as_ptr(),
                    label.len(),
                    rkey_buf.as_mut_ptr(),
                    64,
                ),
                64
            );
            assert_eq!(&rkey_buf[..], expected_rkey.as_bytes());

            let mut ct = vec![0u8; plain.len() + OVERHEAD];
            let n = atd_labyrinth_space_session_aead(
                session,
                false,
                aad.as_ptr(),
                aad.len(),
                plain.as_ptr(),
                plain.len(),
                ct.as_mut_ptr(),
                ct.len(),
            );
            assert_eq!(n, ct.len());

            // Must interoperate with one-shot space_aead.
            let opened_one_shot =
                space_aead(true, secret.as_bytes(), &salt, uri, aad, &ct).unwrap();
            assert_eq!(opened_one_shot.as_slice(), plain);

            let mut pt = vec![0u8; plain.len()];
            let m = atd_labyrinth_space_session_aead(
                session,
                true,
                aad.as_ptr(),
                aad.len(),
                ct.as_ptr(),
                ct.len(),
                pt.as_mut_ptr(),
                pt.len(),
            );
            assert_eq!(m, plain.len());
            assert_eq!(pt.as_slice(), plain);

            atd_labyrinth_space_session_free(session);
        }
    }

    #[test]
    fn ffi_guard_catches_panics_and_returns_zero() {
        assert_eq!(ffi_guard(|| 42), 42);
        assert_eq!(
            ffi_guard(|| -> usize {
                panic!("simulated panic inside FFI boundary");
            }),
            0
        );
        assert!(
            ffi_guard_ptr::<AtdArchiveSession, _>(|| {
                panic!("simulated panic inside pointer FFI boundary");
            })
            .is_null()
        );
    }

    #[test]
    fn clear_zeroizes_large_buffers_and_handles_null_and_zero_len() {
        // SAFETY: Null pointers and zero-length buffers are safe no-ops.
        unsafe {
            atd_labyrinth_clear(std::ptr::null_mut(), 0);
            atd_labyrinth_clear(std::ptr::null_mut(), 512);
        }

        let mut untouched = [0xAAu8; 16];
        // SAFETY: Local buffer with zero length must not be modified.
        unsafe {
            atd_labyrinth_clear(untouched.as_mut_ptr(), 0);
        }
        assert!(untouched.iter().all(|&b| b == 0xAA));

        let mut medium = vec![0x5Au8; 512];
        // SAFETY: Local 512-byte buffer is exclusively writable.
        unsafe {
            atd_labyrinth_clear(medium.as_mut_ptr(), medium.len());
        }
        assert!(medium.iter().all(|&b| b == 0));

        let mut max_buf = vec![0xA5u8; MAX_CLEAR_LEN];
        // SAFETY: Local 64 KiB buffer is exclusively writable.
        unsafe {
            atd_labyrinth_clear(max_buf.as_mut_ptr(), max_buf.len());
        }
        assert!(max_buf.iter().all(|&b| b == 0));

        let mut oversized = vec![0xCCu8; MAX_CLEAR_LEN + 64];
        // SAFETY: Local buffer exceeds MAX_CLEAR_LEN; only the first MAX_CLEAR_LEN bytes are scrubbed.
        unsafe {
            atd_labyrinth_clear(oversized.as_mut_ptr(), oversized.len());
        }
        assert!(oversized[..MAX_CLEAR_LEN].iter().all(|&b| b == 0));
        assert!(oversized[MAX_CLEAR_LEN..].iter().all(|&b| b == 0xCC));
    }
}
