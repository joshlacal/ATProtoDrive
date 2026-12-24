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
