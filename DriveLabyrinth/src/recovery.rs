//! Read-only recovery for v1 Drive archives. The Mac app owns the writer.
//! Authenticate every frame and the end marker before publishing any plaintext.
use crate::{AtdArchiveSession, HEADER_LEN, MAGIC, MAX_FRAME, OVERHEAD};
use rustix::fs::{CWD, Mode, OFlags, RenameFlags, open, renameat_with, statvfs};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap, HashSet, VecDeque},
    fs::{DirBuilder, File, OpenOptions, Permissions},
    io::{self, BufReader, Read},
    os::unix::fs::{DirBuilderExt, FileExt, OpenOptionsExt, PermissionsExt},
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
const READ_BUFFER_BYTES: usize = 512 * 1024;
const MAX_OPEN_STAGE_FILES: usize = 64;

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

fn parse_digest(hex: &str) -> io::Result<[u8; 32]> {
    let bytes = hex.as_bytes();
    require(bytes.len() == 64)?;
    let (pairs, remainder) = bytes.as_chunks::<2>();
    require(remainder.is_empty())?;
    let mut out = [0u8; 32];
    for (slot, &[hi_byte, lo_byte]) in out.iter_mut().zip(pairs) {
        let hi = decode_hex_nibble(hi_byte)?;
        let lo = decode_hex_nibble(lo_byte)?;
        *slot = (hi << 4) | lo;
    }
    Ok(out)
}

fn decode_hex_nibble(b: u8) -> io::Result<u8> {
    match b {
        b'0'..=b'9' => Ok(b - b'0'),
        b'a'..=b'f' => Ok(b - b'a' + 10),
        _ => Err(invalid()),
    }
}

struct Part {
    size: usize,
    targets: Vec<(usize, u64)>,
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
    // Raw 32-byte big-endian order matches lowercase 64-char hex order identically.
    parts: BTreeMap<[u8; 32], Part>,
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
        let mut parts: BTreeMap<[u8; 32], Part> = BTreeMap::new();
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
                    let digest = parse_digest(key)?;
                    let offset = (i as u64).checked_mul(BLOCK as u64).ok_or_else(invalid)?;
                    let remaining = version.size.checked_sub(offset).ok_or_else(invalid)?;
                    let size = remaining.min(BLOCK as u64) as usize;
                    let entry = parts.entry(digest).or_insert_with(|| Part {
                        size,
                        targets: Vec::new(),
                    });
                    require(entry.size == size)?;
                }
            }
        }
        let mut active = Vec::new();
        let mut active_parts: HashSet<[u8; 32]> = HashSet::new();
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
                        let digest = parse_digest(key)?;
                        if active_parts.insert(digest) {
                            let part = parts.get(&digest).ok_or_else(invalid)?;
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

        // Populate per-part write targets in active file order so single-pass streaming
        // can scatter each decrypted block to every referencing file without re-reading.
        let mut active_file_idx = 0usize;
        for &(_, index) in &active {
            let item = &entries[index];
            if let Some(version) = item.versions.last() {
                for (block_idx, key) in version.blocks.iter().enumerate() {
                    let digest = parse_digest(key)?;
                    let offset = (block_idx as u64)
                        .checked_mul(BLOCK as u64)
                        .ok_or_else(invalid)?;
                    let part = parts.get_mut(&digest).ok_or_else(invalid)?;
                    part.targets.push((active_file_idx, offset));
                }
                active_file_idx += 1;
            }
        }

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

/// Bounded open-file cache for single-pass scatter writes into staged files.
struct FilePool {
    paths: Vec<PathBuf>,
    modified: Vec<SystemTime>,
    remaining: Vec<usize>,
    open_files: HashMap<usize, File>,
    order: VecDeque<usize>,
    max_open: usize,
}

impl FilePool {
    fn new(max_open: usize) -> Self {
        Self {
            paths: Vec::new(),
            modified: Vec::new(),
            remaining: Vec::new(),
            open_files: HashMap::new(),
            order: VecDeque::new(),
            max_open: max_open.max(1),
        }
    }

    fn create_file(
        &mut self,
        path: PathBuf,
        modified: SystemTime,
        block_count: usize,
    ) -> io::Result<()> {
        let file_idx = self.paths.len();
        let file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&path)?;
        self.paths.push(path);
        self.modified.push(modified);
        self.remaining.push(block_count);
        if block_count == 0 {
            file.set_modified(modified)?;
        } else if self.open_files.len() < self.max_open {
            self.open_files.insert(file_idx, file);
            self.order.push_back(file_idx);
        }
        Ok(())
    }

    fn write_block(&mut self, file_idx: usize, offset: u64, data: &[u8]) -> io::Result<()> {
        if !self.open_files.contains_key(&file_idx) {
            while self.open_files.len() >= self.max_open {
                let Some(evict) = self.order.pop_front() else {
                    break;
                };
                self.open_files.remove(&evict);
            }
            let file = File::from(open(
                &self.paths[file_idx],
                OFlags::WRONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
                Mode::empty(),
            )?);
            self.open_files.insert(file_idx, file);
            self.order.push_back(file_idx);
        }
        let file = self.open_files.get(&file_idx).ok_or_else(invalid)?;
        file.write_all_at(data, offset)?;
        if self.remaining[file_idx] > 0 {
            self.remaining[file_idx] -= 1;
            if self.remaining[file_idx] == 0 {
                file.set_modified(self.modified[file_idx])?;
                self.open_files.remove(&file_idx);
            }
        }
        Ok(())
    }
}

