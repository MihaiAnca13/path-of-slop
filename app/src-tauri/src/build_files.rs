//! The build manager's work on the builds folders, done as PoB's own builds screen does it (`src/Modules/BuildList.lua`,
//! `src/Classes/BuildListControl.lua`, `main:CopyFolder` and `main:MoveFolder` in `src/Modules/Main.lua`): new
//! folders, and copying, renaming, moving and deleting builds and folders. The files stay PoB's: a build is
//! `<name>.xml` in its folder, a folder is a plain folder, so PoB's window sees everything the same way afterwards.
//!
//! Only places inside the builds folders the last listing showed can be changed (`ROOTS`): the window can't send a
//! path that reaches anything else.

use crate::builds::BuildEntry;
use crate::session::Shared;
use pob_engine::{Error, Result};
use serde::Serialize;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::UNIX_EPOCH;
use tauri::State;

/// How long a build or folder name may be, as PoB's name box allows.
const LONGEST_NAME: usize = 100;
/// How deep below a builds folder folders are listed: as deep as `builds::list` looks for builds.
const MAX_FOLDER_DEPTH: usize = 4;

/// The builds folders the last listing showed.
static ROOTS: Mutex<Vec<PathBuf>> = Mutex::new(Vec::new());

/// A build of the list, and which builds folder it is in.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Placed {
    #[serde(flatten)]
    pub entry: BuildEntry,
    /// An index into `Listing::folders`; absent for the sample build, which is in none of them.
    pub root: Option<usize>,
}

/// A folder inside a builds folder.
#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Dir {
    pub name: String,
    pub path: String,
    /// An index into `Listing::folders`.
    pub root: usize,
    /// Where it is below its builds folder, "/" between the names ("League/Witch"): what `BuildEntry::folder` is for
    /// the builds inside it.
    pub folder: String,
    /// Milliseconds since 1970, for sorting by last edited.
    pub modified: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Listing {
    pub builds: Vec<Placed>,
    /// The builds folders, PoB's first: the folder of an installed PoB, then that of PoB run from this checkout.
    pub folders: Vec<String>,
    /// Every folder inside them, empty ones too.
    pub dirs: Vec<Dir>,
}

fn millis(meta: &fs::Metadata) -> u64 {
    meta.modified().ok().and_then(|time| time.duration_since(UNIX_EPOCH).ok()).map_or(0, |age| age.as_millis() as u64)
}

fn collect_dirs(root: usize, base: &Path, dir: &Path, depth: usize, out: &mut Vec<Dir>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = entry.metadata() else { continue };
        if !meta.is_dir() || depth >= MAX_FOLDER_DEPTH {
            continue;
        }
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else { continue };
        let folder = path.strip_prefix(base).ok().and_then(Path::to_str).unwrap_or("").replace('\\', "/");
        out.push(Dir { name: name.to_string(), path: path.to_string_lossy().into_owned(), root, folder, modified: millis(&meta) });
        collect_dirs(root, base, &path, depth + 1, out);
    }
}

/// The list of builds with the folders they are in, and the folders inside the builds folders. Remembers the builds
/// folders as the places the other commands may change.
pub fn listing(builds: Vec<BuildEntry>, folders: Vec<String>) -> Listing {
    let roots: Vec<PathBuf> = folders.iter().map(PathBuf::from).collect();
    let mut dirs = Vec::new();
    for (index, root) in roots.iter().enumerate() {
        collect_dirs(index, root, root, 0, &mut dirs);
    }
    let builds = builds
        .into_iter()
        .map(|entry| {
            let root = if entry.source == "sample" { None } else { roots.iter().position(|root| Path::new(&entry.path).starts_with(root)) };
            Placed { entry, root }
        })
        .collect();
    *ROOTS.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = roots;
    Listing { builds, folders, dirs }
}

/// A name PoB's name box would take: not blank, at most 100 characters, none of `\ / : * ? " < > |` or control
/// characters. Windows also refuses names that end in a dot or a space, and "." and ".." are not names.
pub fn check_name(name: &str) -> Result<&str> {
    if name.trim().is_empty() {
        return Err(Error::new("the name is empty"));
    }
    if name.chars().count() > LONGEST_NAME {
        return Err(Error::new(format!("the name is longer than {LONGEST_NAME} characters")));
    }
    if let Some(bad) = name.chars().find(|c| r#"\/:*?"<>|"#.contains(*c) || c.is_control()) {
        return Err(Error::new(format!("a name can't have {bad:?} in it")));
    }
    if name.ends_with('.') || name.ends_with(' ') {
        return Err(Error::new("a name can't end in a dot or a space"));
    }
    Ok(name)
}

