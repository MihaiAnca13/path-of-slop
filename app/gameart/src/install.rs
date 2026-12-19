//! Finding the player's Path of Exile 2: the folder named by `POE2_PATH`, else Steam's, else what Windows knows
//! (on a Mac: the standalone client's folder).

use crate::keyvalues;
use crate::{Error, Result};
use std::path::{Path, PathBuf};

/// Path of Exile 2's app id on Steam.
const STEAM_APP: &str = "2694490";
/// Steam's files are a few KB; anything far larger isn't one.
const LARGEST_STEAM_FILE: u64 = 4 * 1024 * 1024;

/// The game's folder, and how it was found.
#[derive(Debug, Clone, PartialEq)]
pub struct Install {
    pub dir: PathBuf,
    pub found_by: &'static str,
}

/// The file every readable install has: the index of the game's bundles.
pub fn index_file(dir: &Path) -> PathBuf {
    dir.join("Bundles2").join("_.index.bin")
}

/// Whether a folder holds the game in the form this crate reads: a `Bundles2` folder with its index. The
/// standalone client keeps the same bundles inside one `Content.ggpk` file instead, which isn't read.
pub fn holds_bundles(dir: &Path) -> bool {
    index_file(dir).is_file()
}

/// Finds the install, or says in a sentence for the player what to do.
pub fn find_install() -> Result<Install> {
    if let Some(dir) = std::env::var_os("POE2_PATH").filter(|dir| !dir.is_empty()).map(PathBuf::from) {
        if holds_bundles(&dir) {
            return Ok(Install { dir, found_by: "POE2_PATH" });
        }
        return Err(Error::new(format!("POE2_PATH is set to {}, but that folder has no Bundles2 folder with an _.index.bin in it; set it to the folder Path of Exile 2 is installed in", dir.display())));
    }
    let mut seen = Vec::new();
    for (dirs, found_by) in [(steam_installs(), "Steam"), client_installs()] {
        for dir in dirs {
            if holds_bundles(&dir) {
                return Ok(Install { dir, found_by });
            }
            seen.push(dir);
        }
    }
    if let Some(dir) = seen.iter().find(|dir| dir.join("Content.ggpk").is_file()) {
        return Err(Error::new(format!(
            "Path of Exile 2 in {} keeps its files in Content.ggpk, which can't be read yet (the Steam version can); set POE2_PATH to a Steam install's folder to use that one",
            dir.display()
        )));
    }
    Err(Error::new("Path of Exile 2 wasn't found; set POE2_PATH to its folder"))
}

fn read_small(path: &Path) -> Option<String> {
    let len = std::fs::metadata(path).ok()?.len();
    if len > LARGEST_STEAM_FILE {
        return None;
    }
    std::fs::read_to_string(path).ok()
}

/// The library folders in Steam's `libraryfolders.vdf`.
fn libraries(vdf: &str) -> Vec<PathBuf> {
    let Ok(root) = keyvalues::parse(vdf) else { return Vec::new() };
    let Some(folders) = root.get("libraryfolders") else { return Vec::new() };
    folders
        .pairs()
        .iter()
        // Each library is numbered: a block with its "path" today, the path alone in old files
        .filter(|(key, _)| key.bytes().all(|byte| byte.is_ascii_digit()))
        .filter_map(|(_, value)| value.text().or_else(|| value.get("path").and_then(keyvalues::Value::text)))
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .collect()
}

/// The folder an app's manifest says it is installed in, under `steamapps/common`: a plain folder name.
fn install_folder(acf: &str) -> Option<String> {
    let root = keyvalues::parse(acf).ok()?;
    let folder = root.get("AppState")?.get("installdir")?.text()?;
    let plain = !folder.is_empty() && folder != "." && folder != ".." && !folder.contains(['/', '\\', ':']);
    plain.then(|| folder.to_string())
}

/// Where Steam itself is: what it wrote in the registry, else its usual places.
fn steam_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    #[cfg(windows)]
    {
        use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
        for (root, key, name) in [(HKEY_CURRENT_USER, "Software\\Valve\\Steam", "SteamPath"), (HKEY_LOCAL_MACHINE, "SOFTWARE\\WOW6432Node\\Valve\\Steam", "InstallPath"), (HKEY_LOCAL_MACHINE, "SOFTWARE\\Valve\\Steam", "InstallPath")] {
            // Steam writes its own path with forward slashes
            if let Some(path) = registry::text(root, key, name) {
                roots.push(PathBuf::from(path.replace('/', "\\")));
            }
        }
        roots.push(PathBuf::from("C:\\Program Files (x86)\\Steam"));
    }
    #[cfg(not(windows))]
    if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
        for place in [".steam/steam", ".local/share/Steam", ".var/app/com.valvesoftware.Steam/.local/share/Steam", "Library/Application Support/Steam"] {
            roots.push(home.join(place));
        }
    }
    roots
}

/// Folders where Steam may have put the game, most likely first.
fn steam_installs() -> Vec<PathBuf> {
    let mut libraries_seen = Vec::new();
    for root in steam_roots() {
        libraries_seen.push(root.clone());
        if let Some(vdf) = read_small(&root.join("steamapps").join("libraryfolders.vdf")) {
            libraries_seen.extend(libraries(&vdf));
        }
    }
    let mut installs = Vec::new();
    for library in libraries_seen {
        let apps = library.join("steamapps");
        if let Some(folder) = read_small(&apps.join(format!("appmanifest_{STEAM_APP}.acf"))).as_deref().and_then(install_folder) {
            installs.push(apps.join("common").join(folder));
        }
        installs.push(apps.join("common").join("Path of Exile 2"));
    }
    dedupe(installs)
}

