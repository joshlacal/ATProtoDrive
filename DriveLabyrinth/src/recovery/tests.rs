use super::*;
use serde_json::{Value, json};
use std::{fs, os::unix::fs::symlink};

fn index() -> Value {
    let text = b"Sample\n";
    json!({
        "schema": 1, "revision": 1,
        "items": [
            {
                "name": "Folder", "kind": "folder", "versions": [],
                "modified": -978307198, "id": Uuid::from_u128(1)
            },
            {
                "name": "Note", "kind": "file", "modified": 0,
                "id": Uuid::from_u128(2), "parent": Uuid::from_u128(1),
                "versions": [{
                    "date": 0, "size": text.len(), "id": Uuid::from_u128(3),
                    "blocks": [format!("{:x}", Sha256::digest(text))]
                }]
            }
        ]
    })
}

fn build(value: Value) -> io::Result<Plan> {
    Plan::build(serde_json::from_value(value)?)
}

fn archive(code: &[u8], value: Value, block: &[u8]) -> Vec<u8> {
    let mut header = [0; HEADER_LEN];
    header[..8].copy_from_slice(MAGIC);
    let mut output = header.to_vec();
    let index = serde_json::to_vec(&value).unwrap();
    let desc = json!({"kind":"drive", "indexLength":index.len()}).to_string();
    let frames = std::iter::once((1, desc.as_bytes()))
        .chain(index.chunks(MAX_FRAME).map(|bytes| (2, bytes)))
        .chain([(3, block), (4, b"complete".as_slice())]);
    for (i, (kind, bytes)) in frames.enumerate() {
        let frame = transform(false, code, &header, i as u64, kind, bytes).unwrap();
        output.extend_from_slice(&(frame.len() as u32).to_be_bytes());
        output.extend_from_slice(&frame);
    }
    output
}

#[test]
fn validates_paths_parents_and_versions_before_extracting() {
    for name in [
        "..", "", ".", "  ", "../Notes", "A/B", "a:b", "\n", "/root", "a\0b",
    ] {
        let mut data = index();
        data["items"][1]["name"] = json!(name);
        assert!(build(data).is_err());
    }
    let mut cycle = index();
    cycle["items"][0]["parent"] = json!(Uuid::from_u128(1));
    assert!(build(cycle).is_err());
    let mut missing = index();
    missing["items"][1]["parent"] = json!(Uuid::from_u128(4));
    assert!(build(missing).is_err());
    let mut dup = index();
    dup["items"][1]["id"] = json!(Uuid::from_u128(1));
    assert!(build(dup).is_err());
    let mut incorrect = index();
    incorrect["items"][1]["versions"][0]["size"] = json!(0);
    assert!(build(incorrect).is_err());
    let mut trash = index();
    trash["items"][0]["trashedAt"] = json!(0);
    let plan = build(trash).unwrap();
    assert!(plan.active.is_empty());
    assert_eq!(plan.parts.len(), 1);
}

#[test]
fn verifies_every_frame_then_publishes_with_exclusive_names_and_original_dates() {
    let root = tempfile::tempdir().unwrap();
    let input = root.path().join("backup");
    let output = root.path().join("new");
    let code = crate::code().unwrap();
    let code = code.as_bytes();
    let mut data = index();
    // The descriptor and index use different frame numbers once the index spans frames.
    data["padding"] = json!("x".repeat(MAX_FRAME));
    let bytes = archive(code, data, b"Sample\n");
    fs::write(&input, &bytes).unwrap();
    let verified = recover(&input, code, None).unwrap();
    assert_eq!(
        verified,
        Summary {
            items: 2,
            files: 1,
            folders: 1,
            bytes: 7
        }
    );
    assert_eq!(verified, recover(&input, code, Some(&output)).unwrap());
    assert_eq!(fs::read(output.join("Folder/Note")).unwrap(), b"Sample\n");
    assert_eq!(
        output
            .join("Folder")
            .metadata()
            .unwrap()
            .modified()
            .unwrap(),
        SystemTime::UNIX_EPOCH + Duration::from_secs(2)
    );
    assert!(recover(&input, code, Some(&output)).is_err());
    assert_eq!(fs::read(&input).unwrap(), bytes);
    let link = root.path().join("link");
    symlink(&input, &link).unwrap();
    assert!(recover(&link, code, None).is_err());
    assert!(recover(&input, code, Some(&link)).is_err());
}