/// The builds folder `path` is in, or the error that it is in none. `path` may be the builds folder itself only if
/// `root_too`.
fn root_of(path: &Path, roots: &[PathBuf], root_too: bool) -> Result<PathBuf> {
    if path.components().any(|part| matches!(part, Component::ParentDir | Component::CurDir)) {
        return Err(Error::new(format!("{} isn't a plain path", path.display())));
    }
    for root in roots {
        if path.starts_with(root) && (root_too || path != root.as_path()) {
            return Ok(root.clone());
        }
    }
    Err(Error::new(format!("{} isn't in a builds folder", path.display())))
}

fn is_build(path: &Path) -> bool {
    path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("xml"))
}

/// A build file or a folder of a builds folder.
fn existing(path: &Path, roots: &[PathBuf]) -> Result<()> {
    root_of(path, roots, false)?;
    let meta = fs::metadata(path).map_err(|e| Error::new(format!("can't find {}: {e}", path.display())))?;
    if !meta.is_dir() && !is_build(path) {
        return Err(Error::new(format!("{} is neither a build nor a folder", path.display())));
    }
    Ok(())
}

/// A folder in a builds folder, or the builds folder itself. A builds folder that doesn't exist yet is made on the
/// first save or folder created in it, so a fresh install without PoB's own folder can still save builds.
fn folder(path: &Path, roots: &[PathBuf]) -> Result<()> {
    let root = root_of(path, roots, true)?;
    if !path.is_dir() {
        if path == root.as_path() {
            fs::create_dir_all(path).map_err(|e| Error::new(format!("can't make {}: {e}", path.display())))?;
        } else {
            return Err(Error::new(format!("{} isn't a folder", path.display())));
        }
    }
    Ok(())
}

/// What `name` is called in `parent`: a build "<name>.xml", a folder just its name.
fn named(parent: &Path, name: &str, build: bool) -> PathBuf {
    parent.join(if build { format!("{name}.xml") } else { name.to_string() })
}

fn taken(path: &Path, build: bool) -> Error {
    let what = if build { "build" } else { "folder" };
    let name = if build { path.file_stem() } else { path.file_name() };
    Error::new(format!("there is a {what} named \"{}\" there already", name.and_then(|name| name.to_str()).unwrap_or("?")))
}

fn parent(path: &Path) -> Result<&Path> {
    path.parent().ok_or_else(|| Error::new(format!("{} has no folder", path.display())))
}

/// Makes a folder in a builds folder, or in a folder inside one: PoB's New Folder.
pub fn make_folder(roots: &[PathBuf], parent: &Path, name: &str) -> Result<PathBuf> {
    folder(parent, roots)?;
    let path = named(parent, check_name(name)?, false);
    if path.exists() {
        return Err(taken(&path, false));
    }
    fs::create_dir(&path).map_err(|e| Error::new(format!("can't make {}: {e}", path.display())))?;
    Ok(path)
}

fn copy_folder(from: &Path, to: &Path) -> Result<()> {
    fs::create_dir(to).map_err(|e| Error::new(format!("can't make {}: {e}", to.display())))?;
    let entries = fs::read_dir(from).map_err(|e| Error::new(format!("can't read {}: {e}", from.display())))?;
    for entry in entries {
        let entry = entry.map_err(|e| Error::new(format!("can't read {}: {e}", from.display())))?;
        let (source, target) = (entry.path(), to.join(entry.file_name()));
        if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            copy_folder(&source, &target)?;
        } else {
            fs::copy(&source, &target).map_err(|e| Error::new(format!("can't copy {} to {}: {e}", source.display(), target.display())))?;
        }
    }
    Ok(())
}

/// Copies a build or a folder (with everything in it) beside itself under another name: PoB's Copy.
pub fn copy(roots: &[PathBuf], path: &Path, name: &str) -> Result<PathBuf> {
    existing(path, roots)?;
    let build = !path.is_dir();
    let target = named(parent(path)?, check_name(name)?, build);
    if target.exists() {
        return Err(taken(&target, build));
    }
    if build {
        fs::copy(path, &target).map_err(|e| Error::new(format!("can't copy {} to {}: {e}", path.display(), target.display())))?;
    } else {
        copy_folder(path, &target)?;
    }
    Ok(target)
}