struct Reader<'a> {
    file: BufReader<File>,
    header: [u8; HEADER_LEN],
    code: &'a [u8],
    session: Option<AtdArchiveSession>,
    ordinal: u64,
    sealed_buf: Vec<u8>,
    plain_buf: Zeroizing<Vec<u8>>,
    content_frames_decrypted: usize,
}

impl<'a> Reader<'a> {
    fn new(file: File, code: &'a [u8]) -> Self {
        Self {
            file: BufReader::with_capacity(READ_BUFFER_BYTES, file),
            header: [0; HEADER_LEN],
            code,
            session: None,
            ordinal: 0,
            sealed_buf: Vec::new(),
            plain_buf: Zeroizing::new(Vec::new()),
            content_frames_decrypted: 0,
        }
    }

    fn frame(&mut self, kind: u8, expected: Option<usize>) -> io::Result<&[u8]> {
        let mut prefix = [0; 4];
        self.file.read_exact(&mut prefix)?;
        let size = u32::from_be_bytes(prefix) as usize;
        require(
            size > OVERHEAD
                && size <= OVERHEAD + MAX_FRAME
                && expected.is_none_or(|n| n == size - OVERHEAD),
        )?;
        self.sealed_buf.resize(size, 0);
        self.file.read_exact(&mut self.sealed_buf)?;
        let plain_len = size - OVERHEAD;
        self.plain_buf.resize(plain_len, 0);
        let session = self.session.as_ref().ok_or_else(invalid)?;
        let written = session
            .transform_into(
                true,
                self.ordinal,
                kind,
                &self.sealed_buf,
                &mut self.plain_buf,
            )
            .ok_or_else(invalid)?;
        require(written == plain_len)?;
        self.ordinal += 1;
        Ok(&self.plain_buf[..plain_len])
    }

    fn content(&mut self, digest: &[u8; 32], length: usize) -> io::Result<&[u8]> {
        let len = self.frame(3, Some(length))?.len();
        let actual: [u8; 32] = Sha256::digest(&self.plain_buf[..len]).into();
        require(&actual == digest)?;
        self.content_frames_decrypted += 1;
        Ok(&self.plain_buf[..len])
    }

