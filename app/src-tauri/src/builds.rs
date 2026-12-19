//! Where builds come from: the folders PoB saves to, a file the user picks, or a build code.

use base64::Engine as _;
use pob_engine::{Error, Result};
use serde::Serialize;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

/// A build's XML is a few hundred KB; a code that unpacks to more than this is not a build.
const MAX_XML_BYTES: u64 = 32 * 1024 * 1024;
/// How deep below a Builds folder to look. PoB lets you sort builds into subfolders.
const MAX_FOLDER_DEPTH: usize = 4;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BuildEntry {
    pub name: String,
    pub path: String,
    /// The subfolder of the Builds folder, "" at its top.
    pub folder: String,
    /// "pob": saved by the installed PoB. "dev": saved by PoB run from this checkout.
    /// "sample": the build that comes with the fork's tests.
    pub source: &'static str,
    pub class_name: Option<String>,
    pub ascendancy: Option<String>,
    pub level: Option<u32>,
    /// Milliseconds since 1970, for sorting.
    pub modified: u64,
}

/// The value of `name="..."` inside `text`, which is the inside of one XML tag.
fn attribute(text: &str, name: &str) -> Option<String> {
    let mut rest = text;
    loop {
        let at = rest.find(name)?;
        let before_ok = rest[..at].chars().next_back().is_none_or(|c| c.is_whitespace());
        let after = &rest[at + name.len()..];
        if before_ok && after.starts_with("=\"") {
            let value = &after[2..];
            return Some(value[..value.find('"')?].to_string());
        }
        rest = after;
    }
}

/// Class, ascendancy and level from the `<Build ...>` tag near the top of a build file.
fn read_header(path: &Path) -> (Option<String>, Option<String>, Option<u32>) {
    let mut head = vec![0u8; 4096];
    let read = fs::File::open(path).and_then(|mut file| file.read(&mut head)).unwrap_or(0);
    let head = String::from_utf8_lossy(&head[..read]);
    let Some(start) = head.find("<Build ") else {
        return (None, None, None);
    };
    let tag = &head[start..];
    let tag = &tag[..tag.find('>').unwrap_or(tag.len())];
    let ascendancy = attribute(tag, "ascendClassName").filter(|name| !name.is_empty() && name != "None");
    (attribute(tag, "className"), ascendancy, attribute(tag, "level").and_then(|level| level.parse().ok()))
}

fn collect(root: &Path, dir: &Path, depth: usize, source: &'static str, out: &mut Vec<BuildEntry>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = entry.metadata() else { continue };
        if meta.is_dir() {
            if depth < MAX_FOLDER_DEPTH {
                collect(root, &path, depth + 1, source, out);
            }
            continue;
        }
        if !path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("xml")) {
            continue;
        }
        let Some(name) = path.file_stem().and_then(|stem| stem.to_str()) else { continue };
        let folder = dir.strip_prefix(root).ok().and_then(Path::to_str).unwrap_or("").replace('\\', "/");
        let (class_name, ascendancy, level) = read_header(&path);
        let modified = meta.modified().ok().and_then(|time| time.duration_since(UNIX_EPOCH).ok()).map_or(0, |age| age.as_millis() as u64);
        out.push(BuildEntry { name: name.to_string(), path: path.to_string_lossy().into_owned(), folder, source, class_name, ascendancy, level, modified });
    }
}

/// The folder a PoB installation saves builds to: `buildPath` from its Settings.xml when the
/// user changed it, else `Builds` next to the settings.
fn build_folder(user_dir: &Path) -> PathBuf {
    let custom = fs::read_to_string(user_dir.join("Settings.xml")).ok().and_then(|settings| attribute(&settings, "buildPath")).filter(|path| !path.is_empty());
    match custom {
        Some(path) => PathBuf::from(path),
        None => user_dir.join("Builds"),
    }
}