/// Renames a build or a folder in its place: PoB's Rename. A new name that differs only in case is a rename too.
pub fn rename(roots: &[PathBuf], path: &Path, name: &str) -> Result<PathBuf> {
    existing(path, roots)?;
    let build = !path.is_dir();
    let target = named(parent(path)?, check_name(name)?, build);
    let old = path.file_name().and_then(|old| old.to_str()).unwrap_or("");
    let same_but_case = target.file_name().and_then(|new| new.to_str()).is_some_and(|new| new.to_lowercase() == old.to_lowercase());
    if target.exists() && !same_but_case {
        return Err(taken(&target, build));
    }
    fs::rename(path, &target).map_err(|e| Error::new(format!("can't rename {} to {}: {e}", path.display(), target.display())))?;
    Ok(target)
}

/// Where a build moved into `into` goes: its own name, or "<name>[2].xml", "<name>[3].xml"... while that is taken, as
/// PoB's listMode:GetDestName does.
fn free_build_name(into: &Path, path: &Path) -> PathBuf {
    let stem = path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("Build");
    let mut target = into.join(format!("{stem}.xml"));
    let mut number = 2;
    while target.exists() {
        target = into.join(format!("{stem}[{number}].xml"));
        number += 1;
    }
    target
}

/// Moves a build or a folder into another folder: PoB's drag onto a folder, or cut and paste. A build whose name is
/// taken there gets a number, as in PoB; a folder can't go into itself, nor where one of its name is.
pub fn move_into(roots: &[PathBuf], path: &Path, into: &Path) -> Result<PathBuf> {
    existing(path, roots)?;
    folder(into, roots)?;
    if parent(path)? == into {
        return Ok(path.to_path_buf());
    }
    let target = if path.is_dir() {
        if into.starts_with(path) {
            return Err(Error::new("a folder can't be moved into itself"));
        }
        let target = into.join(path.file_name().ok_or_else(|| Error::new("the folder has no name"))?);
        if target.exists() {
            return Err(taken(&target, false));
        }
        target
    } else {
        free_build_name(into, path)
    };
    fs::rename(path, &target).map_err(|e| Error::new(format!("can't move {} to {}: {e}", path.display(), target.display())))?;
    Ok(target)
}

/// Sends a build or a folder (with everything in it) to the recycle bin, where it can be restored from.
pub fn delete(roots: &[PathBuf], path: &Path) -> Result<()> {
    existing(path, roots)?;
    let path = path.to_path_buf();
    // The recycle bin is reached through COM, which wants a thread of its own
    std::thread::spawn(move || trash::delete(&path).map_err(|e| Error::new(format!("can't send {} to the recycle bin: {e}", path.display()))))
        .join()
        .map_err(|_| Error::new("sending to the recycle bin stopped unexpectedly"))?
}

/// Where a build named `name` is saved in `folder`.
pub fn save_path(roots: &[PathBuf], folder_path: &Path, name: &str, replace: bool) -> Result<PathBuf> {
    folder(folder_path, roots)?;
    let path = named(folder_path, check_name(name)?, true);
    if path.exists() && !replace {
        return Err(taken(&path, true));
    }
    Ok(path)
}

// --- commands ---

fn roots() -> Vec<PathBuf> {
    ROOTS.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).clone()
}

async fn off_thread<T: Send + 'static>(work: impl FnOnce(&[PathBuf]) -> Result<T> + Send + 'static) -> std::result::Result<T, String> {
    let roots = roots();
    tauri::async_runtime::spawn_blocking(move || work(&roots))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
        .map_err(|error| error.to_string())
}

fn text(path: PathBuf) -> String {
    path.to_string_lossy().into_owned()
}

#[tauri::command]
pub async fn make_build_folder(parent: String, name: String) -> std::result::Result<String, String> {
    off_thread(move |roots| make_folder(roots, Path::new(&parent), &name).map(text)).await
}

#[tauri::command]
pub async fn copy_build(path: String, name: String) -> std::result::Result<String, String> {
    off_thread(move |roots| copy(roots, Path::new(&path), &name).map(text)).await
}

#[tauri::command]
pub async fn rename_build(path: String, name: String) -> std::result::Result<String, String> {
    off_thread(move |roots| rename(roots, Path::new(&path), &name).map(text)).await
}

#[tauri::command]
pub async fn move_build(path: String, into: String) -> std::result::Result<String, String> {
    off_thread(move |roots| move_into(roots, Path::new(&path), Path::new(&into)).map(text)).await
}

#[tauri::command]
pub async fn delete_build(path: String) -> std::result::Result<(), String> {
    off_thread(move |roots| delete(roots, Path::new(&path))).await
}