#[test]
fn no_output_on_incomplete_or_inconsistent_backups() {
    let root = tempfile::tempdir().unwrap();
    let input = root.path().join("backup");
    let output = root.path().join("new");
    let code = crate::code().unwrap();
    let code = code.as_bytes();
    let original = archive(code, index(), b"Sample\n");
    let mut extra = original.clone();
    extra.push(0);
    let mut altered = original.clone();
    altered[50] ^= 1;
    let mismatch = archive(code, index(), b"Other!\n");
    for bytes in [
        altered.as_slice(),
        &extra,
        &original[..24],
        &original[..original.len() - 1],
        &mismatch,
    ] {
        fs::write(&input, bytes).unwrap();
        assert!(recover(&input, code, Some(&output)).is_err());
        assert_eq!(root.path().read_dir().unwrap().count(), 1);
    }
    fs::write(&input, original).unwrap();
    assert!(recover(&input, crate::code().unwrap().as_bytes(), Some(&output)).is_err());
    assert!(!output.exists());
}

#[test]
fn rejects_amplification_bomb_before_writing_plaintext() {
    let root = tempfile::tempdir().unwrap();
    let input = root.path().join("bomb.atdlock");
    let output = root.path().join("out");
    let code = crate::code().unwrap();
    let code = code.as_bytes();
    let block = vec![0x42u8; BLOCK];
    let digest = format!("{:x}", Sha256::digest(&block));
    // 200 references to one 384 KiB block = 75 MiB > max(64 MiB baseline, 384 KiB * 16 = 6 MiB).
    let refs = 200usize;
    let expanded = (refs * BLOCK) as u64;
    let catalog = json!({
        "schema": 1, "revision": 1,
        "items": [{
            "name": "bomb.bin", "kind": "file", "modified": 0,
            "id": Uuid::from_u128(10),
            "versions": [{
                "date": 0, "size": expanded, "id": Uuid::from_u128(11),
                "blocks": vec![digest; refs]
            }]
        }]
    });
    let plan_err = build(catalog.clone()).err().unwrap();
    assert_eq!(plan_err.kind(), io::ErrorKind::InvalidData);
    assert!(
        plan_err
            .to_string()
            .contains("deduplication expansion limit")
    );

    let bytes = archive(code, catalog, &block);
    fs::write(&input, &bytes).unwrap();
    let err = recover(&input, code, Some(&output)).unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    assert!(err.to_string().contains("deduplication expansion limit"));
    assert!(!output.exists());
    // Only the archive file itself exists in root; no .atd-recover-* staging dir remains.
    assert_eq!(root.path().read_dir().unwrap().count(), 1);
}

#[test]
fn rejects_catalog_exceeding_hard_expanded_byte_ceiling() {
    // 43,691 distinct 384 KiB blocks = 17,180,000,256 bytes (> 16 GiB) at 1x ratio.
    let count = (MAX_EXPANDED_BYTES / BLOCK as u64 + 1) as usize;
    let blocks: Vec<String> = (0..count).map(|i| format!("{i:064x}")).collect();
    let expanded = (count as u64) * (BLOCK as u64);
    assert!(expanded > MAX_EXPANDED_BYTES);
    let catalog = json!({
        "schema": 1, "revision": 1,
        "items": [{
            "name": "huge.bin", "kind": "file", "modified": 0,
            "id": Uuid::from_u128(20),
            "versions": [{
                "date": 0, "size": expanded, "id": Uuid::from_u128(21),
                "blocks": blocks
            }]
        }]
    });
    let err = build(catalog).err().unwrap();
    assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    assert!(err.to_string().contains("maximum expanded output limit"));
}