    fn read_plan(&mut self) -> io::Result<Plan> {
        self.file.read_exact(&mut self.header)?;
        require(self.header.starts_with(MAGIC))?;
        self.session = Some(AtdArchiveSession::new(self.code, &self.header).ok_or_else(invalid)?);
        let descriptor: Descriptor =
            serde_json::from_slice(self.frame(1, None)?).map_err(|_| invalid())?;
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
            index.extend_from_slice(self.frame(2, Some(len))?);
        }
        Plan::build(serde_json::from_slice(&index).map_err(|_| invalid())?)
    }

    #[allow(clippy::too_many_arguments)]
    fn stream_and_finish(
        &mut self,
        plan: &Plan,
        output: Option<&Path>,
        max_expanded_bytes: u64,
        baseline_bytes: u64,
        max_factor: u64,
        headroom_bytes: u64,
        available_space: impl Fn(&Path) -> io::Result<u64>,
    ) -> io::Result<()> {
        let mut stage_state: Option<(tempfile::TempDir, FilePool, &Path, &Path)> = None;
        if let Some(output_path) = output {
            validate_expansion(
                plan.summary.bytes,
                plan.unique_bytes,
                max_expanded_bytes,
                baseline_bytes,
                max_factor,
            )?;
            let parent = output_path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            require(output_path.file_name().is_some())?;
            if output_path.symlink_metadata().is_ok() {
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
            if !plan.active.is_empty() {
                let stage = tempfile::Builder::new()
                    .prefix(".atd-recover-")
                    .permissions(Permissions::from_mode(0o700))
                    .tempdir_in(parent)?;
                let mut pool = FilePool::new(MAX_OPEN_STAGE_FILES);
                for &(_, index) in &plan.active {
                    let item = &plan.entries[index];
                    let path = plan.path(stage.path(), item);
                    if let Some(version) = item.versions.last() {
                        pool.create_file(path, timestamp(version.date)?, version.blocks.len())?;
                    } else {
                        DirBuilder::new().mode(0o700).create(path)?;
                    }
                }
                stage_state = Some((stage, pool, parent, output_path));
            }
        }

        let mut written: u64 = 0;
        for (digest, part) in &plan.parts {
            let block = self.content(digest, part.size)?;
            if let Some((_, ref mut pool, _, _)) = stage_state {
                for &(file_idx, file_offset) in &part.targets {
                    let next_written = written
                        .checked_add(block.len() as u64)
                        .ok_or_else(|| expansion_limit_error(u64::MAX, max_expanded_bytes))?;
                    if next_written > plan.summary.bytes || next_written > max_expanded_bytes {
                        return Err(expansion_limit_error(next_written, max_expanded_bytes));
                    }
                    pool.write_block(file_idx, file_offset, block)?;
                    written = next_written;
                }
            }
        }

        // Authenticate the end marker and EOF before publishing any staged output.
        require(self.frame(4, Some(8))? == b"complete" && self.file.read(&mut [0])? == 0)?;

        if output.is_some() && plan.active.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "No current files or folders to extract",
            ));
        }

        if let Some((mut stage, pool, parent, output_path)) = stage_state {
            drop(pool);
            for &(_, index) in plan.active.iter().rev() {
                let item = &plan.entries[index];
                if item.kind == Kind::Folder {
                    let dir = File::open(plan.path(stage.path(), item))?;
                    dir.set_modified(timestamp(item.modified)?)?;
                    dir.sync_all()?;
                }
            }
            // Directory-level durability sync prior to atomic publication.
            File::open(stage.path())?.sync_all()?;
            // Fail closed if the filesystem cannot atomically publish without replacement.
            renameat_with(CWD, stage.path(), CWD, output_path, RenameFlags::NOREPLACE)?;
            stage.disable_cleanup(true);
            if let Ok(dir) = File::open(parent) {
                let _ = dir.sync_all();
            }
        }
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
    let mut reader = Reader::new(file, code);
    let plan = reader.read_plan()?;
    reader.stream_and_finish(
        &plan,
        output,
        MAX_EXPANDED_BYTES,
        EXPANSION_BASELINE_BYTES,
        MAX_EXPANSION_FACTOR,
        FREE_SPACE_HEADROOM_BYTES,
        available_disk_space,
    )?;
    Ok(plan.summary)
}

#[cfg(test)]
mod tests;
