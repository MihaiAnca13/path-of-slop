//! Updates the program from this repository's GitHub releases.
//!
//! It works like PoB's own updater: check at start, tell the player, and only on a click download, check and
//! swap the whole folder. A release is one archive per system with the program, PoB's `src/` and `runtime/lua/`.
//!
//! The steps, and where each can fail without harm (the running version always stays whole):
//! 1. `check`: asks GitHub for the newest published `slop-v*` release, reads its `update-manifest.json`.
//! 2. `prepare`: downloads the archive next to the install folder, checks its size, SHA-256 and minisign
//!    signature, unpacks it into `<folder>.unpacking`, checks the layout, and renames it to `<folder>.new`.
//!    An archive that doesn't verify is deleted and never unpacked.
//! 3. `restart`: stops the engines, copies this program into a temp folder, starts the copy and exits. The copy
//!    (`helper`) waits for this process to end, renames `<folder>` to `<folder>.old` and `<folder>.new` to
//!    `<folder>`, starts the new program, and removes `.old`. If any rename or the start fails, it puts the old
//!    folder back and starts that.
//!
//! Builds are in the user's Documents folder and the window's own data in the app data folder: neither is in
//! the install folder, so neither is touched. The only user files that can be in it are PoB's `src/Builds` and
//! `src/Settings.xml` (PoB run from a checkout keeps them there); those are copied into the new folder.
//!
//! Nothing here runs unless the window asks: no timer, no thread, no network while idle.

use semver::Version;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

/// The repository whose releases are the updates.
const REPO: &str = "MihaiAnca13/path-of-slop";
/// Release tags of this fork; upstream's are `v*`.
const TAG_PREFIX: &str = "slop-v";
/// The release asset that lists the archives (see `app/tools/update_manifest.py`).
const MANIFEST_ASSET: &str = "update-manifest.json";
/// The minisign public key the archives must be signed with. A placeholder until the owner makes the key pair.
const PUBLIC_KEY: &str = include_str!("../update-key.pub");
/// How long the helper waits for a stuck rename (a virus scanner still holding a file) before it gives up.
const RENAME_ATTEMPTS: u32 = 40;
/// How long the new program has to stay up before the old folder is deleted.
const SETTLE: Duration = Duration::from_secs(6);

/// The running version, stamped from the release tag by the release workflow (`app/tools/stamp_version.py`).
pub fn current_version() -> Version {
    Version::parse(env!("CARGO_PKG_VERSION")).expect("Cargo.toml has a version")
}

/// The name of this system's entry in the manifest.
pub fn this_target() -> &'static str {
    if cfg!(all(windows, target_arch = "x86_64")) {
        "windows-x86_64"
    } else if cfg!(all(target_os = "linux", target_arch = "x86_64")) {
        "linux-x86_64"
    } else {
        "unsupported"
    }
}

// ---------------------------------------------------------------------------------------------------------------
// What GitHub and the manifest say

#[derive(Deserialize)]
struct Asset {
    name: String,
    browser_download_url: String,
}

#[derive(Deserialize)]
struct Release {
    tag_name: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    html_url: String,
    #[serde(default)]
    assets: Vec<Asset>,
}

/// One archive: what it is called, how big it is and how it is signed.
#[derive(Deserialize, Serialize, Clone, Debug, PartialEq)]
pub struct Target {
    pub archive: String,
    pub size: u64,
    pub sha256: String,
    /// The whole `.minisig` file. Its trusted comment is `<tag> <archive>`, so a signature is good for one file in
    /// one release only.
    pub signature: String,
}

/// `update-manifest.json`, attached to every release by the release workflow:
/// `{ "version": "0.3.0", "tag": "slop-v0.3.0", "targets": { "windows-x86_64": { "archive", "size", "sha256", "signature" } } }`
#[derive(Deserialize, Serialize, Clone, Debug, PartialEq)]
pub struct Manifest {
    pub version: String,
    pub tag: String,
    pub targets: BTreeMap<String, Target>,
}

impl Manifest {
    /// Reads a manifest and checks it belongs to the release `tag` that it was found on.
    pub fn parse(text: &str, tag: &str) -> Result<Manifest, String> {
        let manifest: Manifest = serde_json::from_str(text).map_err(|error| format!("the update manifest is not valid: {error}"))?;
        if manifest.tag != tag {
            return Err(format!("the manifest on release {tag} is for {}", manifest.tag));
        }
        let version = version_of_tag(tag).ok_or_else(|| format!("{tag} is not a release tag of this program"))?;
        if Version::parse(&manifest.version).ok() != Some(version) {
            return Err(format!("the manifest says version {} on release {tag}", manifest.version));
        }
        Ok(manifest)
    }
}

/// `slop-v0.3.0` is 0.3.0; anything else is nothing.
pub fn version_of_tag(tag: &str) -> Option<Version> {
    Version::parse(tag.strip_prefix(TAG_PREFIX)?).ok()
}

/// The newest published release that is newer than `current`. Drafts and pre-releases don't count, nor do tags
/// that aren't this program's.
fn newest_release<'a>(releases: &'a [Release], current: &Version) -> Option<(Version, &'a Release)> {
    releases
        .iter()
        .filter(|release| !release.draft && !release.prerelease)
        .filter_map(|release| Some((version_of_tag(&release.tag_name)?, release)))
        .filter(|(version, _)| version > current)
        .max_by(|a, b| a.0.cmp(&b.0))
}

/// What the window is told about an update.
#[derive(Serialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Available {
    pub version: String,
    pub tag: String,
    pub notes_url: String,
    pub size: u64,
}

/// An update found by `check`: what to show, and what to download and verify.
#[derive(Clone)]
pub struct Found {
    pub available: Available,
    url: String,
    target: Target,
}

fn release_url_ok(url: &str) -> bool {
    url.starts_with(&format!("https://github.com/{REPO}/"))
}

/// Picks the update out of the releases GitHub listed, given the manifest of the newest one (fetched by `fetch`).
fn found_from(release: &Release, manifest: &Manifest, target_name: &str) -> Result<Option<Found>, String> {
    let Some(target) = manifest.targets.get(target_name) else {
        return Ok(None);
    };
    let asset = release.assets.iter().find(|asset| asset.name == target.archive).ok_or_else(|| format!("release {} has no file {}", release.tag_name, target.archive))?;
    if !release_url_ok(&asset.browser_download_url) || !release_url_ok(&release.html_url) {
        return Err("the release points outside this repository".to_string());
    }
    Ok(Some(Found {
        available: Available { version: manifest.version.clone(), tag: manifest.tag.clone(), notes_url: release.html_url.clone(), size: target.size },
        url: asset.browser_download_url.clone(),
        target: target.clone(),
    }))
}