#[test]
fn allows_small_repeated_blocks_under_baseline_floor() {
    let root = tempfile::tempdir().unwrap();
    let input = root.path().join("repeated.atdlock");
    let output = root.path().join("out");
    let code = crate::code().unwrap();
    let code = code.as_bytes();
    let block = vec![0x11u8; BLOCK];
    let digest = format!("{:x}", Sha256::digest(&block));
    // 20 references = 7.5 MiB: ratio is 20x (> 16x), but total is under the 64 MiB floor.
    let refs = 20usize;
    let expanded = (refs * BLOCK) as u64;
    assert!(expanded < EXPANSION_BASELINE_BYTES);
    let catalog = json!({
        "schema": 1, "revision": 1,
        "items": [{
            "name": "padded.bin", "kind": "file", "modified": 0,
            "id": Uuid::from_u128(30),
            "versions": [{
                "date": 0, "size": expanded, "id": Uuid::from_u128(31),
                "blocks": vec![digest; refs]
            }]
        }]
    });
    let bytes = archive(code, catalog, &block);
    fs::write(&input, &bytes).unwrap();
    let summary = recover(&input, code, Some(&output)).unwrap();
    assert_eq!(summary.bytes, expanded);
    assert_eq!(
        fs::metadata(output.join("padded.bin")).unwrap().len(),
        expanded
    );
}

#[test]
fn preflight_free_space_check_rejects_before_creating_staging_dir() {
    let root = tempfile::tempdir().unwrap();
    assert!(available_disk_space(root.path()).unwrap() > 0);

    let input = root.path().join("backup.atdlock");
    let output = root.path().join("out");
    let code = crate::code().unwrap();
    let code = code.as_bytes();
    let bytes = archive(code, index(), b"Sample\n");
    fs::write(&input, &bytes).unwrap();

    let file = File::open(&input).unwrap();
    let mut reader = Reader {
        file,
        header: [0; HEADER_LEN],
        code,
        ordinal: 0,
    };
    let plan = reader.verify().unwrap();

    // Available space is 1 byte short of expanded_bytes + headroom.
    let short_space = plan.summary.bytes + FREE_SPACE_HEADROOM_BYTES - 1;
    let err = reader
        .extract_with_limits(
            &plan,
            &output,
            MAX_EXPANDED_BYTES,
            EXPANSION_BASELINE_BYTES,
            MAX_EXPANSION_FACTOR,
            FREE_SPACE_HEADROOM_BYTES,
            |_| Ok(short_space),
        )
        .unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::StorageFull);
    assert!(err.to_string().contains("Not enough free space"));
    assert!(!output.exists());
    // No .atd-recover-* staging directory should remain.
    assert_eq!(root.path().read_dir().unwrap().count(), 1);
}

#[test]
fn write_loop_byte_accounting_aborts_and_cleans_up_staging_dir() {
    let root = tempfile::tempdir().unwrap();
    let input = root.path().join("backup.atdlock");
    let output = root.path().join("out");
    let code = crate::code().unwrap();
    let code = code.as_bytes();
    let bytes = archive(code, index(), b"Sample\n");
    fs::write(&input, &bytes).unwrap();

    let file = File::open(&input).unwrap();
    let mut reader = Reader {
        file,
        header: [0; HEADER_LEN],
        code,
        ordinal: 0,
    };
    let mut plan = reader.verify().unwrap();
    // Simulate a runtime mismatch where summary.bytes is smaller than actual block bytes.
    plan.summary.bytes = 3;
    let err = reader
        .extract_with_limits(
            &plan,
            &output,
            MAX_EXPANDED_BYTES,
            EXPANSION_BASELINE_BYTES,
            MAX_EXPANSION_FACTOR,
            0,
            |_| Ok(1024 * 1024),
        )
        .unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    assert!(err.to_string().contains("maximum expanded output limit"));
    assert!(!output.exists());
    assert_eq!(root.path().read_dir().unwrap().count(), 1);
}
