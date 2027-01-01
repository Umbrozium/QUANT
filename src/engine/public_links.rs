//! Network-free input contract shared with the native Mac client's planner.
use super::{Job, media_url};
use serde::Deserialize;

#[derive(Deserialize)]
struct Link {
    platform: String,
    input: String,
    expected: String,
}

#[derive(Deserialize)]
struct Fixtures {
    valid: Vec<Link>,
    invalid: Vec<String>,
}

#[test]
fn shared_link_contract() {
    let fixtures: Fixtures =
        serde_json::from_str(include_str!("../../tests/public_links.json")).unwrap();
    let catalog: Vec<serde_json::Value> =
        serde_json::from_str(include_str!("../../ui/en.json")).unwrap();
    let mut failures = Vec::new();
    let mut checked = std::collections::HashSet::new();
    for tool in catalog
        .iter()
        .filter(|r| r["type"] == "url" && r["disabled"] != true)
    {
        let kind = tool["id"].as_str().unwrap();
        assert!(checked.insert(kind), "Duplicate provider {kind}");
        let platform = kind
            .strip_suffix("video")
            .or_else(|| kind.strip_suffix("audio"))
            .unwrap();
        let resolve = |source: &str| {
            media_url(&Job {
                kind: kind.into(),
                source: source.into(),
                option: String::new(),
            })
            .ok()
        };
        let example = fixtures.valid.iter().find(|link| link.platform == platform);
        assert!(example.is_some(), "Missing example for {kind}");
        #[cfg(target_os = "macos")]
        check_catalog_choices(tool, example.unwrap());
        for link in &fixtures.valid {
            let expected = (platform == link.platform).then_some(link.expected.as_str());
            if resolve(&link.input).as_deref() != expected
                || resolve(&link.expected).as_deref() != expected
            {
                failures.push(format!("{kind} mishandled {:?}", link.input));
            }
        }
        for invalid in &fixtures.invalid {
            if resolve(invalid).is_some() {
                failures.push(format!("{kind} accepted {invalid:?}"));
            }
        }
        let oversized = format!("youtu.be/abcdefghijk?x={}", "a".repeat(8192));
        if resolve(&oversized).is_some() {
            failures.push(format!("{kind} allowed an oversized link"));
        }
    }
    assert!(!checked.is_empty(), "Missing URL tools in the catalog");
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

// Exercise the same offline plan used by the app for every selectable value,
// including providers that accept only a default or a named mode.
#[cfg(target_os = "macos")]
fn check_catalog_choices(tool: &serde_json::Value, example: &Link) {
    let kind = tool["id"].as_str().unwrap();
    let default = tool["opt"].as_str().unwrap_or_default();
    let check = |option: &str| {
        let job = Job {
            kind: kind.into(),
            source: example.input.clone(),
            option: option.into(),
        };
        let raw = super::download_plan(&job)
            .unwrap_or_else(|error| panic!("{kind}/{option} failed with {error}"));
        let plan: serde_json::Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(plan["url"], example.expected);
        for mode in ["preferred", "combined", "checked"] {
            let args = plan[mode].as_array().unwrap();
            let index = args.iter().position(|a| a == "-f").unwrap();
            let selector = args[index + 1].as_str().unwrap();
            if kind.ends_with("audio") {
                let rate = format!("{option}K");
                assert!(args.iter().any(|a| a == &rate));
            } else if option.parse::<u32>().is_ok() {
                assert!(selector.contains(&format!("[height<={option}]")));
            } else {
                for part in selector.split('/') {
                    assert_eq!(
                        part.contains("[format_note!*=?watermarked]"),
                        option == "clean"
                    );
                }
            }
        }
    };
    if let Some(choices) = tool["options"].as_object() {
        assert!(choices.contains_key(default), "{kind} default {default}");
        for choice in choices.keys() {
            check(choice);
        }
    } else {
        check(default);
    }
}
