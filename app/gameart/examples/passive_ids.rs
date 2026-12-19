//! Makes a Lua table of the game's id of every passive on a PoB tree, by node id (issue #68).
//!
//! Until PoB 0.26.0, PoB's 1.0 tree (`src/TreeData/1_0/tree.lua`) gave every node its name where the game's id
//! should be, and a fix of the fork's (`src/Ext/Fixes/PassiveIds.lua`, taken out since) put the ids on from this
//! tool's table, `PassiveIds_1_0.lua`. The tool is kept for a tree that comes without ids. It reads the ids from the
//! game's own `PassiveSkills` table, in this PC's install, for the nodes of the tree file given. From `app/`:
//!
//!   cargo run --release -p pob-gameart --example passive_ids -- ../src/TreeData/1_0/tree.lua ../src/Ext/Fixes/PassiveIds_1_0.lua --game "1.0.0, Steam build 27312575"
//!
//! `--game` is the game's version as the file's header should name it. Takes [--cache <folder>] like `art`.
//!
//! The columns read, from `passiveskills` in upstream's `src/Export/spec.lua`: `Id` (a string, bytes 0 to 8 of a
//! row) and `PassiveSkillNodeId` (the node id, a 16-bit number at byte 48, after Icon, Stats and Stat1 to Stat4),
//! then `Name` (a string, at byte 50), which is only read to check the layout: if the game's names stop matching
//! the tree's, the layout has changed and nothing is written.

use pob_gameart::{find_install, Library};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::process::ExitCode;

const ID: usize = 0;
const NODE_ID: usize = 48;
const NAME: usize = 50;
/// The share of the tree's names that must match the game's for the layout to be taken as right.
const NAMES_MATCHING: f64 = 0.95;

struct Table<'a> {
    bytes: &'a [u8],
    rows: usize,
    width: usize,
    /// Where the variable data (strings, lists) starts: at its eight 0xBB bytes.
    data: usize,
}