fn client() -> Result<reqwest::blocking::Client, String> {
    reqwest::blocking::Client::builder()
        .user_agent(format!("path-of-slop/{}", current_version()))
        .connect_timeout(Duration::from_secs(15))
        .timeout(Duration::from_secs(60 * 30))
        .build()
        .map_err(|error| error.to_string())
}

/// Asks GitHub. None when this is the newest, or the newest has no archive for this system.
pub fn check() -> Result<Option<Found>, String> {
    let client = client()?;
    let list = client
        .get(format!("https://api.github.com/repos/{REPO}/releases?per_page=30"))
        .header("Accept", "application/vnd.github+json")
        .timeout(Duration::from_secs(30))
        .send()
        .and_then(|response| response.error_for_status())
        .map_err(|error| format!("can't reach GitHub: {error}"))?
        .text()
        .map_err(|error| error.to_string())?;
    let releases: Vec<Release> = serde_json::from_str(&list).map_err(|error| format!("GitHub's answer is not what was expected: {error}"))?;
    let Some((_, release)) = newest_release(&releases, &current_version()) else {
        return Ok(None);
    };
    let Some(asset) = release.assets.iter().find(|asset| asset.name == MANIFEST_ASSET) else {
        return Ok(None);
    };
    if !release_url_ok(&asset.browser_download_url) {
        return Err("the release points outside this repository".to_string());
    }
    let text = client
        .get(&asset.browser_download_url)
        .timeout(Duration::from_secs(30))
        .send()
        .and_then(|response| response.error_for_status())
        .and_then(|response| response.text())
        .map_err(|error| format!("can't read the update manifest: {error}"))?;
    let manifest = Manifest::parse(&text, &release.tag_name)?;
    found_from(release, &manifest, this_target())
}

// ---------------------------------------------------------------------------------------------------------------
// Where the program is, and the folders next to it

/// The folder this program runs from, if it is a release folder that can be replaced: it holds PoB's `src/` and
/// is not a git checkout (a development build runs from `target/`, or from a clone, and is never updated).
pub fn install_dir() -> Option<PathBuf> {
    let dir = std::env::current_exe().ok()?.parent()?.to_path_buf();
    let dir = dir.canonicalize().unwrap_or(dir);
    looks_installed(&dir).then_some(dir)
}

fn looks_installed(dir: &Path) -> bool {
    dir.join("src").join("HeadlessWrapper.lua").is_file() && dir.join("runtime").join("lua").is_dir() && !dir.join(".git").exists()
}

/// `<parent>/<folder name><suffix>`: a sibling of the install folder, so a rename between them stays on one disk.
fn sibling(install: &Path, suffix: &str) -> PathBuf {
    let name = install.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_else(|| "path-of-slop".to_string());
    install.with_file_name(format!("{name}{suffix}"))
}

fn exe_name() -> String {
    format!("path-of-slop{}", std::env::consts::EXE_SUFFIX)
}

/// Removes what an earlier update left over. At start only the half-done downloads go: a `.new` or `.old` can be
/// in use by a helper that is still finishing. `all` (before a new download) clears those and the helper's copies too.
pub fn clean_up(install: &Path, all: bool) {
    let suffixes: &[&str] = if all { &[".download", ".unpacking", ".new", ".old"] } else { &[".download", ".unpacking"] };
    for suffix in suffixes {
        let path = sibling(install, suffix);
        if path.is_dir() {
            let _ = fs::remove_dir_all(&path);
        } else if path.exists() {
            let _ = fs::remove_file(&path);
        }
    }
    // The copies of the program that handed over to a new one (Windows can't delete its own file)
    if !all {
        return;
    }
    if let Ok(entries) = fs::read_dir(std::env::temp_dir()) {
        for entry in entries.flatten() {
            if entry.file_name().to_string_lossy().starts_with("path-of-slop-update-") {
                let _ = fs::remove_dir_all(entry.path());
            }
        }
    }
}

/// Whether the folder's parent takes new files: updating needs room next to the install folder.
pub fn can_write_beside(install: &Path) -> bool {
    let probe = sibling(install, ".write-test");
    let ok = fs::create_dir(&probe).is_ok();
    let _ = fs::remove_dir(&probe);
    ok
}