/// Writes the open build, with its edits, as `<name>.xml` in a builds folder; answers with the path written.
/// A build of that name there is replaced only with `replace`.
#[tauri::command]
pub async fn save_build_in(shared: State<'_, Arc<Shared>>, folder: String, name: String, replace: bool) -> std::result::Result<String, String> {
    let shared = shared.inner().clone();
    off_thread(move |roots| {
        let path = save_path(roots, Path::new(&folder), &name, replace)?;
        shared.save_copy(&path)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    const XML: &str = "<?xml version=\"1.0\"?>\n<PathOfBuilding2>\n\t<Build level=\"61\" className=\"Witch\" ascendClassName=\"Infernalist\">\n\t</Build>\n</PathOfBuilding2>\n";

    /// A builds folder of its own in the temporary folder, gone when the test ends.
    struct Folder(PathBuf);

    impl Folder {
        fn new(test: &str) -> Folder {
            let dir = std::env::temp_dir().join(format!("path-of-slop-{test}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(dir.join("Builds")).unwrap();
            Folder(dir)
        }
        fn root(&self) -> PathBuf {
            self.0.join("Builds")
        }
        fn build(&self, relative: &str) -> PathBuf {
            let path = self.root().join(relative);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, XML).unwrap();
            path
        }
        fn names(&self, relative: &str) -> Vec<String> {
            let mut names: Vec<String> = fs::read_dir(self.root().join(relative)).unwrap().map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned()).collect();
            names.sort();
            names
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn names_follow_pobs_name_box() {
        assert!(check_name("My build (v2) [3]").is_ok());
        for bad in ["", "  ", "a/b", "a\\b", "what?", "a:b", "a*", "\"x\"", "<x>", "a|b", "tab\there", "dot.", "space "] {
            assert!(check_name(bad).is_err(), "{bad:?} was taken");
        }
        assert!(check_name(&"x".repeat(100)).is_ok());
        assert!(check_name(&"x".repeat(101)).is_err());
    }

    #[test]
    fn the_listing_has_every_folder_and_where_each_build_is() {
        let folder = Folder::new("listing");
        folder.build("Top.xml");
        folder.build("League/Witch.xml");
        fs::create_dir_all(folder.root().join("League").join("Empty")).unwrap();
        fs::create_dir_all(folder.root().join("Old")).unwrap();
        let mut found = Vec::new();
        collect_dirs(0, &folder.root(), &folder.root(), 0, &mut found);
        let mut folders: Vec<&str> = found.iter().map(|dir| dir.folder.as_str()).collect();
        folders.sort();
        assert_eq!(folders, ["League", "League/Empty", "Old"]);
        assert!(found.iter().all(|dir| dir.root == 0 && Path::new(&dir.path).starts_with(folder.root())));

        let entry = |path: PathBuf, source| BuildEntry { name: "x".into(), path: path.to_string_lossy().into_owned(), folder: String::new(), source, class_name: None, ascendancy: None, level: None, modified: 0 };
        let listed = listing(vec![entry(folder.root().join("League").join("Witch.xml"), "pob"), entry(PathBuf::from("C:/elsewhere/sample.xml"), "sample")], vec![folder.root().to_string_lossy().into_owned()]);
        assert_eq!(listed.builds[0].root, Some(0));
        assert_eq!(listed.builds[1].root, None);
        assert_eq!(listed.dirs.len(), 3);
    }

    #[test]
    fn folders_are_made_copied_renamed_and_moved_as_pob_does() {
        let folder = Folder::new("files");
        let roots = vec![folder.root()];
        let witch = folder.build("Witch.xml");
        folder.build("League/Witch.xml");

        // New Folder, and not twice
        let league2 = make_folder(&roots, &folder.root(), "League 2").unwrap();
        assert!(league2.is_dir());
        assert!(make_folder(&roots, &folder.root(), "League 2").unwrap_err().to_string().contains("already"));
        assert!(make_folder(&roots, &folder.root(), "a/b").is_err());

        // Copy a build, then a folder with what is in it
        let copied = copy(&roots, &witch, "Witch copy").unwrap();
        assert_eq!(copied, folder.root().join("Witch copy.xml"));
        assert_eq!(fs::read_to_string(&copied).unwrap(), XML);
        assert!(copy(&roots, &witch, "Witch copy").unwrap_err().to_string().contains("already"));
        let league = folder.root().join("League");
        copy(&roots, &league, "League copy").unwrap();
        assert_eq!(folder.names("League copy"), ["Witch.xml"]);

        // Rename, also only the case of a name
        let renamed = rename(&roots, &copied, "Second witch").unwrap();
        assert_eq!(renamed, folder.root().join("Second witch.xml"));
        assert!(rename(&roots, &renamed, "Witch").unwrap_err().to_string().contains("already"));
        let cased = rename(&roots, &renamed, "SECOND witch").unwrap();
        assert_eq!(cased.file_name().unwrap(), "SECOND witch.xml");
        rename(&roots, &folder.root().join("League copy"), "Archive").unwrap();

        // Move into a folder: a taken name gets a number, as PoB's GetDestName gives it
        let moved = move_into(&roots, &witch, &league).unwrap();
        assert_eq!(moved, league.join("Witch[2].xml"));
        assert_eq!(folder.names("League"), ["Witch.xml", "Witch[2].xml"]);
        // Moving to where it is changes nothing
        assert_eq!(move_into(&roots, &moved, &league).unwrap(), moved);
        // A folder moves with what is in it, but not into itself
        let archive = folder.root().join("Archive");
        assert!(move_into(&roots, &league, &league).unwrap_err().to_string().contains("into itself"));
        let inner = make_folder(&roots, &league, "Inner").unwrap();
        assert!(move_into(&roots, &league, &inner).unwrap_err().to_string().contains("into itself"));
        let moved_folder = move_into(&roots, &archive, &league2).unwrap();
        assert_eq!(folder.names("League 2/Archive"), ["Witch.xml"]);
        assert!(!archive.exists());
        // Back to the top of the builds folder
        assert_eq!(move_into(&roots, &moved_folder, &folder.root()).unwrap(), archive);
    }

    #[test]
    fn saving_creates_a_missing_builds_folder() {
        let folder = Folder::new("missing-root");
        let root = folder.root();
        fs::remove_dir_all(&root).unwrap();
        let saved = save_path(&[root.clone()], &root, "First build", false).unwrap();
        assert_eq!(saved, root.join("First build.xml"));
        assert!(root.is_dir());
    }

    #[test]
    fn nothing_outside_the_builds_folders_is_touched() {
        let folder = Folder::new("outside");
        let roots = vec![folder.root()];
        let outside = folder.0.join("outside.xml");
        fs::write(&outside, XML).unwrap();
        let build = folder.build("Witch.xml");
        assert!(copy(&roots, &outside, "x").unwrap_err().to_string().contains("isn't in a builds folder"));
        assert!(rename(&roots, &outside, "x").is_err());
        assert!(delete(&roots, &outside).is_err());
        assert!(move_into(&roots, &build, &folder.0).is_err());
        assert!(make_folder(&roots, &folder.0, "x").is_err());
        // Not the builds folder itself, nor a way out of it
        assert!(rename(&roots, &folder.root(), "x").is_err());
        assert!(delete(&roots, &folder.root()).is_err());
        assert!(copy(&roots, &folder.root().join("..").join("outside.xml"), "x").unwrap_err().to_string().contains("plain path"));
        // Not a file that isn't a build
        let notes = folder.root().join("notes.txt");
        fs::write(&notes, "notes").unwrap();
        assert!(rename(&roots, &notes, "x").unwrap_err().to_string().contains("neither"));
        assert!(save_path(&roots, &folder.0, "x", false).is_err());
        // Saving: a new name, or a taken one only when replacing
        assert_eq!(save_path(&roots, &folder.root(), "New build", false).unwrap(), folder.root().join("New build.xml"));
        assert!(save_path(&roots, &folder.root(), "Witch", false).unwrap_err().to_string().contains("already"));
        assert_eq!(save_path(&roots, &folder.root(), "Witch", true).unwrap(), build);
        assert!(outside.exists() && build.exists());
    }

    /// Delete puts the build and the folder in the recycle bin; the test finds them there and empties them out of it.
    #[cfg(windows)]
    #[test]
    fn delete_sends_to_the_recycle_bin() {
        let folder = Folder::new("delete");
        let roots = vec![folder.root()];
        let build = folder.build("Gone.xml");
        let league = folder.build("League/In it.xml");
        delete(&roots, &build).unwrap();
        assert!(!build.exists());
        delete(&roots, league.parent().unwrap()).unwrap();
        assert!(!league.parent().unwrap().exists());
        assert!(delete(&roots, &build).is_err());

        let root = folder.root();
        let names = std::thread::spawn(move || {
            let ours: Vec<trash::TrashItem> = trash::os_limited::list().unwrap().into_iter().filter(|item| item.original_parent.starts_with(&root)).collect();
            let mut names: Vec<String> = ours.iter().map(|item| item.name.to_string_lossy().into_owned()).collect();
            trash::os_limited::purge_all(ours).unwrap();
            names.sort();
            names
        })
        .join()
        .unwrap();
        // Windows on the CI runners deletes them for good instead: there only the deleting above is checked
        if names.is_empty() && std::env::var_os("CI").is_some() {
            return;
        }
        assert_eq!(names, ["Gone.xml", "League"]);
    }
}
