//! First-match rules shared by the Windows and Linux file sorters.
//! File identity, persistence, platform defaults and moves stay with each host.
use super::Item;
use serde::{Deserialize, Serialize};

#[derive(Clone, PartialEq, Serialize, Deserialize, Default, Debug)]
pub(super) struct Rule {
    pub(super) folder: String,
    pub(super) ext: String,
    pub(super) words: String,
    pub(super) exclude: String,
    pub(super) group: String,
    pub(super) min_mb: u32,
    pub(super) days: u32,
    pub(super) enabled: bool,
    pub(super) ignore: bool,
}
impl Rule {
    pub(super) fn new(folder: &str, ext: &str, words: &str) -> Self {
        Self {
            folder: folder.into(),
            ext: ext.into(),
            words: words.into(),
            group: "none".into(),
            enabled: true,
            ..Default::default()
        }
    }
    pub(super) fn matches(&self, item: &Item) -> bool {
        let words = |s: &str| {
            s.split([',', ';'])
                .map(str::trim)
                .any(|w| !w.is_empty() && item.key.contains(&w.to_lowercase()))
        };
        self.enabled
            && (self.ext.trim().is_empty()
                || self.ext.split([',', ';', ' ']).any(|s| {
                    let ext = s.trim().trim_start_matches("*.").trim_start_matches('.');
                    !ext.is_empty() && (ext == "*" || ext.eq_ignore_ascii_case(&item.ext))
                }))
            && (self.words.trim().is_empty() || words(&self.words))
            && !words(&self.exclude)
            && item.stamp.len >= self.min_mb as u64 * 1048576
            && item.age >= self.days as u64
    }
    pub(super) fn dest(&self, item: &Item) -> String {
        let mut folder = self.folder.trim().replace('\\', "/");
        let group = match self.group.as_str() {
            "year" => item.month.get(..4).unwrap_or(""),
            "month" => &item.month,
            "type" => &item.ext,
            _ => "",
        };
        if !group.is_empty() {
            folder.push('/');
            folder.push_str(group)
        }
        folder
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Item, Stamp, valid};
    use super::Rule;
    use serde::Deserialize;
    use std::path::Path;

    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Case {
        id: String,
        rules: Vec<Rule>,
        name: String,
        size: u64,
        age: u64,
        month: String,
        expected: Option<String>,
    }

    #[test]
    fn shared_sorter_rule_contract() {
        let cases: Vec<Case> = serde_json::from_str(include_str!("../tests/fixtures/sorter.json"))
            .expect("valid shared sorter fixture");
        assert!(!cases.is_empty());
        let mut ids = std::collections::HashSet::new();
        for case in cases {
            assert!(
                !case.id.is_empty() && ids.insert(case.id.clone()),
                "missing or duplicate fixture id: {}",
                case.id
            );
            let item = Item {
                ext: Path::new(&case.name)
                    .extension()
                    .unwrap_or_default()
                    .to_string_lossy()
                    .to_lowercase(),
                key: case.name.to_lowercase(),
                name: case.name,
                stamp: Stamp {
                    len: case.size,
                    ..Default::default()
                },
                month: case.month,
                age: case.age,
                folder: String::new(),
                selected: false,
            };
            // Match the scan's first-match behavior. An ignore rule ends the search.
            let destination = case
                .rules
                .iter()
                .find(|rule| rule.matches(&item))
                .filter(|rule| !rule.ignore)
                .map(|rule| rule.dest(&item));
            if let Some(ref folder) = destination {
                assert!(valid(folder), "{}: invalid destination {folder:?}", case.id);
            }
            assert_eq!(destination, case.expected, "{}", case.id);
        }
    }
}