/// Every build this PC has, newest first, and the folders that were searched.
/// `documents` is the user's Documents folder, where an installed PoB keeps its data;
/// PoB run from the checkout keeps its data in `src/`.
pub fn list(pob_root: Option<&Path>, documents: Option<&Path>) -> (Vec<BuildEntry>, Vec<String>) {
    let mut builds = Vec::new();
    let mut folders = Vec::new();
    if let Some(documents) = documents {
        let folder = build_folder(&documents.join("Path of Building (PoE2)"));
        collect(&folder, &folder, 0, "pob", &mut builds);
        folders.push(folder.to_string_lossy().into_owned());
    }
    if let Some(root) = pob_root {
        let folder = build_folder(&root.join("src"));
        if !folders.contains(&folder.to_string_lossy().into_owned()) {
            collect(&folder, &folder, 0, "dev", &mut builds);
            folders.push(folder.to_string_lossy().into_owned());
        }
    }
    builds.sort_by(|a, b| b.modified.cmp(&a.modified).then_with(|| a.name.cmp(&b.name)));
    if let Some(root) = pob_root {
        let sample = root.join("spec").join("System").join("fixtures").join("Engine").join("witch61.xml");
        if sample.is_file() {
            let (class_name, ascendancy, level) = read_header(&sample);
            builds.push(BuildEntry { name: "Sample build".to_string(), path: sample.to_string_lossy().into_owned(), folder: String::new(), source: "sample", class_name, ascendancy, level, modified: 0 });
        }
    }
    (builds, folders)
}

/// Writes a build file, replacing one that is there. `.xml` is added when the name has no
/// such ending. The file appears whole or not at all: it is written beside its place first.
pub fn write_file(path: &Path, xml: &str) -> Result<PathBuf> {
    let path = if path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("xml")) { path.to_path_buf() } else { PathBuf::from(format!("{}.xml", path.display())) };
    let fail = |what: &str, e: std::io::Error| Error::new(format!("can't {what} {}: {e}", path.display()));
    let partial = PathBuf::from(format!("{}.part", path.display()));
    fs::write(&partial, xml).map_err(|e| fail("write", e))?;
    fs::rename(&partial, &path).map_err(|e| {
        let _ = fs::remove_file(&partial);
        fail("save", e)
    })?;
    Ok(path)
}

fn looks_like_build(xml: &str) -> bool {
    xml.contains("<PathOfBuilding")
}

/// Reads the text of a file that is small enough to be a build.
pub fn read_text(path: &Path) -> Result<String> {
    let size = fs::metadata(path).map_err(|e| Error::new(format!("can't read {}: {e}", path.display())))?.len();
    if size > MAX_XML_BYTES {
        return Err(Error::new(format!("{} is too large to be a build", path.display())));
    }
    fs::read_to_string(path).map_err(|e| Error::new(format!("can't read {}: {e}", path.display())))
}

/// Reads a build file.
pub fn read_file(path: &Path) -> Result<(String, String)> {
    let size = fs::metadata(path).map_err(|e| Error::new(format!("can't read {}: {e}", path.display())))?.len();
    if size > MAX_XML_BYTES {
        return Err(Error::new(format!("{} is too large to be a build", path.display())));
    }
    let xml = fs::read_to_string(path).map_err(|e| Error::new(format!("can't read {}: {e}", path.display())))?;
    if !looks_like_build(&xml) {
        return Err(Error::new(format!("{} isn't a Path of Building build", path.display())));
    }
    let name = path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("Build").to_string();
    Ok((name, xml))
}

