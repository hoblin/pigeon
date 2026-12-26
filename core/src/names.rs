use std::collections::{BTreeMap, BTreeSet};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::Result;

use crate::sidecar;

const ADJECTIVES: [&str; 40] = [
    "amber", "bashful", "brave", "breezy", "clever", "cosmic", "curious", "dapper", "dizzy",
    "dreamy", "eager", "fancy", "fuzzy", "gentle", "giddy", "grumpy", "hasty", "jolly", "lucky",
    "mellow", "merry", "mighty", "nimble", "noble", "plucky", "polite", "proud", "quiet", "rusty",
    "shy", "silly", "sleepy", "smug", "snowy", "spry", "sunny", "swift", "tidy", "witty", "zesty",
];

const NOUNS: [&str; 40] = [
    "badger", "beaver", "bison", "crane", "crow", "dingo", "dodo", "falcon", "ferret", "finch",
    "gecko", "heron", "ibis", "koala", "lemur", "llama", "lynx", "magpie", "marmot", "mole",
    "moose", "newt", "ocelot", "otter", "owl", "panda", "parrot", "pelican", "puffin", "quokka",
    "raven", "robin", "seal", "sloth", "stoat", "tapir", "toucan", "walrus", "wombat", "yak",
];

pub struct Names {
    path: PathBuf,
    names: Mutex<BTreeMap<String, String>>,
}

impl Names {
    pub fn open(root: &Path) -> Result<Self> {
        let path = root.join("pigeond-names.json");
        Ok(Self {
            names: Mutex::new(sidecar::load(&path)?),
            path,
        })
    }

    pub fn of<'a>(
        &self,
        sessions: impl IntoIterator<Item = (&'a str, &'a Path)>,
    ) -> Result<BTreeMap<String, String>> {
        let mut names = self.names.lock().unwrap();
        let mut taken: BTreeSet<String> = names.values().cloned().collect();
        let before = names.len();
        for (id, cwd) in sessions {
            if !names.contains_key(id) {
                let name = fresh(id, cwd, &taken);
                taken.insert(name.clone());
                names.insert(id.into(), name);
            }
        }
        if names.len() > before {
            sidecar::save(&self.path, &*names)?;
        }
        Ok(names.clone())
    }

    pub fn forget(&self, id: &str) -> Result<()> {
        let mut names = self.names.lock().unwrap();
        if names.remove(id).is_some() {
            sidecar::save(&self.path, &*names)?;
        }
        Ok(())
    }

    pub fn named(&self, name: &str) -> Option<(String, String)> {
        self.names
            .lock()
            .unwrap()
            .iter()
            .find(|(_, given)| given.eq_ignore_ascii_case(name))
            .map(|(id, given)| (id.clone(), given.clone()))
    }
}

fn fresh(id: &str, cwd: &Path, taken: &BTreeSet<String>) -> String {
    let slug = cwd
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .collect::<Vec<_>>()
        .join("-");
    let directory = if slug.is_empty() { "pi".into() } else { slug };
    let mut hasher = DefaultHasher::new();
    id.hash(&mut hasher);
    let words = ADJECTIVES.len() * NOUNS.len();
    let start = hasher.finish() as usize % words;
    (0..words)
        .map(|step| (start + step) % words)
        .map(|at| {
            format!(
                "{directory}-{}-{}",
                ADJECTIVES[at / NOUNS.len()],
                NOUNS[at % NOUNS.len()]
            )
        })
        .find(|name| !taken.contains(name))
        .unwrap_or_else(|| format!("{directory}-{id}"))
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::*;

    fn name(names: &Names, id: &str, cwd: &str) -> String {
        names.of([(id, Path::new(cwd))]).unwrap()[id].clone()
    }

    #[test]
    fn a_name_is_the_directory_and_two_words() {
        let root = tempfile::tempdir().unwrap();
        let names = Names::open(root.path()).unwrap();

        let given = name(&names, "a", "/home/me/Work/pigeon");

        let words: Vec<_> = given.split('-').collect();
        assert_eq!(words.len(), 3, "{given}");
        assert_eq!(words[0], "pigeon");
        assert!(ADJECTIVES.contains(&words[1]), "{given}");
        assert!(NOUNS.contains(&words[2]), "{given}");
    }

    #[test]
    fn a_directory_name_becomes_one_lowercase_word_run_without_spaces() {
        let root = tempfile::tempdir().unwrap();
        let names = Names::open(root.path()).unwrap();

        let spaced = name(&names, "a", "/home/me/My Project.v2");
        let dotted = name(&names, "b", "/tmp/.hidden");
        let root_dir = name(&names, "c", "/");

        assert!(spaced.starts_with("my-project-v2-"), "{spaced}");
        assert!(dotted.starts_with("hidden-"), "{dotted}");
        assert!(root_dir.starts_with("pi-"), "{root_dir}");
    }

    #[test]
    fn a_forgotten_session_is_no_longer_found_by_its_name() {
        let root = tempfile::tempdir().unwrap();
        let names = Names::open(root.path()).unwrap();
        let given = name(&names, "a", "/work/pigeon");

        names.forget("a").unwrap();

        assert_eq!(Names::open(root.path()).unwrap().named(&given), None);
    }

    #[test]
    fn a_session_keeps_its_name_after_a_restart() {
        let root = tempfile::tempdir().unwrap();
        let given = name(&Names::open(root.path()).unwrap(), "a", "/work/pigeon");

        let again = name(&Names::open(root.path()).unwrap(), "a", "/work/elsewhere");

        assert_eq!(again, given);
    }

    #[test]
    fn no_two_sessions_share_a_name() {
        let root = tempfile::tempdir().unwrap();
        let names = Names::open(root.path()).unwrap();
        let ids: Vec<String> = (0..2000).map(|index| index.to_string()).collect();

        let given = names
            .of(ids
                .iter()
                .map(|id| (id.as_str(), Path::new("/work/pigeon"))))
            .unwrap();

        let unique: BTreeSet<&String> = given.values().collect();
        assert_eq!(unique.len(), ids.len());
    }

    #[test]
    fn a_session_is_found_by_its_name_in_any_case() {
        let root = tempfile::tempdir().unwrap();
        let names = Names::open(root.path()).unwrap();
        let given = name(&names, "a", "/work/pigeon");

        assert_eq!(
            names.named(&given.to_uppercase()),
            Some(("a".into(), given))
        );
        assert_eq!(names.named("pigeon-no-such"), None);
    }

    #[test]
    fn a_corrupt_name_file_is_refused_rather_than_emptied() {
        let root = tempfile::tempdir().unwrap();
        fs::write(root.path().join("pigeond-names.json"), "not json").unwrap();

        assert!(Names::open(root.path()).is_err());
    }

    #[test]
    fn naming_known_sessions_writes_nothing() {
        let root = tempfile::tempdir().unwrap();
        let names = Names::open(root.path()).unwrap();
        name(&names, "a", "/work/pigeon");
        fs::remove_file(root.path().join("pigeond-names.json")).unwrap();

        name(&names, "a", "/work/pigeon");

        assert!(!root.path().join("pigeond-names.json").exists());
    }
}