// ---------------------------------------------------------------------------------------------------------------
// Download and verify

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Checks a downloaded archive against what the manifest says, and against `key` (the contents of a minisign
/// `.pub` file). Reads the file once. Nothing is unpacked before this passes.
pub fn verify_file(path: &Path, target: &Target, tag: &str, key: &str) -> Result<(), String> {
    if key.contains("PLACEHOLDER") {
        return Err("this build has no update key, so nothing can be verified".to_string());
    }
    let key = minisign_verify::PublicKey::decode(key).map_err(|error| format!("the program's update key is not valid: {error}"))?;
    let signature = minisign_verify::Signature::decode(&target.signature).map_err(|error| format!("the signature is not valid: {error}"))?;
    let expected_comment = format!("{tag} {}", target.archive);
    if signature.trusted_comment() != expected_comment {
        return Err(format!("the signature is for \"{}\", not for {expected_comment}", signature.trusted_comment()));
    }
    let mut file = fs::File::open(path).map_err(|error| format!("can't read the download: {error}"))?;
    let size = file.metadata().map_err(|error| error.to_string())?.len();
    if size != target.size {
        return Err(format!("the download is {size} bytes, the manifest says {}", target.size));
    }
    let mut verifier = key.verify_stream(&signature).map_err(|error| format!("can't check the signature: {error}"))?;
    let mut hash = Sha256::new();
    let mut buffer = vec![0u8; 1 << 16];
    loop {
        let count = file.read(&mut buffer).map_err(|error| format!("can't read the download: {error}"))?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
        verifier.update(&buffer[..count]);
    }
    if hex(&hash.finalize()) != target.sha256.to_lowercase() {
        return Err("the download's SHA-256 is not the one in the manifest".to_string());
    }
    verifier.finalize().map_err(|_| "the signature does not match the download".to_string())
}

/// Downloads `url` into `path`, at most `limit` bytes. `progress(done)` is called as it goes.
fn download(url: &str, path: &Path, limit: u64, progress: &mut dyn FnMut(u64)) -> Result<(), String> {
    let mut response = client()?.get(url).send().and_then(|response| response.error_for_status()).map_err(|error| format!("the download failed: {error}"))?;
    let mut file = fs::File::create(path).map_err(|error| format!("can't write the download: {error}"))?;
    let mut buffer = vec![0u8; 1 << 16];
    let mut done = 0u64;
    loop {
        let count = response.read(&mut buffer).map_err(|error| format!("the download was interrupted: {error}"))?;
        if count == 0 {
            break;
        }
        done += count as u64;
        if done > limit {
            return Err("the download is bigger than the manifest says".to_string());
        }
        file.write_all(&buffer[..count]).map_err(|error| format!("can't write the download: {error}"))?;
        progress(done);
    }
    file.sync_all().map_err(|error| error.to_string())
}

// ---------------------------------------------------------------------------------------------------------------
// Unpack

/// The path inside the archive without its first folder ("Path of Slop/src/x" is "src/x"), or None for the folder
/// itself. Errors on anything that could leave the destination.
fn strip_top(name: &Path) -> Result<Option<PathBuf>, String> {
    let mut parts = name.components();
    match parts.next() {
        Some(Component::Normal(_)) => {}
        _ => return Err(format!("the archive has an unsafe path: {}", name.display())),
    }
    let mut rest = PathBuf::new();
    for part in parts {
        match part {
            Component::Normal(part) => rest.push(part),
            Component::CurDir => {}
            _ => return Err(format!("the archive has an unsafe path: {}", name.display())),
        }
    }
    Ok((!rest.as_os_str().is_empty()).then_some(rest))
}

/// Unpacks a `.zip` or `.tar.gz` into `dest`, leaving out the single top folder every release archive has.
pub fn unpack(archive: &Path, dest: &Path) -> Result<(), String> {
    fs::create_dir_all(dest).map_err(|error| format!("can't make {}: {error}", dest.display()))?;
    let name = archive.file_name().map(|name| name.to_string_lossy().to_lowercase()).unwrap_or_default();
    if name.ends_with(".zip") {
        unpack_zip(archive, dest)
    } else if name.ends_with(".tar.gz") {
        unpack_tar(archive, dest)
    } else {
        Err(format!("don't know how to unpack {name}"))
    }
}

fn unpack_zip(archive: &Path, dest: &Path) -> Result<(), String> {
    let file = fs::File::open(archive).map_err(|error| error.to_string())?;
    let mut zip = zip::ZipArchive::new(file).map_err(|error| format!("the archive is not a zip: {error}"))?;
    for index in 0..zip.len() {
        let mut entry = zip.by_index(index).map_err(|error| error.to_string())?;
        let Some(name) = entry.enclosed_name() else {
            return Err(format!("the archive has an unsafe path: {:?}", entry.name()));
        };
        let Some(relative) = strip_top(&name)? else { continue };
        let target = dest.join(&relative);
        if entry.is_dir() {
            fs::create_dir_all(&target).map_err(|error| error.to_string())?;
            continue;
        }
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
        let mut out = fs::File::create(&target).map_err(|error| format!("can't write {}: {error}", target.display()))?;
        io::copy(&mut entry, &mut out).map_err(|error| format!("can't unpack {}: {error}", relative.display()))?;
    }
    Ok(())
}

fn unpack_tar(archive: &Path, dest: &Path) -> Result<(), String> {
    let file = fs::File::open(archive).map_err(|error| error.to_string())?;
    let mut tar = tar::Archive::new(flate2::read::GzDecoder::new(io::BufReader::new(file)));
    tar.set_preserve_permissions(true);
    for entry in tar.entries().map_err(|error| format!("the archive is not a tar.gz: {error}"))? {
        let mut entry = entry.map_err(|error| error.to_string())?;
        let name = entry.path().map_err(|error| error.to_string())?.into_owned();
        let Some(relative) = strip_top(&name)? else { continue };
        let target = dest.join(&relative);
        let kind = entry.header().entry_type();
        if kind.is_dir() {
            fs::create_dir_all(&target).map_err(|error| error.to_string())?;
        } else if kind.is_file() {
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent).map_err(|error| error.to_string())?;
            }
            entry.unpack(&target).map_err(|error| format!("can't unpack {}: {error}", relative.display()))?;
        } else {
            return Err(format!("the archive has something that is not a file: {}", name.display()));
        }
    }
    Ok(())
}

