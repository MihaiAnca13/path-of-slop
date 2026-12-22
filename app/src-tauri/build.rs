use std::path::PathBuf;
use std::process::Command;

fn git_revision() -> String {
    let manifest = std::env::var("CARGO_MANIFEST_DIR").unwrap_or_else(|_| ".".to_string());
    let manifest_dir = PathBuf::from(&manifest);
    if let Some(repo) = manifest_dir.ancestors().find(|dir| dir.join(".git").exists()) {
        println!("cargo:rerun-if-changed={}", repo.join(".git").join("HEAD").display());
    }
    let output = Command::new("git").args(["rev-parse", "--short=12", "HEAD"]).current_dir(&manifest_dir).output();
    match output {
        Ok(output) if output.status.success() => {
            let revision = String::from_utf8_lossy(&output.stdout).trim().to_string();
            if revision.is_empty() { "unknown".to_string() } else { revision }
        }
        _ => "unknown".to_string(),
    }
}

fn main() {
    let revision = git_revision();
    println!("cargo:rustc-env=PATH_OF_SLOP_GIT_REVISION={revision}");
    tauri_build::build()
}
