//! Read-only recovery for v1 Drive archives. The Mac app owns the writer.
//! Authenticate every frame and the end marker before creating any plaintext.
use crate::{HEADER_LEN, MAGIC, MAX_FRAME, OVERHEAD, transform};
use rustix::fs::{CWD, Mode, OFlags, RenameFlags, open, renameat_with, statvfs};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fs::{DirBuilder, File, OpenOptions, Permissions},
    io::{self, Read, Seek, SeekFrom, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};
use uuid::Uuid;
use zeroize::Zeroizing;

const INDEX_LIMIT: usize = 32 * 1024 * 1024;
const BLOCK: usize = 384 * 1024;
const MAX_REFS: usize = 400_000;
const MAX_EXPANDED_BYTES: u64 = 16 * 1024 * 1024 * 1024;
const EXPANSION_BASELINE_BYTES: u64 = 64 * 1024 * 1024;
const MAX_EXPANSION_FACTOR: u64 = 16;
const FREE_SPACE_HEADROOM_BYTES: u64 = 256 * 1024 * 1024;
const MAC_REFERENCE_DATE: f64 = 978_307_200.0;

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "Invalid backup or recovery code",
    )
}

fn expansion_limit_error(expanded_bytes: u64, limit_bytes: u64) -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        format!(
            "Backup exceeds the maximum expanded output limit ({expanded_bytes} bytes > {limit_bytes} bytes)"
        ),
    )
}

fn amplification_limit_error(
    expanded_bytes: u64,
    unique_bytes: u64,
    limit_bytes: u64,
) -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        format!(
            "Backup exceeds the deduplication expansion limit ({expanded_bytes} expanded bytes from {unique_bytes} unique bytes; maximum {limit_bytes} bytes)"
        ),
    )
}

fn insufficient_space_error(
    required_bytes: u64,
    available_bytes: u64,
    headroom_bytes: u64,
) -> io::Error {
    io::Error::new(
        io::ErrorKind::StorageFull,
        format!(
            "Not enough free space at the destination ({required_bytes} bytes needed including {headroom_bytes} bytes headroom, {available_bytes} bytes available)"
        ),
    )
}

fn validate_expansion(
    expanded_bytes: u64,
    unique_bytes: u64,
    max_expanded_bytes: u64,
    baseline_bytes: u64,
    max_factor: u64,
) -> io::Result<()> {
    if expanded_bytes > max_expanded_bytes {
        return Err(expansion_limit_error(expanded_bytes, max_expanded_bytes));
    }
    let ratio_limit = unique_bytes.saturating_mul(max_factor).max(baseline_bytes);
    if expanded_bytes > ratio_limit {
        return Err(amplification_limit_error(
            expanded_bytes,
            unique_bytes,
            ratio_limit,
        ));
    }
    Ok(())
}

fn available_disk_space(path: &Path) -> io::Result<u64> {
    let stats = statvfs(path)?;
    let unit = if stats.f_frsize > 0 {
        stats.f_frsize
    } else {
        stats.f_bsize
    };
    Ok(stats.f_bavail.saturating_mul(unit))
}

fn check_free_space(
    available_bytes: u64,
    expanded_bytes: u64,
    headroom_bytes: u64,
    max_expanded_bytes: u64,
) -> io::Result<()> {
    let required = expanded_bytes
        .checked_add(headroom_bytes)
        .ok_or_else(|| expansion_limit_error(expanded_bytes, max_expanded_bytes))?;
    if available_bytes < required {
        return Err(insufficient_space_error(
            required,
            available_bytes,
            headroom_bytes,
        ));
    }
    Ok(())
}

