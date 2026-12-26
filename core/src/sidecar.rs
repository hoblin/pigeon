use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use anyhow::{Context, Result};
use serde::Serialize;
use serde::de::DeserializeOwned;

pub fn load<T: DeserializeOwned + Default>(path: &Path) -> Result<T> {
    match fs::read(path) {
        Ok(text) => {
            serde_json::from_slice(&text).with_context(|| format!("reading {}", path.display()))
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(T::default()),
        Err(error) => Err(error).with_context(|| format!("reading {}", path.display())),
    }
}

pub fn save(path: &Path, value: &impl Serialize) -> Result<()> {
    let written = path.with_extension("json.part");
    fs::create_dir_all(path.parent().unwrap())?;
    fs::write(&written, serde_json::to_vec(value)?)
        .and_then(|()| fs::rename(&written, path))
        .with_context(|| format!("writing {}", path.display()))
}
