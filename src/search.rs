//! Finds tools by what people call them, not only by their exact title.
//! `ui/search.json` holds other names, such as "Snipping Tool" for Screenshot.
//! Everything is folded once, and a query is only ranked when it changes.
use std::{borrow::Cow, collections::HashMap};

/// Words that say nothing about the tool. They help a match but never decide.
const FILLER: [&str; 34] = [
    "tool", "tools", "app", "apps", "program", "programm", "software", "windows", "a", "an", "the", "my", "i", "to",
    "for", "from", "of", "in", "on", "how", "with", "and", "ein", "eine", "der", "die", "das", "zum", "von", "mit",
    "und", "pro", "na", "z",
];

/// Lower case without accents, so "Lautstärke" and "lautstarke" are the same.
pub fn fold(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .map(|c| match c {
            'á' | 'ä' | 'à' | 'â' => 'a',
            'č' | 'ç' => 'c',
            'ď' => 'd',
            'é' | 'ě' | 'è' | 'ê' => 'e',
            'í' => 'i',
            'ň' | 'ñ' => 'n',
            'ó' | 'ö' | 'ô' => 'o',
            'ř' => 'r',
            'š' | 'ß' => 's',
            'ť' => 't',
            'ú' | 'ů' | 'ü' => 'u',
            'ý' => 'y',
            'ž' => 'z',
            _ => c,
        })
        .collect()
}
fn words(s: &str) -> impl Iterator<Item = &str> {
    s.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty())
}

