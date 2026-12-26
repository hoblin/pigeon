use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::Result;

use crate::sidecar;

pub struct Archive {
    path: PathBuf,
    ids: Mutex<BTreeSet<String>>,
}

impl Archive {
    pub fn open(root: &Path) -> Result<Self> {
        let path = root.join("pigeond-archive.json");
        Ok(Self {
            ids: Mutex::new(sidecar::load(&path)?),
            path,
        })
    }

    pub fn ids(&self) -> BTreeSet<String> {
        self.ids.lock().unwrap().clone()
    }

    pub fn contains(&self, id: &str) -> bool {
        self.ids.lock().unwrap().contains(id)
    }

    pub fn archive(&self, id: &str) -> Result<()> {
        self.change(|ids| ids.insert(id.into()))
    }

    pub fn restore(&self, id: &str) -> Result<()> {
        self.change(|ids| ids.remove(id))
    }

    fn change(&self, change: impl FnOnce(&mut BTreeSet<String>) -> bool) -> Result<()> {
        let mut ids = self.ids.lock().unwrap();
        if change(&mut ids) {
            sidecar::save(&self.path, &*ids)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::*;

    #[test]
    fn an_archived_session_stays_archived_after_a_restart() {
        let root = tempfile::tempdir().unwrap();
        Archive::open(root.path()).unwrap().archive("a").unwrap();

        assert!(Archive::open(root.path()).unwrap().contains("a"));
    }

    #[test]
    fn a_restored_session_is_no_longer_archived() {
        let root = tempfile::tempdir().unwrap();
        let archive = Archive::open(root.path()).unwrap();
        archive.archive("a").unwrap();
        archive.archive("b").unwrap();

        archive.restore("a").unwrap();

        assert_eq!(
            Archive::open(root.path()).unwrap().ids(),
            BTreeSet::from(["b".into()])
        );
    }

    #[test]
    fn a_missing_session_dir_has_an_empty_archive_until_something_is_archived() {
        let root = tempfile::tempdir().unwrap();
        let sessions = root.path().join("sessions");
        let archive = Archive::open(&sessions).unwrap();

        assert!(archive.ids().is_empty());
        archive.archive("a").unwrap();
        assert!(Archive::open(&sessions).unwrap().contains("a"));
    }

    #[test]
    fn a_corrupt_archive_is_refused_rather_than_emptied() {
        let root = tempfile::tempdir().unwrap();
        fs::write(root.path().join("pigeond-archive.json"), "not json").unwrap();

        assert!(Archive::open(root.path()).is_err());
    }

    #[test]
    fn an_unreadable_archive_is_refused_rather_than_emptied() {
        let root = tempfile::tempdir().unwrap();
        fs::create_dir(root.path().join("pigeond-archive.json")).unwrap();

        assert!(Archive::open(root.path()).is_err());
    }

    #[test]
    fn saving_leaves_only_the_archive_behind() {
        let root = tempfile::tempdir().unwrap();
        Archive::open(root.path()).unwrap().archive("a").unwrap();

        let files: Vec<_> = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(files, vec!["pigeond-archive.json"]);
    }
}