/// The game's folder outside Steam, and how it was found. Windows: what its list of installed programs and the
/// standalone client's own key say. Mac: the folder the standalone client downloads the game to, by analogy with
/// Path of Exile 1's Mac client (`~/Library/Application Support/Path of Exile`); not checked on a Mac yet.
fn client_installs() -> (Vec<PathBuf>, &'static str) {
    #[cfg(windows)]
    {
        let mut installs = registry::uninstall_locations();
        if let Some(path) = registry::text(winreg::enums::HKEY_CURRENT_USER, "Software\\GrindingGearGames\\Path of Exile 2", "InstallLocation") {
            installs.push(PathBuf::from(path));
        }
        (dedupe(installs), "Windows' list of installed programs")
    }
    #[cfg(target_os = "macos")]
    {
        let installs = std::env::var_os("HOME").map(|home| PathBuf::from(home).join("Library/Application Support/Path of Exile 2"));
        (installs.into_iter().collect(), "the Mac client's folder")
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    (Vec::new(), "")
}

fn dedupe(paths: Vec<PathBuf>) -> Vec<PathBuf> {
    let mut kept: Vec<PathBuf> = Vec::new();
    for path in paths {
        let text = path.to_string_lossy().replace('/', "\\").trim_end_matches('\\').to_lowercase();
        if !kept.iter().any(|other| other.to_string_lossy().replace('/', "\\").trim_end_matches('\\').to_lowercase() == text) {
            kept.push(path);
        }
    }
    kept
}

#[cfg(windows)]
mod registry {
    use std::path::PathBuf;
    use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ};
    use winreg::{RegKey, HKEY};

    pub(super) fn text(root: HKEY, key: &str, name: &str) -> Option<String> {
        let value: String = RegKey::predef(root).open_subkey_with_flags(key, KEY_READ).ok()?.get_value(name).ok()?;
        let value = value.trim_end_matches('\0').trim().to_string();
        (!value.is_empty()).then_some(value)
    }

    /// Install folders of the programs called "Path of Exile 2", Steam's entry for the game among them.
    pub(super) fn uninstall_locations() -> Vec<PathBuf> {
        let mut found = Vec::new();
        for (root, list) in [(HKEY_LOCAL_MACHINE, "SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall"), (HKEY_LOCAL_MACHINE, "SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall"), (HKEY_CURRENT_USER, "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall")] {
            let Ok(programs) = RegKey::predef(root).open_subkey_with_flags(list, KEY_READ) else { continue };
            for name in programs.enum_keys().take(10_000).flatten() {
                let Ok(program) = programs.open_subkey_with_flags(&name, KEY_READ) else { continue };
                let display: String = program.get_value("DisplayName").unwrap_or_default();
                if name == format!("Steam App {}", super::STEAM_APP) || display.trim() == "Path of Exile 2" {
                    let location: String = program.get_value("InstallLocation").unwrap_or_default();
                    let location = location.trim_end_matches('\0').trim().trim_matches('"').to_string();
                    if !location.is_empty() {
                        found.push(PathBuf::from(location));
                    }
                }
            }
        }
        found
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn library_folders_new_and_old() {
        let vdf = "\"libraryfolders\"\n{\n\t\"0\"\n\t{\n\t\t\"path\"\t\t\"C:\\\\Program Files (x86)\\\\Steam\"\n\t\t\"apps\" { \"2694490\" \"1\" }\n\t}\n\t\"1\"\n\t{\n\t\t\"path\"\t\t\"E:\\\\SteamLibrary\"\n\t}\n\t\"contentstatsid\" \"123\"\n}";
        assert_eq!(libraries(vdf), vec![PathBuf::from("C:\\Program Files (x86)\\Steam"), PathBuf::from("E:\\SteamLibrary")]);
        let old = "\"LibraryFolders\"\n{\n\t\"TimeNextStatsReport\"\t\t\"1600000000\"\n\t\"ContentStatsID\"\t\t\"-1\"\n\t\"1\"\t\t\"D:\\\\Games\\\\Steam\"\n}";
        assert_eq!(libraries(old), vec![PathBuf::from("D:\\Games\\Steam")]);
        assert!(libraries("not a vdf {").is_empty());
        assert!(libraries("\"other\" { \"0\" \"x\" }").is_empty());
    }

    #[test]
    fn manifest_install_folder() {
        assert_eq!(install_folder("\"AppState\"\n{\n\t\"appid\"\t\t\"2694490\"\n\t\"installdir\"\t\t\"Path of Exile 2\"\n}").as_deref(), Some("Path of Exile 2"));
        // Only a plain folder name counts
        for folder in ["..", "", "C:\\Windows", "a/b", "."] {
            assert_eq!(install_folder(&format!("\"AppState\" {{ \"installdir\" \"{}\" }}", folder.replace('\\', "\\\\"))), None, "{folder}");
        }
        assert_eq!(install_folder("\"AppState\" {"), None);
    }

    #[test]
    fn dedupes_spellings_of_one_folder() {
        let kept = dedupe(vec![PathBuf::from("c:/program files (x86)/steam"), PathBuf::from("C:\\Program Files (x86)\\Steam\\"), PathBuf::from("D:\\Steam")]);
        assert_eq!(kept.len(), 2);
    }

    #[test]
    fn finds_this_pcs_install() {
        // Only where the game is installed: then it must be found
        let Ok(install) = find_install() else { return };
        assert!(holds_bundles(&install.dir));
    }
}