struct Entry {
    name: String,
    /// The title with the English id, which often is the common word for it.
    title: String,
    /// Subtitle, tags and other names.
    rest: String,
    /// All of it without spaces, for names written as one word.
    joined: String,
}
#[derive(Default)]
pub struct Index {
    entries: Vec<Entry>,
    /// The query that `found` belongs to. None before the first one.
    query: Option<String>,
    found: Vec<usize>,
}
impl Index {
    /// Takes the id, title, subtitle and tags of every tool.
    pub fn new<'a>(tools: impl Iterator<Item = [&'a str; 4]>) -> Self {
        let names: HashMap<Cow<str>, Cow<str>> = serde_json::from_str(include_str!("../ui/search.json")).unwrap();
        let entries = tools
            .map(|[id, title, sub, tags]| {
                let title_words = fold(&format!("{title} {id}"));
                let rest = fold(&format!("{sub} {tags} {}", names.get(id).map_or("", |s| s)));
                let joined = words(&title_words).chain(words(&rest)).collect();
                Entry { name: fold(title), title: title_words, rest, joined }
            })
            .collect();
        Self { entries, ..Default::default() }
    }
    /// Positions of the matching tools, the best one first.
    pub fn find(&mut self, query: &str) -> &[usize] {
        if self.query.as_deref() != Some(query) {
            self.query = Some(query.into());
            self.found = self.rank(&fold(query));
        }
        &self.found
    }
    fn rank(&self, query: &str) -> Vec<usize> {
        // "9:16" or "x.com" stay whole, only the outer signs go.
        let asked: Vec<_> = query
            .split_whitespace()
            .map(|w| w.trim_matches(|c: char| !c.is_alphanumeric()))
            .filter(|w| !w.is_empty())
            .collect();
        let only_filler = asked.iter().all(|w| FILLER.contains(w));
        let mut all: Vec<_> = (0..self.entries.len()).map(|i| (0u32, 0u32, i)).collect();
        let mut needed = 0;
        for word in asked {
            let mut points: Vec<_> = self.entries.iter().map(|e| direct(e, word)).collect();
            if points.iter().all(|p| *p == 0) && word.len() >= 6 {
                points = self.entries.iter().map(|e| 20 * e.joined.contains(word) as u32).collect();
            }
            // Only a word that exists nowhere can be a typo.
            if points.iter().all(|p| *p == 0) {
                points = self.entries.iter().map(|e| typo(e, word)).collect();
            }
            let counts = only_filler || !FILLER.contains(&word);
            needed += counts as u32;
            for (item, points) in all.iter_mut().zip(points) {
                item.0 += (counts && points > 0) as u32;
                item.1 += if counts { points } else { points / 4 };
            }
        }
        for item in &mut all {
            item.1 += if self.entries[item.2].name == query.trim() { 500 } else { 0 };
        }
        // Tools with every word win. If there is none, the closest ones help more
        // than an empty page.
        let best = all.iter().map(|item| item.0).max().unwrap_or(0);
        all.retain(|item| item.0 == best && (best > 0 || needed == 0));
        all.sort_by_key(|item| (std::cmp::Reverse(item.1), item.2));
        all.into_iter().map(|item| item.2).collect()
    }
}
fn direct(entry: &Entry, word: &str) -> u32 {
    let rate = |text: &str, whole: u32, start: u32, inside: u32| {
        let best = words(text)
            .map(|w| {
                if w == word {
                    whole
                } else if w.starts_with(word) {
                    start
                } else if w.len() >= 4 && word.len() <= w.len() + 3 && word.starts_with(w) {
                    // "recording" finds "record", "screenshots" finds "screenshot".
                    start / 2
                } else {
                    0
                }
            })
            .max()
            .unwrap_or(0);
        if best == 0 && text.contains(word) { inside } else { best }
    };
    rate(&entry.title, 100, 70, 40).max(rate(&entry.rest, 65, 30, 10))
}
fn typo(entry: &Entry, word: &str) -> u32 {
    let allowed = match word.chars().count() {
        0..=3 => return 0,
        4..=7 => 1,
        _ => 2,
    };
    let near = |text: &str| words(text).any(|w| within(w, word, allowed));
    if near(&entry.title) {
        20
    } else if near(&entry.rest) {
        8
    } else {
        0
    }
}
/// Whether two words differ by at most `limit` missing, extra, wrong or
/// swapped letters.
fn within(a: &str, b: &str, limit: usize) -> bool {
    let (a, b): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
    if a.len().abs_diff(b.len()) > limit {
        return false;
    }
    let mut older = vec![0; b.len() + 1];
    let mut last: Vec<usize> = (0..=b.len()).collect();
    for i in 1..=a.len() {
        let mut now = vec![i; b.len() + 1];
        for j in 1..=b.len() {
            now[j] = (last[j - 1] + (a[i - 1] != b[j - 1]) as usize).min(last[j] + 1).min(now[j - 1] + 1);
            if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                now[j] = now[j].min(older[j - 2] + 1);
            }
        }
        older = std::mem::replace(&mut last, now);
    }
    last[b.len()] <= limit
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn catalog(text: &str) -> Vec<Value> {
        let all: Vec<Value> = serde_json::from_str(text).unwrap();
        all.into_iter().filter(|t| t["disabled"] != true).collect()
    }
    fn index(tools: &[Value]) -> Index {
        Index::new(tools.iter().map(|t| ["id", "title", "sub", "tags"].map(|k| t[k].as_str().unwrap_or(""))))
    }
    #[test]
    fn finds_tools_by_other_names_and_with_typos() {
        for text in [include_str!("../ui/en.json"), include_str!("../ui/cs.json")] {
            let tools = catalog(text);
            let mut index = index(&tools);
            // Enter on an empty field asks a new index for everything.
            assert_eq!(index.find("").len(), tools.len());
            for (query, id) in [
                ("snipping tool", "screenshot"), ("Snipping", "screenshot"), ("snippingtool", "screenshot"),
                ("screenshto", "screenshot"), ("Bildschirmfoto", "screenshot"), ("wiztree", "disk"),
                ("speicherplatz", "disk"), ("Stoppuhr", "watch"), ("stopwach", "watch"), ("voicemod", "voice"),
                ("übersetzer", "translate"), ("uebersetzer", "translate"), ("Lautstärke mischer", "mixer"),
                ("shadowplay", "clipping"), ("remove background", "cutout"), ("Hintergrund entfernen", "cutout"),
                ("vocal remover", "voicesplit"), ("speedtest", "netcheck"), ("youtube mp3", "ytaudio"),
                ("yt video", "ytvideo"), ("Passwort", "password"), ("deinstallieren", "uninstall"),
                ("json", "json"), ("qr", "qr"), ("9:16", "reframe"), ("x.com mp4", "twittervideo"),
                ("how to record my screen", "capture"), ("doppelte dateien", "duplicate"), ("gif", "gif"),
            ] {
                let found = index.find(query);
                let first = found.first().map(|&i| tools[i]["id"].as_str().unwrap());
                assert_eq!(first, Some(id), "{query}: {:?}", found.iter().take(4).map(|&i| &tools[i]["id"]).collect::<Vec<_>>());
            }
            assert_eq!(index.find("").len(), tools.len());
            assert_eq!(index.find("  ").len(), tools.len());
            assert!(index.find("qqqzzzxxx").is_empty());
            // A small slip must not pull in half of the catalog.
            assert!(index.find("screenshto").len() < 12);
        }
    }
    #[test]
    fn every_title_finds_its_own_tool() {
        for text in [include_str!("../ui/en.json"), include_str!("../ui/cs.json")] {
            let tools = catalog(text);
            let mut index = index(&tools);
            for (i, tool) in tools.iter().enumerate() {
                let title = tool["title"].as_str().unwrap();
                assert_eq!(index.find(title).first(), Some(&i), "{title}");
            }
        }
    }
    #[test]
    fn other_names_belong_to_real_tools() {
        let tools = catalog(include_str!("../ui/en.json"));
        let names: HashMap<String, String> = serde_json::from_str(include_str!("../ui/search.json")).unwrap();
        for id in names.keys() {
            assert!(tools.iter().any(|t| t["id"] == id.as_str()), "{id}");
        }
    }
    /// Prints how long a changed query takes. Run it in a release build.
    #[test]
    #[ignore]
    fn search_speed() {
        let tools = catalog(include_str!("../ui/en.json"));
        let mut index = index(&tools);
        let start = std::time::Instant::now();
        for i in 0..1000 {
            index.find(["snipping tool", "screenshto bild", "s", "hintergrund entfernen"][i % 4]);
        }
        println!("{:?} per query", start.elapsed() / 1000);
    }
}
