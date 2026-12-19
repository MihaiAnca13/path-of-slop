//! The passive tree's artwork, as PoB ships it in `src/TreeData/<version>/`, and the other pictures and the fonts
//! PoB's own window draws with, for "PoB UI".
//!
//! The textures are DDS files compressed with zstd. They go to the window decompressed and
//! otherwise untouched: the graphics card takes their block compression (BC1, BC7) as it is,
//! so nothing is decoded to pixels here. PNG and WebP files (the 1.0 tree has only those) go as
//! they are.

use std::fs::File;
use std::io::{self, BufReader, Read};
use std::path::Path;

use ruzstd::decoding::StreamingDecoder;

/// A decompressed texture of the tree is about 100 MB at most.
const LARGEST: u64 = 512 * 1024 * 1024;

fn plain_name(text: &str) -> bool {
    !text.is_empty() && !text.starts_with('.') && text.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
}

/// The bytes of one art file: `version` is a folder of TreeData ("0_5"), `file` a file in it.
pub fn read(pob_root: &Path, version: &str, file: &str) -> io::Result<Vec<u8>> {
    if !plain_name(version) || !plain_name(file) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("'{version}/{file}' is not a tree art file")));
    }
    let path = pob_root.join("src").join("TreeData").join(version).join(file);
    let source = File::open(&path).map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", path.display())))?;
    let mut bytes = Vec::new();
    if file.ends_with(".zst") {
        let decoder = StreamingDecoder::new(BufReader::new(source)).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("{}: {e}", path.display())))?;
        decoder.take(LARGEST).read_to_end(&mut bytes)?;
    } else {
        source.take(LARGEST).read_to_end(&mut bytes)?;
    }
    Ok(bytes)
}

/// The picture extensions PoB's window loads, and the font files' (`.tgf` metrics, `.tga` glyphs).
const PICTURES: [&str; 5] = [".png", ".webp", ".jpg", ".jpeg", ".dds.zst"];
const FONT_FILES: [&str; 2] = [".tgf", ".tga"];

/// A file PoB's window draws with, by the name PoB loads it under: a picture in `src/` ("Assets/ring.png",
/// "TreeData/0_5/skills_64_64_BC1.dds.zst", the textures decompressed as for the tree), or a font file
/// ("Fonts/Liberation Sans.14.tga") from `runtime/SimpleGraphic/Fonts`. Nothing else is served.
pub fn read_pob_file(pob_root: &Path, name: &str) -> io::Result<Vec<u8>> {
    let refuse = || io::Error::new(io::ErrorKind::InvalidInput, format!("'{name}' is not a picture or font of PoB's"));
    let parts: Vec<&str> = name.split('/').collect();
    // Font files have spaces in their names ("Liberation Sans Bold.16.tga")
    let plain = |part: &&str| plain_name(&part.replace(' ', "_"));
    if !parts.iter().all(plain) {
        return Err(refuse());
    }
    let lower = name.to_ascii_lowercase();
    if let ["Fonts", file] = parts.as_slice() {
        if !FONT_FILES.iter().any(|ext| lower.ends_with(ext)) {
            return Err(refuse());
        }
        let path = pob_root.join("runtime").join("SimpleGraphic").join("Fonts").join(file);
        let source = File::open(&path).map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", path.display())))?;
        let mut bytes = Vec::new();
        source.take(LARGEST).read_to_end(&mut bytes)?;
        return Ok(bytes);
    }
    if !PICTURES.iter().any(|ext| lower.ends_with(ext)) {
        return Err(refuse());
    }
    if let ["TreeData", version, file] = parts.as_slice() {
        return read(pob_root, version, file);
    }
    let path = parts.iter().fold(pob_root.join("src"), |path, part| path.join(part));
    let source = File::open(&path).map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", path.display())))?;
    let mut bytes = Vec::new();
    source.take(LARGEST).read_to_end(&mut bytes)?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refuses_paths() {
        let root = Path::new(".");
        for (version, file) in [("..", "x.png"), ("0_5", "../tree.lua"), ("0_5", "a/b.png"), ("0_5", ""), ("0_5", ".hidden"), ("C:", "x")] {
            let error = read(root, version, file).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidInput, "{version}/{file}");
        }
    }

    #[test]
    fn serves_only_pictures_and_fonts() {
        let root = Path::new(".");
        for name in ["../Cargo.toml", "Assets/../../x.png", "Launch.lua", "Data/Global.lua", "Fonts/../x.tga", "Fonts/x.lua", "/Assets/x.png", "Assets//x.png", "C:/x.png", ".hidden/x.png"] {
            let error = read_pob_file(root, name).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidInput, "{name}");
        }
    }

    #[test]
    fn serves_pob_pictures_and_fonts() {
        // PoB's own files, when this runs inside the repository
        let Ok(root) = pob_engine::find_pob_root(None) else { return };
        let Ok(png) = read_pob_file(&root, "Assets/ring.png") else { return };
        assert_eq!(&png[1..4], b"PNG");
        let metrics = read_pob_file(&root, "Fonts/Liberation Sans.tgf").unwrap();
        assert!(metrics.starts_with(b"HEIGHT 10;"));
        let glyphs = read_pob_file(&root, "Fonts/Liberation Sans.14.tga").unwrap();
        assert_eq!(glyphs[2], 10, "RLE true-colour TGA");
    }

    #[test]
    fn decompresses_a_texture() {
        // PoB's own tree art, when this runs inside the repository
        let Ok(root) = pob_engine::find_pob_root(None) else { return };
        let Ok(bytes) = read(&root, "0_5", "skills_64_64_BC1.dds.zst") else { return };
        assert_eq!(&bytes[..4], b"DDS ");
        assert_eq!(&bytes[84..88], b"DX10");
    }
}