fn require(ok: bool) -> io::Result<()> {
    if ok { Ok(()) } else { Err(invalid()) }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Descriptor {
    kind: String,
    index_length: usize,
}

#[derive(Deserialize)]
struct Catalog {
    schema: u8,
    revision: u64,
    items: Vec<Item>,
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Folder,
    File,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Item {
    id: Uuid,
    parent: Option<Uuid>,
    name: String,
    kind: Kind,
    modified: f64,
    trashed_at: Option<f64>,
    versions: Vec<Version>,
}

#[derive(Deserialize)]
struct Version {
    id: Uuid,
    date: f64,
    size: u64,
    blocks: Vec<String>,
}

#[derive(Clone, Copy)]
struct Part {
    size: usize,
    offset: u64,
    ordinal: u64,
}

#[derive(Default, Debug, PartialEq)]
pub struct Summary {
    pub items: usize,
    pub files: usize,
    pub folders: usize,
    pub bytes: u64,
}

struct Plan {
    entries: Vec<Item>,
    by_id: HashMap<Uuid, usize>,
    // The archive stores one frame per distinct digest in ascending order.
    parts: BTreeMap<String, Part>,
    // Only active items are extracted. Sort by depth so parents always exist.
    active: Vec<(usize, usize)>,
    unique_bytes: u64,
    summary: Summary,
}

impl Plan {
    fn build(catalog: Catalog) -> io::Result<Self> {
        require(
            catalog.schema == 1
                && catalog.revision <= 999_999_999_999
                && catalog.items.len() <= 100_000,
        )?;
        let entries = catalog.items;
        let mut summary = Summary {
            items: entries.len(),
            ..Summary::default()
        };
        let mut by_id = HashMap::new();
        let mut names = HashSet::new();
        let mut refs: usize = 0;
        let mut parts = BTreeMap::new();
        for (index, item) in entries.iter().enumerate() {
            require(by_id.insert(item.id, index).is_none())?;
            let name = &item.name;
            require(
                !name.trim().is_empty()
                    && name.len() <= 255
                    && name != "."
                    && name != ".."
                    && !name.contains(['/', ':'])
                    && !name.chars().any(char::is_control),
            )?;
            if item.trashed_at.is_none() {
                require(names.insert((item.parent, name.to_lowercase())))?;
            }
            require((item.kind == Kind::Folder) == item.versions.is_empty())?;
            let mut ids = HashSet::new();
            for version in &item.versions {
                require(
                    ids.insert(version.id)
                        && version.size.div_ceil(BLOCK as u64) == version.blocks.len() as u64,
                )?;
                refs = refs.checked_add(version.blocks.len()).ok_or_else(invalid)?;
                require(refs <= MAX_REFS)?;
                for (i, key) in version.blocks.iter().enumerate() {
                    require(
                        key.len() == 64
                            && key
                                .bytes()
                                .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()),
                    )?;
                    let offset = (i as u64).checked_mul(BLOCK as u64).ok_or_else(invalid)?;
                    let remaining = version.size.checked_sub(offset).ok_or_else(invalid)?;
                    let size = remaining.min(BLOCK as u64) as usize;
                    let entry = parts.entry(key.clone()).or_insert(Part {
                        size,
                        offset: 0,
                        ordinal: 0,
                    });
                    require(entry.size == size)?;
                }
            }
        }
        let mut active = Vec::new();
        let mut active_parts = HashSet::new();
        let mut unique_bytes: u64 = 0;
        for (index, item) in entries.iter().enumerate() {
            let mut next = item.parent;
            let mut depth = 1;
            let mut trashed = item.trashed_at.is_some();
            while let Some(id) = next {
                let parent = &entries[*by_id.get(&id).ok_or_else(invalid)?];
                depth += 1;
                require(depth <= 128 && parent.kind == Kind::Folder)?;
                trashed |= parent.trashed_at.is_some();
                next = parent.parent;
            }
            if !trashed {
                active.push((depth, index));
                if let Some(version) = item.versions.last() {
                    summary.files += 1;
                    summary.bytes = summary
                        .bytes
                        .checked_add(version.size)
                        .ok_or_else(|| expansion_limit_error(u64::MAX, MAX_EXPANDED_BYTES))?;
                    for key in &version.blocks {
                        if active_parts.insert(key.as_str()) {
                            let part = parts.get(key).ok_or_else(invalid)?;
                            unique_bytes =
                                unique_bytes.checked_add(part.size as u64).ok_or_else(|| {
                                    expansion_limit_error(u64::MAX, MAX_EXPANDED_BYTES)
                                })?;
                        }
                    }
                } else {
                    summary.folders += 1;
                }
            }
        }
        validate_expansion(
            summary.bytes,
            unique_bytes,
            MAX_EXPANDED_BYTES,
            EXPANSION_BASELINE_BYTES,
            MAX_EXPANSION_FACTOR,
        )?;
        active.sort_unstable();
        Ok(Self {
            entries,
            by_id,
            parts,
            active,
            unique_bytes,
            summary,
        })
    }

    // Only a bounded stack of validated single-component names is needed.
    fn path(&self, base: &Path, item: &Item) -> PathBuf {
        let mut chain = vec![&item.name];
        let mut next = item.parent;
        while let Some(id) = next {
            let parent = &self.entries[self.by_id[&id]];
            chain.push(&parent.name);
            next = parent.parent;
        }
        let mut path = base.to_path_buf();
        path.extend(chain.into_iter().rev());
        path
    }
}

struct Reader<'a> {
    file: File,
    header: [u8; HEADER_LEN],
    code: &'a [u8],
    ordinal: u64,
}