/// A folder that can replace the install folder: the program and PoB's `src/` and `runtime/lua/` are in it.
fn looks_complete(dir: &Path) -> Result<(), String> {
    for needed in [exe_name().as_str(), "src/HeadlessWrapper.lua", "src/Ext/Engine/Boot.lua", "runtime/lua"] {
        if !dir.join(needed).exists() {
            return Err(format!("the update has no {needed}"));
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------------------------------------------
// Prepare: download, verify, unpack

/// Downloads, verifies and unpacks `found` into `<install>.new`. On any failure everything it made is removed and
/// the install folder has not been touched.
pub fn prepare(install: &Path, found: &Found, progress: &mut dyn FnMut(u64)) -> Result<(), String> {
    let result = prepare_inner(install, found, PUBLIC_KEY, progress);
    if result.is_err() {
        for suffix in [".download", ".unpacking", ".new"] {
            let path = sibling(install, suffix);
            let _ = fs::remove_file(&path);
            let _ = fs::remove_dir_all(&path);
        }
    }
    result
}

fn prepare_inner(install: &Path, found: &Found, key: &str, progress: &mut dyn FnMut(u64)) -> Result<(), String> {
    if !can_write_beside(install) {
        return Err(format!("can't write next to {}: move the folder somewhere you can write, or run the update by hand", install.display()));
    }
    clean_up(install, true);
    // The file keeps the archive's own ending, which says how to unpack it
    let download_dir = sibling(install, ".download");
    fs::create_dir_all(&download_dir).map_err(|error| error.to_string())?;
    let archive = download_dir.join(&found.target.archive);
    download(&found.url, &archive, found.target.size, progress)?;
    stage(install, &archive, &found.target, &found.available.tag, key)
}

/// The part after the download: verify, unpack, check, move into place.
fn stage(install: &Path, archive: &Path, target: &Target, tag: &str, key: &str) -> Result<(), String> {
    verify_file(archive, target, tag, key)?;
    let unpacking = sibling(install, ".unpacking");
    unpack(archive, &unpacking)?;
    looks_complete(&unpacking)?;
    fs::rename(&unpacking, sibling(install, ".new")).map_err(|error| format!("can't put the update in place: {error}"))?;
    let _ = fs::remove_dir_all(sibling(install, ".download"));
    Ok(())
}

/// Whether an update is downloaded and waiting for the restart.
pub fn staged(install: &Path) -> bool {
    looks_complete(&sibling(install, ".new")).is_ok()
}

// ---------------------------------------------------------------------------------------------------------------
// Swap

type Rename<'a> = &'a dyn Fn(&Path, &Path) -> io::Result<()>;

/// Renames, trying again for a while: on Windows a folder can't be renamed while something still holds a file in it.
fn rename_retrying(rename: Rename, from: &Path, to: &Path, attempts: u32, pause: Duration) -> io::Result<()> {
    let mut last = None;
    for attempt in 0..attempts.max(1) {
        match rename(from, to) {
            Ok(()) => return Ok(()),
            Err(error) => last = Some(error),
        }
        if attempt + 1 < attempts {
            std::thread::sleep(pause);
        }
    }
    Err(last.expect("at least one attempt"))
}

fn copy_dir(from: &Path, to: &Path) -> io::Result<()> {
    fs::create_dir_all(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let target = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir(&entry.path(), &target)?;
        } else {
            fs::copy(entry.path(), &target)?;
        }
    }
    Ok(())
}

/// Copies what a player can have put into the install folder into the new one: PoB run from a checkout keeps its
/// builds and settings in `src/`. Anything the new folder already has is left as it is.
fn carry_over(install: &Path, new: &Path) -> io::Result<()> {
    for relative in ["src/Builds", "src/Settings.xml"] {
        let from = install.join(relative);
        let to = new.join(relative);
        if to.exists() {
            continue;
        }
        if from.is_dir() {
            copy_dir(&from, &to)?;
        } else if from.is_file() {
            fs::copy(&from, &to)?;
        }
    }
    Ok(())
}

/// `<install>` becomes `<install>.old` and `<install>.new` becomes `<install>`. If it fails the install folder is as
/// it was: a failure before the first rename changes nothing, and one at the second puts `.old` back.
pub fn swap(install: &Path, rename: Rename, attempts: u32, pause: Duration) -> Result<(), String> {
    let (new, old) = (sibling(install, ".new"), sibling(install, ".old"));
    looks_complete(&new)?;
    if !install.is_dir() {
        return Err(format!("{} is not there", install.display()));
    }
    if old.exists() {
        fs::remove_dir_all(&old).map_err(|error| format!("can't remove the old {}: {error}", old.display()))?;
    }
    carry_over(install, &new).map_err(|error| format!("can't carry your files over: {error}"))?;
    rename_retrying(rename, install, &old, attempts, pause).map_err(|error| format!("can't move {} aside: {error}", install.display()))?;
    if let Err(error) = rename_retrying(rename, &new, install, attempts, pause) {
        return match rename_retrying(rename, &old, install, attempts, pause) {
            Ok(()) => Err(format!("can't put the update in place: {error}")),
            Err(back) => Err(format!("can't put the update in place ({error}), and can't put the old one back ({back}): it is in {}", old.display())),
        };
    }
    Ok(())
}

/// Puts the old folder back after the swap, when the new program did not start.
pub fn undo_swap(install: &Path, rename: Rename, attempts: u32, pause: Duration) -> Result<(), String> {
    let (new, old) = (sibling(install, ".new"), sibling(install, ".old"));
    rename_retrying(rename, install, &new, attempts, pause).map_err(|error| format!("can't move the update aside: {error}"))?;
    rename_retrying(rename, &old, install, attempts, pause).map_err(|error| format!("can't put the old version back: {error}"))
}

// ---------------------------------------------------------------------------------------------------------------
// The helper: the copy of this program that does the swap

const HELPER_FLAG: &str = "--apply-update";

/// What the helper leaves for the next start of the window to show.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Report {
    pub ok: bool,
    /// The version the update was for.
    pub version: String,
    pub message: String,
}

fn write_report(path: &Path, report: &Report) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let _ = fs::write(path, serde_json::to_string(report).unwrap_or_default());
}

/// Reads the helper's report once: it is deleted as it is read.
pub fn take_report(path: &Path) -> Option<Report> {
    let report = serde_json::from_str(&fs::read_to_string(path).ok()?).ok();
    let _ = fs::remove_file(path);
    report
}

/// Called first thing in `main`. When this process is the helper it does the swap and never returns.
pub fn run_helper_if_requested() {
    let mut args = std::env::args_os().skip(1);
    if args.next().as_deref() != Some(std::ffi::OsStr::new(HELPER_FLAG)) {
        return;
    }
    let (Some(install), Some(version), Some(report)) = (args.next(), args.next(), args.next()) else {
        std::process::exit(2);
    };
    let install = PathBuf::from(install);
    let version = version.to_string_lossy().into_owned();
    let report_path = PathBuf::from(report);

    // The window's process holds the other end of our input; it closes when that process ends
    let _ = io::stdin().read_to_end(&mut Vec::new());

    let rename = |from: &Path, to: &Path| fs::rename(from, to);
    let pause = Duration::from_millis(500);
    let outcome = swap(&install, &rename, RENAME_ATTEMPTS, pause);
    let program = install.join(exe_name());
    let report = match outcome {
        Err(message) => {
            let _ = start(&program, &install);
            Report { ok: false, version, message }
        }
        Ok(()) => match start(&program, &install) {
            Ok(mut child) => {
                std::thread::sleep(SETTLE);
                // A program that is already gone with an error did not start properly
                match child.try_wait() {
                    Ok(Some(status)) if !status.success() => {
                        let _ = undo_swap(&install, &rename, RENAME_ATTEMPTS, pause);
                        let _ = start(&program, &install);
                        Report { ok: false, version, message: format!("the new version stopped at once ({status}); the old one is back") }
                    }
                    _ => {
                        let _ = fs::remove_dir_all(sibling(&install, ".old"));
                        Report { ok: true, version, message: String::new() }
                    }
                }
            }
            Err(error) => {
                let _ = undo_swap(&install, &rename, RENAME_ATTEMPTS, pause);
                let _ = start(&program, &install);
                Report { ok: false, version, message: format!("the new version would not start ({error}); the old one is back") }
            }
        },
    };
    write_report(&report_path, &report);
    std::process::exit(0);
}

fn start(program: &Path, folder: &Path) -> io::Result<std::process::Child> {
    std::process::Command::new(program).current_dir(folder).stdin(std::process::Stdio::null()).spawn()
}

