use std::path::{Path, PathBuf};
use std::process::Command;

fn emit_git_rerun(manifest_dir: &Path) {
    let Some(repo) = manifest_dir.ancestors().find(|dir| dir.join(".git").exists()) else {
        return;
    };
    let dot_git = repo.join(".git");
    let git_dir = if dot_git.is_dir() {
        dot_git
    } else {
        std::fs::read_to_string(&dot_git)
            .ok()
            .and_then(|text| text.lines().find_map(|line| line.strip_prefix("gitdir:").map(|path| path.trim().to_string())))
            .map(|path| {
                let path = PathBuf::from(path);
                if path.is_absolute() { path } else { repo.join(path) }
            })
            .unwrap_or(dot_git)
    };
    println!("cargo:rerun-if-changed={}", git_dir.join("HEAD").display());
    if let Ok(head) = std::fs::read_to_string(git_dir.join("HEAD")) {
        if let Some(reference) = head.trim().strip_prefix("ref:") {
            println!("cargo:rerun-if-changed={}", git_dir.join(reference.trim()).display());
        }
    }
    println!("cargo:rerun-if-changed={}", git_dir.join("packed-refs").display());
}

fn git_revision(manifest_dir: &Path) -> String {
    let output = Command::new("git")
        .args(["-c", "safe.directory=*", "rev-parse", "--short=12", "HEAD"])
        .current_dir(manifest_dir)
        .output();
    match output {
        Ok(output) if output.status.success() => {
            let revision = String::from_utf8_lossy(&output.stdout).trim().to_string();
            if revision.is_empty() { "unknown".to_string() } else { revision }
        }
        _ => "unknown".to_string(),
    }
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let manifest = std::env::var("CARGO_MANIFEST_DIR").unwrap_or_else(|_| ".".to_string());
    let manifest_dir = PathBuf::from(&manifest);
    emit_git_rerun(&manifest_dir);
    let revision = git_revision(&manifest_dir);
    println!("cargo:rustc-env=PATH_OF_SLOP_GIT_REVISION={revision}");
    tauri_build::build()
}