impl Reader<'_> {
    fn frame(&mut self, kind: u8, expected: Option<usize>) -> io::Result<Zeroizing<Vec<u8>>> {
        let mut prefix = [0; 4];
        self.file.read_exact(&mut prefix)?;
        let size = u32::from_be_bytes(prefix) as usize;
        require(
            size > OVERHEAD
                && size <= OVERHEAD + MAX_FRAME
                && expected.is_none_or(|n| n == size - OVERHEAD),
        )?;
        let mut sealed = vec![0; size];
        self.file.read_exact(&mut sealed)?;
        let value = transform(true, self.code, &self.header, self.ordinal, kind, &sealed)
            .ok_or_else(invalid)?;
        self.ordinal += 1;
        Ok(value)
    }

    fn content(&mut self, digest: &str, length: usize) -> io::Result<Zeroizing<Vec<u8>>> {
        let block = self.frame(3, Some(length))?;
        require(format!("{:x}", Sha256::digest(&*block)) == digest)?;
        Ok(block)
    }

    fn verify(&mut self) -> io::Result<Plan> {
        self.file.read_exact(&mut self.header)?;
        require(self.header.starts_with(MAGIC))?;
        let descriptor: Descriptor =
            serde_json::from_slice(&self.frame(1, None)?).map_err(|_| invalid())?;
        if descriptor.kind == "repository" {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "Use ATProtoDrive to verify and restore a repository backup",
            ));
        }
        require(
            descriptor.kind == "drive" && (1..=INDEX_LIMIT).contains(&descriptor.index_length),
        )?;
        let mut index = Zeroizing::new(Vec::with_capacity(descriptor.index_length));
        while index.len() < descriptor.index_length {
            let len = (descriptor.index_length - index.len()).min(MAX_FRAME);
            index.extend_from_slice(&self.frame(2, Some(len))?);
        }
        let mut plan = Plan::build(serde_json::from_slice(&index).map_err(|_| invalid())?)?;
        drop(index);
        for (digest, part) in &mut plan.parts {
            part.offset = self.file.stream_position()?;
            part.ordinal = self.ordinal;
            self.content(digest, part.size)?;
        }
        require(
            self.frame(4, Some(8))?.as_slice() == b"complete" && self.file.read(&mut [0])? == 0,
        )?;
        Ok(plan)
    }

    fn extract(&mut self, plan: &Plan, output: &Path) -> io::Result<()> {
        self.extract_with_limits(
            plan,
            output,
            MAX_EXPANDED_BYTES,
            EXPANSION_BASELINE_BYTES,
            MAX_EXPANSION_FACTOR,
            FREE_SPACE_HEADROOM_BYTES,
            available_disk_space,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn extract_with_limits(
        &mut self,
        plan: &Plan,
        output: &Path,
        max_expanded_bytes: u64,
        baseline_bytes: u64,
        max_factor: u64,
        headroom_bytes: u64,
        available_space: impl Fn(&Path) -> io::Result<u64>,
    ) -> io::Result<()> {
        if plan.active.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "No current files or folders to extract",
            ));
        }
        validate_expansion(
            plan.summary.bytes,
            plan.unique_bytes,
            max_expanded_bytes,
            baseline_bytes,
            max_factor,
        )?;
        let parent = output
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        require(output.file_name().is_some())?;
        if output.symlink_metadata().is_ok() {
            return Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "Choose a new output directory",
            ));
        }
        check_free_space(
            available_space(parent)?,
            plan.summary.bytes,
            headroom_bytes,
            max_expanded_bytes,
        )?;
        let mut stage = tempfile::Builder::new()
            .prefix(".atd-recover-")
            .permissions(Permissions::from_mode(0o700))
            .tempdir_in(parent)?;
        let mut written: u64 = 0;
        for &(_, index) in &plan.active {
            let item = &plan.entries[index];
            let path = plan.path(stage.path(), item);
            if let Some(version) = item.versions.last() {
                let mut file = OpenOptions::new()
                    .create_new(true)
                    .write(true)
                    .mode(0o600)
                    .open(path)?;
                for key in &version.blocks {
                    let part = plan.parts.get(key).ok_or_else(invalid)?;
                    self.file.seek(SeekFrom::Start(part.offset))?;
                    self.ordinal = part.ordinal;
                    let block = self.content(key, part.size)?;
                    let next_written = written
                        .checked_add(block.len() as u64)
                        .ok_or_else(|| expansion_limit_error(u64::MAX, max_expanded_bytes))?;
                    if next_written > plan.summary.bytes || next_written > max_expanded_bytes {
                        return Err(expansion_limit_error(next_written, max_expanded_bytes));
                    }
                    file.write_all(&block)?;
                    written = next_written;
                }
                file.set_modified(timestamp(version.date)?)?;
                file.sync_all()?;
            } else {
                DirBuilder::new().mode(0o700).create(path)?;
            }
        }
        for &(_, index) in plan.active.iter().rev() {
            let item = &plan.entries[index];
            if item.kind == Kind::Folder {
                File::open(plan.path(stage.path(), item))?
                    .set_modified(timestamp(item.modified)?)?;
            }
        }
        // Fail closed if the filesystem cannot atomically publish without replacement.
        renameat_with(CWD, stage.path(), CWD, output, RenameFlags::NOREPLACE)?;
        stage.disable_cleanup(true);
        Ok(())
    }
}

fn timestamp(mac_seconds: f64) -> io::Result<SystemTime> {
    let seconds = mac_seconds + MAC_REFERENCE_DATE;
    let offset = Duration::try_from_secs_f64(seconds.abs()).map_err(|_| invalid())?;
    if seconds.is_sign_negative() {
        SystemTime::UNIX_EPOCH.checked_sub(offset)
    } else {
        SystemTime::UNIX_EPOCH.checked_add(offset)
    }
    .ok_or_else(invalid)
}

/// Verify one regular backup file. Optionally publish its current files in a
/// new directory. No networking, sign-in, Keychain or saved library is used.
pub fn recover(input: &Path, code: &[u8], output: Option<&Path>) -> io::Result<Summary> {
    require((1..=256).contains(&code.len()))?;
    let file = File::from(open(
        input,
        OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NONBLOCK | OFlags::NOFOLLOW,
        Mode::empty(),
    )?);
    require(file.metadata()?.is_file())?;
    let mut reader = Reader {
        file,
        header: [0; HEADER_LEN],
        code,
        ordinal: 0,
    };
    let plan = reader.verify()?;
    if let Some(output) = output {
        reader.extract(&plan, output)?;
    }
    Ok(plan.summary)
}

#[cfg(test)]
mod tests;