impl<'a> Table<'a> {
    fn new(bytes: &'a [u8]) -> Result<Table<'a>, String> {
        let rows = bytes.get(..4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize).ok_or("the table is empty")?;
        let data = bytes.windows(8).skip(4).position(|w| w == [0xBB; 8]).map(|at| at + 4).ok_or("the table has no variable data")?;
        if rows == 0 || (data - 4) % rows != 0 {
            return Err(format!("{} bytes of rows don't divide into {rows} rows", data - 4));
        }
        let width = (data - 4) / rows;
        if width < NAME + 8 {
            return Err(format!("rows of {width} bytes are too short for the columns read"));
        }
        Ok(Table { bytes, rows, width, data })
    }

    fn at<const N: usize>(&self, row: usize, column: usize) -> [u8; N] {
        let start = 4 + row * self.width + column;
        self.bytes[start..start + N].try_into().unwrap()
    }

    fn u16(&self, row: usize, column: usize) -> u16 {
        u16::from_le_bytes(self.at(row, column))
    }

    /// A string column: an offset into the variable data, where the string is UTF-16 up to a code unit of zero.
    fn string(&self, row: usize, column: usize) -> Result<String, String> {
        let offset = u64::from_le_bytes(self.at(row, column));
        let start = usize::try_from(offset).ok().and_then(|offset| self.data.checked_add(offset)).filter(|start| *start < self.bytes.len());
        let start = start.ok_or_else(|| format!("row {row}: a string past the end of the table"))?;
        let units: Vec<u16> = self.bytes[start..].chunks_exact(2).map(|pair| u16::from_le_bytes([pair[0], pair[1]])).take_while(|unit| *unit != 0).collect();
        String::from_utf16(&units).map_err(|_| format!("row {row}: a string that isn't UTF-16"))
    }
}

/// The game's names carry markup: "[SinisterJewelSockets|Sinister] [Jewel] Socket" is shown as "Sinister Jewel Socket".
fn shown(name: &str) -> String {
    let mut out = String::new();
    let mut rest = name;
    while let Some(open) = rest.find('[') {
        out.push_str(&rest[..open]);
        let Some(close) = rest[open..].find(']') else { break };
        let inside = &rest[open + 1..open + close];
        out.push_str(inside.rsplit('|').next().unwrap_or(inside));
        rest = &rest[open + close + 1..];
    }
    out.push_str(rest);
    out
}

/// The nodes of a PoB tree file, by node id, with their names. Reads the layout PoB writes its tree files in: each
/// node a table `\t\t[<id>]={` in `\tnodes={`, with `\t\t\tname="..."` in it.
fn tree_nodes(text: &str) -> Result<BTreeMap<u16, String>, String> {
    let mut nodes = BTreeMap::new();
    let mut inside = false;
    let mut node: Option<u16> = None;
    for line in text.lines() {
        if !inside {
            inside = line == "\tnodes={";
            continue;
        }
        if line.starts_with("\t}") {
            break;
        }
        if let Some(id) = line.strip_prefix("\t\t[").and_then(|rest| rest.strip_suffix("]={")) {
            let id = id.parse::<u16>().map_err(|_| format!("a node id that isn't a 16-bit number: {id}"))?;
            nodes.insert(id, String::new());
            node = Some(id);
        } else if let (Some(id), Some(name)) = (node, line.strip_prefix("\t\t\tname=\"")) {
            let name = name.strip_suffix(',').unwrap_or(name);
            let name = name.strip_suffix('"').ok_or_else(|| format!("node {id}: a name that doesn't end on its line"))?;
            nodes.insert(id, name.replace("\\\"", "\"").replace("\\\\", "\\"));
        }
    }
    if nodes.is_empty() {
        return Err("the tree file has no nodes in the layout PoB writes".into());
    }
    Ok(nodes)
}

fn lua_string(text: &str) -> String {
    format!("\"{}\"", text.replace('\\', "\\\\").replace('"', "\\\""))
}

fn run(args: &[String]) -> Result<(), String> {
    let mut words: Vec<&str> = Vec::new();
    let mut cache = std::env::temp_dir().join("pob-gameart-example");
    let mut game = None;
    let mut rest = args.iter();
    while let Some(arg) = rest.next() {
        match arg.as_str() {
            "--cache" => cache = PathBuf::from(rest.next().ok_or("--cache needs a folder")?),
            "--game" => game = Some(rest.next().ok_or("--game needs the game's version")?.as_str()),
            word => words.push(word),
        }
    }
    let ([tree_path, out], Some(game)) = (words.as_slice(), game) else {
        return Err("usage: passive_ids <tree.lua> <out.lua> --game <the game's version> [--cache <folder>]".into());
    };

    let tree = tree_nodes(&std::fs::read_to_string(tree_path).map_err(|e| format!("{tree_path}: {e}"))?)?;
    let install = find_install().map_err(|e| e.to_string())?;
    println!("install: {} (found by {})", install.dir.display(), install.found_by);
    let library = Library::open(&install.dir, &cache).map_err(|e| e.to_string())?;
    let tables = library.extract_tables(&["passiveskills"]).map_err(|e| e.to_string())?;
    if !tables.missing.is_empty() {
        return Err("the game has no passiveskills table".into());
    }
    let file = tables.dir.join("passiveskills.datc64");
    let bytes = std::fs::read(&file).map_err(|e| format!("{}: {e}", file.display()))?;
    let table = Table::new(&bytes)?;

    let mut game_rows: BTreeMap<u16, (String, String)> = BTreeMap::new();
    for row in 0..table.rows {
        let node = table.u16(row, NODE_ID);
        let id = table.string(row, ID)?;
        if id.is_empty() {
            return Err(format!("row {row} has no id"));
        }
        if game_rows.insert(node, (id, table.string(row, NAME)?)).is_some() {
            return Err(format!("node {node} is in the table twice: the layout has changed (see passiveskills in src/Export/spec.lua)"));
        }
    }

    let mut ids = BTreeMap::new();
    let mut missing = Vec::new();
    let mut names_differ = Vec::new();
    for (node, name) in &tree {
        match game_rows.get(node) {
            Some((id, game_name)) => {
                if shown(game_name) != *name {
                    names_differ.push(format!("{node}: tree \"{name}\", game \"{game_name}\""));
                }
                ids.insert(*node, id.as_str());
            }
            None => missing.push(*node),
        }
    }
    let matching = (ids.len() - names_differ.len()) as f64 / tree.len() as f64;
    println!(
        "{} rows in the game's table; {} nodes in the tree: {} found, {} not in the game; {} names differ",
        table.rows,
        tree.len(),
        ids.len(),
        missing.len(),
        names_differ.len()
    );
    for line in names_differ.iter().take(12) {
        println!("  name differs: {line}");
    }
    for node in missing.iter().take(12) {
        println!("  not in the game: {node} \"{}\"", tree[node]);
    }
    if matching < NAMES_MATCHING {
        return Err(format!(
            "only {:.1}% of the tree's names match the game's: the tree is of another version, or the layout of passiveskills has changed (see src/Export/spec.lua); nothing written",
            matching * 100.0
        ));
    }

    // The paths from the repository's root, for the header
    let in_repo = |path: &str| {
        let path = path.replace('\\', "/");
        path.find("src/").map_or(path.clone(), |at| path[at..].to_string())
    };
    let (tree_name, out_name) = (in_repo(tree_path), in_repo(out));
    let mut lua = String::new();
    lua.push_str("-- This file is generated by app/gameart/examples/passive_ids.rs (Path of Slop #68). Don't edit it by hand.\n");
    lua.push_str(&format!("-- The game's passive ids (PassiveSkills.Id) for the nodes of {tree_name}, by node id (PassiveSkillNodeId),\n"));
    lua.push_str(&format!("-- read from the PassiveSkills table of Path of Exile 2 {game}.\n"));
    lua.push_str(&format!("-- {} of the tree's {} nodes are here.\n", ids.len(), tree.len()));
    lua.push_str("-- Made again with, from app/:\n");
    lua.push_str(&format!("--   cargo run --release -p pob-gameart --example passive_ids -- ../{tree_name} ../{out_name} --game \"<the game's version>\"\n"));
    lua.push_str("return {\n");
    for (node, id) in &ids {
        lua.push_str(&format!("\t[{node}]={},\n", lua_string(id)));
    }
    lua.push_str("}\n");
    std::fs::write(out, lua).map_err(|e| format!("{out}: {e}"))?;
    println!("{} ids written to {out}", ids.len());
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("passive_ids: {error}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn markup_is_shown_as_the_game_shows_it() {
        assert_eq!(shown("[SinisterJewelSockets|Sinister] [Jewel] Socket"), "Sinister Jewel Socket");
        assert_eq!(shown("Shock Chance"), "Shock Chance");
    }

    #[test]
    fn nodes_are_read_from_a_tree_file() {
        let text = "return {\n\tnodes={\n\t\t[4]={\n\t\t\tgroup=1,\n\t\t\tname=\"Shock Chance\",\n\t\t\tskill=4\n\t\t},\n\t\t[16]={\n\t\t\tname=\"Say \\\"hi\\\"\"\n\t\t}\n\t},\n\tgroups={\n\t\t[5]={\n\t\t\tname=\"not a node\"\n\t\t}\n\t}\n}\n";
        let nodes = tree_nodes(text).unwrap();
        assert_eq!(nodes.len(), 2);
        assert_eq!(nodes[&4], "Shock Chance");
        assert_eq!(nodes[&16], "Say \"hi\"");
    }

    #[test]
    fn rows_and_strings_are_read() {
        // One row of 58 bytes: Id at 0, the node id at 48, Name at 50. Then the variable data: its 8 marker bytes,
        // "ab" and its end (bytes 8 to 14 of it), "lightning14" (from byte 14).
        let mut row = vec![0u8; 58];
        row[ID..ID + 8].copy_from_slice(&14u64.to_le_bytes());
        row[NODE_ID..NODE_ID + 2].copy_from_slice(&4u16.to_le_bytes());
        row[NAME..NAME + 8].copy_from_slice(&8u64.to_le_bytes());
        let mut bytes = 1u32.to_le_bytes().to_vec();
        bytes.extend(row);
        bytes.extend([0xBB; 8]);
        for text in ["ab", "lightning14"] {
            bytes.extend(text.encode_utf16().flat_map(u16::to_le_bytes));
            bytes.extend([0, 0]);
        }
        let table = Table::new(&bytes).unwrap();
        assert_eq!((table.rows, table.width), (1, 58));
        assert_eq!(table.u16(0, NODE_ID), 4);
        assert_eq!(table.string(0, ID).unwrap(), "lightning14");
        assert_eq!(table.string(0, NAME).unwrap(), "ab");
    }
}
