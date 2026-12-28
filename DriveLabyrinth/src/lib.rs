//! A narrow macOS bridge to the sibling Labyrinth package.

#[cfg(feature = "recovery-cli")]
pub mod recovery;
use labyrinth::{
    aead, encoding,
    recovery_code::{CodeVersion, RecoveryCode},
};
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

fn derive_space_key(
    recovery: &[u8],
    salt: &[u8],
    space_uri: &[u8],
    prefix: &[u8],
) -> Option<Zeroizing<[u8; 32]>> {
    if salt.len() != SPACE_SALT_LEN || !(1..=MAX_SPACE_URI).contains(&space_uri.len()) {
        return None;
    }
    let code = RecoveryCode::parse(std::str::from_utf8(recovery).ok()?).ok()?;
    if code.version() != CodeVersion::V2 {
        return None;
    }
    let mut info = Zeroizing::new(Vec::with_capacity(prefix.len() + space_uri.len()));
    info.extend_from_slice(prefix);
    info.extend_from_slice(space_uri);
    let mut key = Zeroizing::new([0u8; 32]);
    encoding::kdf(code.entropy_chars(), Some(salt), &info, key.as_mut());
    Some(key)
}

fn space_rkey(
    recovery: &[u8],
    salt: &[u8],
    space_uri: &[u8],
    label: &[u8],
) -> Option<Zeroizing<String>> {
    if !(1..=MAX_LABEL).contains(&label.len()) {
        return None;
    }
    let key = derive_space_key(recovery, salt, space_uri, SPACE_RKEY_PREFIX)?;
    let tag = encoding::mac(label, &*key);
    Some(Zeroizing::new(encoding::hex(&tag)))
}

fn space_aead(
    open: bool,
    recovery: &[u8],
    salt: &[u8],
    space_uri: &[u8],
    aad: &[u8],
    input: &[u8],
) -> Option<Zeroizing<Vec<u8>>> {
    if !(1..=MAX_AAD).contains(&aad.len()) {
        return None;
    }
    let plain_len = input.len().checked_sub(if open { OVERHEAD } else { 0 })?;
    if !(1..=MAX_FRAME).contains(&plain_len) {
        return None;
    }
    let key = derive_space_key(recovery, salt, space_uri, SPACE_ENC_PREFIX)?;
    let output = if open {
        aead::decrypt_suite(aead::Suite::DndkGcm, &key, aad, input).ok()?
    } else {
        aead::seal(&key, aad, input).ok()?
    };
    Some(Zeroizing::new(output))
}

fn v3_aead(open: bool, key: &[u8; 32], aad: &[u8], input: &[u8]) -> Option<Zeroizing<Vec<u8>>> {
    let plain_len = input.len().checked_sub(if open { OVERHEAD } else { 0 })?;
    if !(1..=MAX_V3_INPUT).contains(&plain_len) {
        return None;
    }
    let output = if open {
        aead::decrypt_suite(aead::Suite::DndkGcm, key, aad, input).ok()?
    } else {
        aead::seal(key, aad, input).ok()?
    };
    Some(Zeroizing::new(output))
}

fn code() -> Option<Zeroizing<String>> {
    Some(Zeroizing::new(
        RecoveryCode::generate_v2().ok()?.format_grouped(),
    ))
}

fn transform(
    open: bool,
    recovery: &[u8],
    header: &[u8],
    index: u64,
    kind: u8,
    input: &[u8],
) -> Option<Zeroizing<Vec<u8>>> {
    if header.len() != HEADER_LEN || !header.starts_with(MAGIC) || !(1..=4).contains(&kind) {
        return None;
    }
    let length = input.len().checked_sub(if open { OVERHEAD } else { 0 })?;
    if !(1..=MAX_FRAME).contains(&length) {
        return None;
    }

    let code = RecoveryCode::parse(std::str::from_utf8(recovery).ok()?).ok()?;
    if code.version() != CodeVersion::V2 {
        return None;
    }
    let mut key = Zeroizing::new([0u8; 32]);
    encoding::kdf(
        code.entropy_chars(),
        Some(&header[MAGIC.len()..]),
        DOMAIN,
        key.as_mut(),
    );

    let mut aad = Vec::from(header);
    aad.extend_from_slice(&index.to_be_bytes());
    aad.push(kind);
    aad.extend_from_slice(&(length as u32).to_be_bytes());
    let output = if open {
        aead::decrypt_suite(aead::Suite::DndkGcm, &key, &aad, input).ok()?
    } else {
        aead::seal(&key, &aad, input).ok()?
    };
    Some(Zeroizing::new(output))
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
        let result = unsafe {
            transform(
                open,
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(header, header_len),
                index,
                kind,
                std::slice::from_raw_parts(input, input_len),
            )
        };
        let Some(bytes) = result else {
            return 0;
        };
        if bytes.len() > capacity {
            return 0;
        }
        // SAFETY: bytes is freshly allocated by Labyrinth and cannot alias output.
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len()) };
        bytes.len()
    })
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
        let result = unsafe {
            space_rkey(
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(salt, salt_len),
                std::slice::from_raw_parts(space_uri, space_uri_len),
                std::slice::from_raw_parts(label, label_len),
            )
        };
        let Some(hex) = result else {
            return 0;
        };
        if hex.len() != 64 || capacity < 64 {
            return 0;
        }
        // SAFETY: hex is freshly allocated by Labyrinth and cannot alias output.
        unsafe { std::ptr::copy_nonoverlapping(hex.as_ptr(), output, 64) };
        64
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
        let result = unsafe {
            space_aead(
                open,
                std::slice::from_raw_parts(recovery, recovery_len),
                std::slice::from_raw_parts(salt, salt_len),
                std::slice::from_raw_parts(space_uri, space_uri_len),
                std::slice::from_raw_parts(aad, aad_len),
                std::slice::from_raw_parts(input, input_len),
            )
        };
        let Some(bytes) = result else {
            return 0;
        };
        if bytes.len() > capacity {
            return 0;
        }
        // SAFETY: bytes is freshly allocated by Labyrinth and cannot alias output.
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len()) };
        bytes.len()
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
        let result = unsafe {
            secret.copy_from_slice(std::slice::from_raw_parts(key, key_len));
            v3_aead(
                open,
                &secret,
                std::slice::from_raw_parts(aad, aad_len),
                std::slice::from_raw_parts(input, input_len),
            )
        };
        let Some(bytes) = result else {
            return 0;
        };
        if bytes.len() > capacity {
            return 0;
        }
        // SAFETY: bytes is freshly allocated by Labyrinth and cannot alias output.
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len()) };
        bytes.len()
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
    fn ffi_guard_catches_panics_and_returns_zero() {
        assert_eq!(ffi_guard(|| 42), 42);
        assert_eq!(
            ffi_guard(|| -> usize {
                panic!("simulated panic inside FFI boundary");
            }),
            0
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
