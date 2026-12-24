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

/// Erase a temporary caller-owned code buffer after use.
///
/// # Safety
/// `bytes` must be exclusively writable for `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_clear(bytes: *mut u8, len: usize) {
    if !bytes.is_null() && len <= 256 {
        // SAFETY: The code buffer is lent exclusively by the Swift caller.
        unsafe { std::slice::from_raw_parts_mut(bytes, len) }.zeroize();
    }
}

/// Generate a grouped offline code into a caller-owned buffer. No NUL appended.
///
/// # Safety
/// `output` must be writable for `capacity` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn atd_labyrinth_generate(output: *mut u8, capacity: usize) -> usize {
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
}