/// Hands over: copies this program to a temp folder, starts the copy as the helper, and returns. The caller then
/// exits the process, which is what the helper waits for. The engines must be stopped before.
pub fn hand_over(install: &Path, version: &str, report: &Path) -> Result<(), String> {
    if !staged(install) {
        return Err("no update is ready".to_string());
    }
    let current = std::env::current_exe().map_err(|error| error.to_string())?;
    let folder = std::env::temp_dir().join(format!("path-of-slop-update-{}", std::process::id()));
    fs::create_dir_all(&folder).map_err(|error| format!("can't make a temp folder: {error}"))?;
    let copy = folder.join(exe_name());
    fs::copy(&current, &copy).map_err(|error| format!("can't copy the program to {}: {error}", folder.display()))?;
    let mut helper = std::process::Command::new(&copy)
        .arg(HELPER_FLAG)
        .arg(install)
        .arg(version)
        .arg(report)
        .stdin(std::process::Stdio::piped())
        .spawn()
        .map_err(|error| format!("can't start the updater: {error}"))?;
    // Kept open until this process ends: that is the helper's signal to go on
    std::mem::forget(helper.stdin.take());
    std::mem::forget(helper);
    Ok(())
}

// ---------------------------------------------------------------------------------------------------------------
// Settings and what the window can see

/// The one setting: whether to look for updates by itself.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Settings {
    pub checks: bool,
}

impl Default for Settings {
    fn default() -> Settings {
        Settings { checks: true }
    }
}

impl Settings {
    pub fn load(path: &Path) -> Settings {
        fs::read_to_string(path).ok().and_then(|text| serde_json::from_str(&text).ok()).unwrap_or_default()
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
        fs::write(path, serde_json::to_string(self).unwrap_or_default()).map_err(|error| error.to_string())
    }
}

/// What the window may do, and why not.
pub fn unsupported_reason() -> Option<&'static str> {
    if this_target() == "unsupported" {
        Some("There is no update archive for this system yet.")
    } else if PUBLIC_KEY.contains("PLACEHOLDER") {
        Some("This build carries no update key, so it can't check updates.")
    } else if install_dir().is_none() {
        Some("This copy runs from a development folder, which is not updated.")
    } else {
        None
    }
}

/// The update `check` found, kept here so that the window can only ask for it, not name a file to fetch.
#[derive(Default)]
pub struct State {
    found: Mutex<Option<Found>>,
    /// The update that was downloaded and verified in this run, waiting for the restart.
    ready: Mutex<Option<Available>>,
    /// Stops two downloads, or a download and a restart, at once.
    busy: Mutex<bool>,
    /// Set once the leftovers of an earlier update have been looked at.
    cleaned: Mutex<bool>,
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

// ---------------------------------------------------------------------------------------------------------------
// The commands the window sends

use crate::session::Shared;
use std::sync::Arc;
use tauri::{AppHandle, Emitter, Manager};

/// The window's own data folder: the update setting and the helper's report are kept there.
fn data_file(app: &AppHandle, name: &str) -> PathBuf {
    app.path().app_local_data_dir().unwrap_or_else(|_| std::env::temp_dir().join("path-of-slop")).join(name)
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Info {
    pub current: String,
    /// Why this copy can't update itself, if it can't.
    pub unsupported: Option<&'static str>,
    pub checks: bool,
    /// An update that is downloaded and waits for the restart.
    pub ready: Option<Available>,
    /// How the last update ended, shown once.
    pub report: Option<Report>,
}

#[tauri::command]
pub fn update_info(app: AppHandle, state: tauri::State<'_, State>) -> Info {
    let unsupported = unsupported_reason();
    if let Some(install) = install_dir().filter(|_| unsupported.is_none()) {
        let mut cleaned = lock(&state.cleaned);
        if !*cleaned {
            *cleaned = true;
            clean_up(&install, false);
        }
    }
    Info {
        current: current_version().to_string(),
        unsupported,
        checks: Settings::load(&data_file(&app, "updates.json")).checks,
        ready: lock(&state.ready).clone(),
        report: take_report(&data_file(&app, "update-report.json")),
    }
}

#[tauri::command]
pub fn set_update_checks(app: AppHandle, enabled: bool) -> Result<(), String> {
    Settings { checks: enabled }.save(&data_file(&app, "updates.json"))
}

/// Asks GitHub whether there is a newer release. `manual` is the player's own request: it ignores the setting and
/// says why when it can't.
#[tauri::command]
pub async fn check_update(app: AppHandle, state: tauri::State<'_, State>, manual: bool) -> Result<Option<Available>, String> {
    if let Some(reason) = unsupported_reason() {
        return if manual { Err(reason.to_string()) } else { Ok(None) };
    }
    if !manual && !Settings::load(&data_file(&app, "updates.json")).checks {
        return Ok(None);
    }
    if let Some(ready) = lock(&state.ready).clone() {
        return Ok(Some(ready));
    }
    let found = tauri::async_runtime::spawn_blocking(check).await.map_err(|error| error.to_string())??;
    let available = found.as_ref().map(|found| found.available.clone());
    *lock(&state.found) = found;
    Ok(available)
}

#[derive(Serialize, Clone)]
struct Progress {
    done: u64,
    total: u64,
}

/// Downloads, verifies and unpacks the update `check_update` found. Progress comes as `update-progress` events.
#[tauri::command]
pub async fn download_update(app: AppHandle, state: tauri::State<'_, State>) -> Result<Available, String> {
    let found = lock(&state.found).clone().ok_or("there is no update to download")?;
    let install = install_dir().ok_or("this copy can't be updated")?;
    {
        let mut busy = lock(&state.busy);
        if *busy {
            return Err("an update is already being downloaded".to_string());
        }
        *busy = true;
    }
    let total = found.available.size;
    let events = app.clone();
    let work = found.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        let mut last = 0u64;
        prepare(&install, &work, &mut |done| {
            // About a hundred events for the whole download
            if done == total || done >= last + total / 100 {
                last = done;
                let _ = events.emit("update-progress", Progress { done, total });
            }
        })
    })
    .await
    .map_err(|error| error.to_string())
    .and_then(|result| result);
    *lock(&state.busy) = false;
    result?;
    *lock(&state.ready) = Some(found.available.clone());
    Ok(found.available)
}

/// Stops the engines, hands over to the helper and ends the program. The helper swaps the folders and starts the
/// new version.
#[tauri::command]
pub async fn restart_update(app: AppHandle, state: tauri::State<'_, State>, shared: tauri::State<'_, Arc<Shared>>) -> Result<(), String> {
    let ready = lock(&state.ready).clone().ok_or("no update is ready")?;
    let install = install_dir().ok_or("this copy can't be updated")?;
    if *lock(&state.busy) {
        return Err("an update is being downloaded".to_string());
    }
    let report = data_file(&app, "update-report.json");
    let version = ready.version.clone();
    // The helper is started first: if it can't be, the engines are still running
    tauri::async_runtime::spawn_blocking(move || hand_over(&install, &version, &report)).await.map_err(|error| error.to_string())??;
    let shared = shared.inner().clone();
    // The engines are this same program file, and Windows can't replace a running one
    tauri::async_runtime::spawn_blocking(move || shared.stop_engines()).await.map_err(|error| error.to_string())?;
    app.exit(0);
    Ok(())
}