/// Turns what the user pasted into a build's XML: a PoB build code (the XML, compressed and
/// written as URL-safe base64), or the XML itself.
pub fn decode_code(pasted: &str) -> Result<String> {
    let text = pasted.trim();
    if text.is_empty() {
        return Err(Error::new("nothing was pasted"));
    }
    if text.starts_with('<') {
        return if looks_like_build(text) { Ok(text.to_string()) } else { Err(Error::new("that XML isn't a Path of Building build")) };
    }
    if text.starts_with("http://") || text.starts_with("https://") {
        return Err(Error::new("that is a link, not a build code: open it and copy the code it shows"));
    }
    let compact: String = text.chars().filter(|c| !c.is_whitespace()).map(|c| match c {
        '+' => '-',
        '/' => '_',
        other => other,
    }).collect();
    let packed = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(compact.trim_end_matches('='))
        .map_err(|_| Error::new("that isn't a build code: it has characters a code can't have"))?;
    let mut xml = String::new();
    flate2::read::ZlibDecoder::new(packed.as_slice())
        .take(MAX_XML_BYTES)
        .read_to_string(&mut xml)
        .map_err(|_| Error::new("that isn't a build code: it doesn't unpack"))?;
    if !looks_like_build(&xml) {
        return Err(Error::new("the code unpacks, but not to a Path of Building build"));
    }
    Ok(xml)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    const XML: &str = "<?xml version=\"1.0\"?>\n<PathOfBuilding2>\n\t<Build level=\"61\" targetVersion=\"0_1\" className=\"Witch\" ascendClassName=\"Infernalist\" mainSocketGroup=\"1\">\n\t</Build>\n</PathOfBuilding2>\n";

    fn code_for(xml: &str) -> String {
        let mut packer = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
        packer.write_all(xml.as_bytes()).unwrap();
        base64::engine::general_purpose::URL_SAFE.encode(packer.finish().unwrap())
    }

    #[test]
    fn a_build_code_unpacks_to_its_xml() {
        let code = code_for(XML);
        assert_eq!(decode_code(&code).unwrap(), XML);
        // As PoB shows it: no padding needed, line breaks tolerated, and the plain base64 alphabet too
        assert_eq!(decode_code(&format!("  {}\n{}\n", &code[..10], code[10..].trim_end_matches('='))).unwrap(), XML);
        assert_eq!(decode_code(&code.replace('-', "+").replace('_', "/")).unwrap(), XML);
        // Pasted XML is taken as it is, without the blank space around it
        assert_eq!(decode_code(&format!("
  {XML}")).unwrap(), XML.trim());
    }

    #[test]
    fn what_is_not_a_build_is_refused_with_a_reason() {
        assert!(decode_code("   ").unwrap_err().to_string().contains("nothing"));
        assert!(decode_code("https://pobb.in/abc").unwrap_err().to_string().contains("link"));
        assert!(decode_code("not a code!").unwrap_err().to_string().contains("characters"));
        assert!(decode_code("AAAA").unwrap_err().to_string().contains("unpack"));
        assert!(decode_code(&code_for("<html></html>")).unwrap_err().to_string().contains("not to a Path of Building build"));
        assert!(decode_code("<html></html>").unwrap_err().to_string().contains("isn't a Path of Building build"));
    }

    #[test]
    fn the_header_gives_class_ascendancy_and_level() {
        let dir = std::env::temp_dir().join(format!("path-of-slop-test-{}", std::process::id()));
        fs::create_dir_all(dir.join("Builds").join("League")).unwrap();
        fs::write(dir.join("Builds").join("League").join("My witch.xml"), XML).unwrap();
        fs::write(dir.join("Builds").join("notes.txt"), "not a build").unwrap();
        let mut found = Vec::new();
        let root = dir.join("Builds");
        collect(&root, &root, 0, "pob", &mut found);
        fs::remove_dir_all(&dir).unwrap();

        assert_eq!(found.len(), 1);
        assert_eq!(found[0].name, "My witch");
        assert_eq!(found[0].folder, "League");
        assert_eq!(found[0].class_name.as_deref(), Some("Witch"));
        assert_eq!(found[0].ascendancy.as_deref(), Some("Infernalist"));
        assert_eq!(found[0].level, Some(61));
    }

    #[test]
    fn a_saved_build_is_a_whole_xml_file() {
        let dir = std::env::temp_dir().join(format!("path-of-slop-save-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let saved = write_file(&dir.join("My plan"), XML).unwrap();
        assert_eq!(saved, dir.join("My plan.xml"));
        assert_eq!(read_file(&saved).unwrap(), ("My plan".to_string(), XML.to_string()));
        // Saving again replaces the file and leaves nothing else behind
        assert_eq!(write_file(&dir.join("My plan.xml"), XML).unwrap(), dir.join("My plan.xml"));
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);
        // A name that ends in .xml in any case keeps it (on Linux "My plan.XML" is then a second file)
        assert_eq!(write_file(&dir.join("Other.XML"), XML).unwrap(), dir.join("Other.XML"));
        assert!(write_file(&dir.join("no such folder").join("x.xml"), XML).unwrap_err().to_string().contains("can't write"));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn attributes_are_matched_by_whole_name() {
        assert_eq!(attribute("<Build ascendClassName=\"A\" className=\"B\"", "className").as_deref(), Some("B"));
        assert_eq!(attribute("<Mode buildPath=\"D:/Builds/\"", "buildPath").as_deref(), Some("D:/Builds/"));
        assert_eq!(attribute("<Build level=\"3\"", "className"), None);
    }
}