/// Opens the release's page in the browser. Only the address `check_update` found, never one the window names.
#[tauri::command]
pub fn open_release_notes(state: tauri::State<'_, State>) -> Result<(), String> {
    let url = lock(&state.found).as_ref().map(|found| found.available.notes_url.clone()).ok_or("there is no release to show")?;
    if !release_url_ok(&url) {
        return Err("the release page is not in this repository".to_string());
    }
    open_in_browser(&url).map_err(|error| format!("can't open the browser: {error}"))
}

pub(crate) fn open_in_browser(url: &str) -> io::Result<()> {
    #[cfg(windows)]
    let mut command = {
        use std::os::windows::process::CommandExt;
        let mut command = std::process::Command::new("cmd");
        command.args(["/C", "start", ""]).arg(url).creation_flags(0x0800_0000);
        command
    };
    #[cfg(target_os = "macos")]
    let mut command = {
        let mut command = std::process::Command::new("open");
        command.arg(url);
        command
    };
    #[cfg(not(any(windows, target_os = "macos")))]
    let mut command = {
        let mut command = std::process::Command::new("xdg-open");
        command.arg(url);
        command
    };
    command.spawn().map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::sync::atomic::{AtomicU32, Ordering};

    static COUNTER: AtomicU32 = AtomicU32::new(0);

    /// A fresh empty folder under the system's temp folder.
    fn scratch(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("slop-updater-test-{}-{label}-{}", std::process::id(), COUNTER.fetch_add(1, Ordering::SeqCst)));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn put(path: &Path, text: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    /// A folder shaped like a release, with `marker` in `src/version.txt` to tell versions apart.
    fn release_folder(dir: &Path, marker: &str) {
        put(&dir.join(exe_name()), "program");
        put(&dir.join("src/HeadlessWrapper.lua"), "");
        put(&dir.join("src/Ext/Engine/Boot.lua"), "");
        put(&dir.join("src/version.txt"), marker);
        put(&dir.join("runtime/lua/x.lua"), "");
    }

    fn marker(dir: &Path) -> String {
        fs::read_to_string(dir.join("src/version.txt")).unwrap()
    }

    fn release(tag: &str, draft: bool, prerelease: bool) -> Release {
        Release { tag_name: tag.to_string(), draft, prerelease, html_url: format!("https://github.com/{REPO}/releases/tag/{tag}"), assets: Vec::new() }
    }

    #[test]
    fn tags_give_versions_and_versions_compare_as_numbers() {
        assert_eq!(version_of_tag("slop-v0.3.0"), Some(Version::new(0, 3, 0)));
        assert_eq!(version_of_tag("v2.4.0"), None, "upstream's tags are not ours");
        assert_eq!(version_of_tag("slop-vnext"), None);
        assert!(version_of_tag("slop-v0.10.0").unwrap() > version_of_tag("slop-v0.9.0").unwrap(), "0.10 is after 0.9");
        assert!(version_of_tag("slop-v1.0.0").unwrap() > version_of_tag("slop-v1.0.0-rc1").unwrap());
    }

    #[test]
    fn only_a_newer_published_release_counts() {
        let releases = vec![
            release("slop-v0.2.0", false, false),
            release("slop-v0.4.0", true, false),   // a draft
            release("slop-v0.5.0", false, true),   // a pre-release
            release("v9.9.9", false, false),       // upstream's
            release("slop-v0.3.0", false, false),
            release("slop-v0.1.0", false, false),
        ];
        let (version, found) = newest_release(&releases, &Version::new(0, 1, 0)).unwrap();
        assert_eq!((version, found.tag_name.as_str()), (Version::new(0, 3, 0), "slop-v0.3.0"));
        assert!(newest_release(&releases, &Version::new(0, 3, 0)).is_none(), "already on the newest");
        assert!(newest_release(&releases, &Version::new(1, 0, 0)).is_none(), "a newer build than any release");
    }

    fn manifest_text(tag: &str, version: &str) -> String {
        format!(
            r#"{{ "version": "{version}", "tag": "{tag}", "targets": {{
                "windows-x86_64": {{ "archive": "PathOfSlop-{version}-win64.zip", "size": 10, "sha256": "ab", "signature": "sig" }},
                "linux-x86_64": {{ "archive": "PathOfSlop-{version}-linux-x86_64.tar.gz", "size": 20, "sha256": "cd", "signature": "sig" }} }} }}"#
        )
    }

    #[test]
    fn a_manifest_lists_an_archive_per_system() {
        let manifest = Manifest::parse(&manifest_text("slop-v0.3.0", "0.3.0"), "slop-v0.3.0").unwrap();
        assert_eq!(manifest.targets["linux-x86_64"].archive, "PathOfSlop-0.3.0-linux-x86_64.tar.gz");
        assert_eq!(manifest.targets["windows-x86_64"].size, 10);
    }

    #[test]
    fn a_manifest_that_does_not_fit_its_release_is_refused() {
        assert!(Manifest::parse(&manifest_text("slop-v0.3.0", "0.3.0"), "slop-v0.4.0").is_err(), "another release's manifest");
        assert!(Manifest::parse(&manifest_text("slop-v0.3.0", "0.2.0"), "slop-v0.3.0").is_err(), "version and tag disagree");
        assert!(Manifest::parse("{ \"version\": ", "slop-v0.3.0").is_err());
        assert!(Manifest::parse(r#"{ "version": "0.3.0", "tag": "slop-v0.3.0" }"#, "slop-v0.3.0").is_err(), "no targets");
    }

    #[test]
    fn a_release_without_an_archive_for_this_system_offers_nothing() {
        let mut manifest = Manifest::parse(&manifest_text("slop-v0.3.0", "0.3.0"), "slop-v0.3.0").unwrap();
        let mut release = release("slop-v0.3.0", false, false);
        release.assets.push(Asset { name: "PathOfSlop-0.3.0-win64.zip".into(), browser_download_url: format!("https://github.com/{REPO}/releases/download/slop-v0.3.0/PathOfSlop-0.3.0-win64.zip") });
        let found = found_from(&release, &manifest, "windows-x86_64").unwrap().unwrap();
        assert_eq!(found.available.version, "0.3.0");
        assert!(found_from(&release, &manifest, "macos-aarch64").unwrap().is_none(), "no macOS archive");
        assert!(found_from(&release, &manifest, "linux-x86_64").is_err(), "listed but not attached");
        // A download address that leaves the repository is refused
        release.assets[0].browser_download_url = "https://example.com/a.zip".into();
        assert!(found_from(&release, &manifest, "windows-x86_64").is_err());
        manifest.targets.clear();
        assert!(found_from(&release, &manifest, "windows-x86_64").unwrap().is_none());
    }

    /// A throwaway key pair, made here: returns the `.pub` file's text and a function that signs.
    fn throwaway_key() -> (String, minisign::SecretKey, minisign::PublicKey) {
        let pair = minisign::KeyPair::generate_unencrypted_keypair(minisign::KeyAlgorithm::Ed25519).unwrap();
        (pair.pk.to_box().unwrap().to_string(), pair.sk, pair.pk)
    }

    fn sign(secret: &minisign::SecretKey, public: &minisign::PublicKey, data: &[u8], trusted: &str) -> String {
        minisign::sign(Some(public), secret, io::Cursor::new(data), Some(trusted), Some("test")).unwrap().to_string()
    }

    fn target_for(data: &[u8], signature: String) -> Target {
        Target { archive: "a.zip".into(), size: data.len() as u64, sha256: hex(&Sha256::digest(data)), signature }
    }

    #[test]
    fn a_signed_archive_verifies_and_a_changed_one_does_not() {
        let dir = scratch("verify");
        let (key, secret, public) = throwaway_key();
        let data = b"the whole archive".to_vec();
        let target = target_for(&data, sign(&secret, &public, &data, "slop-v0.3.0 a.zip"));
        let file = dir.join("a.zip");
        fs::write(&file, &data).unwrap();
        verify_file(&file, &target, "slop-v0.3.0", &key).unwrap();

        // One byte changed, same size: the SHA-256 and the signature both fail
        let mut tampered = data.clone();
        tampered[3] ^= 1;
        fs::write(&file, &tampered).unwrap();
        assert!(verify_file(&file, &target, "slop-v0.3.0", &key).is_err());
        // Even with the manifest's hash made to fit, the signature still refuses it
        let forged = Target { sha256: hex(&Sha256::digest(&tampered)), ..target.clone() };
        assert!(verify_file(&file, &forged, "slop-v0.3.0", &key).unwrap_err().contains("signature"));
        // Cut short
        fs::write(&file, &data[..5]).unwrap();
        assert!(verify_file(&file, &target, "slop-v0.3.0", &key).is_err());
    }

    #[test]
    fn a_signature_from_another_key_or_for_another_file_is_refused() {
        let dir = scratch("verify-other");
        let (key, _, _) = throwaway_key();
        let (_, other_secret, other_public) = throwaway_key();
        let data = b"archive".to_vec();
        let file = dir.join("a.zip");
        fs::write(&file, &data).unwrap();
        let by_other = target_for(&data, sign(&other_secret, &other_public, &data, "slop-v0.3.0 a.zip"));
        assert!(verify_file(&file, &by_other, "slop-v0.3.0", &key).is_err(), "signed with a key the program doesn't carry");

        let (key, secret, public) = throwaway_key();
        let old_release = target_for(&data, sign(&secret, &public, &data, "slop-v0.2.0 a.zip"));
        assert!(verify_file(&file, &old_release, "slop-v0.3.0", &key).is_err(), "an older release's signature, replayed");
        let other_file = target_for(&data, sign(&secret, &public, &data, "slop-v0.3.0 b.zip"));
        assert!(verify_file(&file, &other_file, "slop-v0.3.0", &key).is_err(), "another file's signature");
        let unsigned = target_for(&data, String::new());
        assert!(verify_file(&file, &unsigned, "slop-v0.3.0", &key).is_err(), "no signature");
    }

    #[test]
    fn the_placeholder_key_verifies_nothing() {
        let dir = scratch("placeholder");
        let file = dir.join("a.zip");
        fs::write(&file, b"x").unwrap();
        let target = target_for(b"x", "sig".into());
        assert!(verify_file(&file, &target, "slop-v0.3.0", PUBLIC_KEY).is_err());
    }

    /// Makes a release zip: one top folder, the layout of a release.
    fn make_zip(path: &Path, marker: &str) {
        let mut zip = zip::ZipWriter::new(fs::File::create(path).unwrap());
        let options = zip::write::SimpleFileOptions::default();
        for (name, text) in [(exe_name(), "program"), ("src/HeadlessWrapper.lua".into(), ""), ("src/Ext/Engine/Boot.lua".into(), ""), ("src/version.txt".into(), marker), ("runtime/lua/x.lua".into(), "")] {
            zip.start_file(format!("Path of Slop/{name}"), options).unwrap();
            zip.write_all(text.as_bytes()).unwrap();
        }
        zip.finish().unwrap();
    }

    fn make_tar_gz(path: &Path, marker: &str, extra: Option<(&str, &[u8])>) {
        let encoder = flate2::write::GzEncoder::new(fs::File::create(path).unwrap(), flate2::Compression::fast());
        let mut tar = tar::Builder::new(encoder);
        let mut files = vec![(exe_name(), "program".to_string()), ("src/HeadlessWrapper.lua".into(), String::new()), ("src/Ext/Engine/Boot.lua".into(), String::new()), ("src/version.txt".into(), marker.into()), ("runtime/lua/x.lua".into(), String::new())];
        files.sort();
        for (name, text) in files {
            let mut header = tar::Header::new_gnu();
            header.set_size(text.len() as u64);
            header.set_mode(0o755);
            header.set_cksum();
            tar.append_data(&mut header, format!("Path of Slop/{name}"), text.as_bytes()).unwrap();
        }
        if let Some((name, bytes)) = extra {
            let mut header = tar::Header::new_gnu();
            header.set_size(bytes.len() as u64);
            header.set_mode(0o644);
            // Written straight into the header so that a ".." is not stopped by the builder
            let raw = header.as_old_mut();
            raw.name[..name.len()].copy_from_slice(name.as_bytes());
            header.set_cksum();
            tar.append(&header, bytes).unwrap();
        }
        tar.into_inner().unwrap().finish().unwrap();
    }

    #[test]
    fn a_zip_and_a_tar_gz_unpack_without_their_top_folder() {
        let dir = scratch("unpack");
        make_zip(&dir.join("a.zip"), "zip");
        unpack(&dir.join("a.zip"), &dir.join("from-zip")).unwrap();
        assert_eq!(marker(&dir.join("from-zip")), "zip");
        looks_complete(&dir.join("from-zip")).unwrap();

        make_tar_gz(&dir.join("a.tar.gz"), "tar", None);
        unpack(&dir.join("a.tar.gz"), &dir.join("from-tar")).unwrap();
        assert_eq!(marker(&dir.join("from-tar")), "tar");
        looks_complete(&dir.join("from-tar")).unwrap();
    }

    #[test]
    fn an_archive_that_reaches_outside_its_folder_is_refused() {
        let dir = scratch("traversal");
        make_tar_gz(&dir.join("bad.tar.gz"), "x", Some(("Path of Slop/../../escaped.txt", b"x")));
        assert!(unpack(&dir.join("bad.tar.gz"), &dir.join("out")).is_err());
        assert!(!dir.join("escaped.txt").exists() && !dir.parent().unwrap().join("escaped.txt").exists());
    }

    #[test]
    fn staging_unpacks_only_what_verified() {
        let parent = scratch("stage");
        let install = parent.join("Path of Slop");
        release_folder(&install, "old");
        let (key, secret, public) = throwaway_key();
        make_zip(&parent.join("a.zip"), "new");
        let data = fs::read(parent.join("a.zip")).unwrap();
        let good = target_for(&data, sign(&secret, &public, &data, "slop-v0.3.0 a.zip"));

        // Tampered: refused, nothing unpacked
        let mut bad = data.clone();
        let last = bad.len() - 30;
        bad[last] ^= 0xff;
        fs::write(parent.join("bad.zip"), &bad).unwrap();
        let tampered = Target { archive: "a.zip".into(), ..good.clone() };
        assert!(stage(&install, &parent.join("bad.zip"), &tampered, "slop-v0.3.0", &key).is_err());
        assert!(!sibling(&install, ".unpacking").exists() && !sibling(&install, ".new").exists());

        stage(&install, &parent.join("a.zip"), &good, "slop-v0.3.0", &key).unwrap();
        assert!(staged(&install));
        assert_eq!(marker(&sibling(&install, ".new")), "new");
        assert_eq!(marker(&install), "old", "the running folder is untouched");
    }

    #[test]
    fn the_swap_replaces_the_folder_and_keeps_the_old_one_aside() {
        let parent = scratch("swap");
        let install = parent.join("Path of Slop");
        release_folder(&install, "old");
        release_folder(&sibling(&install, ".new"), "new");
        put(&install.join("src/Builds/mine.xml"), "my build");
        put(&install.join("src/Settings.xml"), "my settings");
        swap(&install, &|a, b| fs::rename(a, b), 1, Duration::ZERO).unwrap();
        assert_eq!(marker(&install), "new");
        assert_eq!(marker(&sibling(&install, ".old")), "old");
        assert!(!sibling(&install, ".new").exists());
        assert_eq!(fs::read_to_string(install.join("src/Builds/mine.xml")).unwrap(), "my build", "builds kept in src/ come along");
        assert_eq!(fs::read_to_string(install.join("src/Settings.xml")).unwrap(), "my settings");

        // And the way back, when the new program doesn't start
        undo_swap(&install, &|a, b| fs::rename(a, b), 1, Duration::ZERO).unwrap();
        assert_eq!(marker(&install), "old");
        assert_eq!(marker(&sibling(&install, ".new")), "new");
    }

    #[test]
    fn a_failure_at_the_first_rename_changes_nothing() {
        let parent = scratch("swap-first");
        let install = parent.join("Path of Slop");
        release_folder(&install, "old");
        release_folder(&sibling(&install, ".new"), "new");
        let error = swap(&install, &|_, _| Err(io::Error::new(io::ErrorKind::PermissionDenied, "locked")), 1, Duration::ZERO).unwrap_err();
        assert!(error.contains("locked"), "{error}");
        assert_eq!(marker(&install), "old");
        assert_eq!(marker(&sibling(&install, ".new")), "new");
        assert!(!sibling(&install, ".old").exists());
    }

    #[test]
    fn a_failure_halfway_puts_the_old_folder_back() {
        let parent = scratch("swap-half");
        let install = parent.join("Path of Slop");
        release_folder(&install, "old");
        release_folder(&sibling(&install, ".new"), "new");
        let (new, old) = (sibling(&install, ".new"), sibling(&install, ".old"));
        // The second rename (the new folder into place) fails; the third (the way back) works
        let calls = Cell::new(0);
        let rename = |from: &Path, to: &Path| {
            calls.set(calls.get() + 1);
            if from == new && to == install {
                Err(io::Error::new(io::ErrorKind::PermissionDenied, "disk full"))
            } else {
                fs::rename(from, to)
            }
        };
        let error = swap(&install, &rename, 1, Duration::ZERO).unwrap_err();
        assert!(error.contains("disk full"), "{error}");
        assert_eq!(calls.get(), 3);
        assert_eq!(marker(&install), "old", "the old version is back and whole");
        assert_eq!(marker(&new), "new");
        assert!(!old.exists());
        looks_complete(&install).unwrap();
    }

    #[test]
    fn a_rename_that_is_blocked_for_a_while_is_tried_again() {
        let parent = scratch("swap-retry");
        let install = parent.join("Path of Slop");
        release_folder(&install, "old");
        release_folder(&sibling(&install, ".new"), "new");
        let blocked = Cell::new(3);
        let rename = |from: &Path, to: &Path| {
            if blocked.get() > 0 {
                blocked.set(blocked.get() - 1);
                Err(io::Error::new(io::ErrorKind::PermissionDenied, "in use"))
            } else {
                fs::rename(from, to)
            }
        };
        swap(&install, &rename, 5, Duration::ZERO).unwrap();
        assert_eq!(marker(&install), "new");
    }

    #[test]
    fn an_incomplete_update_is_never_swapped_in() {
        let parent = scratch("swap-incomplete");
        let install = parent.join("Path of Slop");
        release_folder(&install, "old");
        put(&sibling(&install, ".new").join("src/version.txt"), "half");
        assert!(swap(&install, &|a, b| fs::rename(a, b), 1, Duration::ZERO).is_err());
        assert_eq!(marker(&install), "old");
    }

    #[test]
    fn the_report_is_read_once() {
        let dir = scratch("report");
        let path = dir.join("update-report.json");
        write_report(&path, &Report { ok: false, version: "0.3.0".into(), message: "no".into() });
        let report = take_report(&path).unwrap();
        assert!((report.ok, report.version.as_str(), report.message.as_str()) == (false, "0.3.0", "no"));
        assert!(take_report(&path).is_none());
    }

    #[test]
    fn checks_are_on_until_turned_off() {
        let dir = scratch("settings");
        let path = dir.join("updates.json");
        assert!(Settings::load(&path).checks);
        Settings { checks: false }.save(&path).unwrap();
        assert!(!Settings::load(&path).checks);
    }
}
