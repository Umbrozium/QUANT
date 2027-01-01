// Cargo tracks option_env! while compiling the generator itself. On macOS,
// a restored checkout can predate the cached helper and its generated tables.
#[cfg(target_os = "macos")]
const _: Option<&str> = option_env!("QUANT_MAC_ENGINE_STAMP");

fn main() {
    println!("cargo:rerun-if-changed=src/native/desktop.cpp");
    println!("cargo:rerun-if-changed=src/native/surface.cpp");
    println!("cargo:rerun-if-changed=src/native/pulse.cpp");
    println!("cargo:rerun-if-changed=src/native/limiter.cpp");
    println!("cargo:rerun-if-changed=src/native/nvEncodeAPI.h");
    // Rust tracks its other embedded assets. A Mac web client edit should
    // leave the native Windows build and shared tables alone.
    println!("cargo:rerun-if-changed=ui/converter.json");
    converter_formats();
    println!("cargo:rerun-if-changed=ui/symbols.json");
    symbol_groups();
    #[cfg(windows)]
    {
        let mut build = cc::Build::new();
        build
            .cpp(true)
            .file("src/native/desktop.cpp")
            .file("src/native/surface.cpp")
            .file("src/native/pulse.cpp")
            .file("src/native/limiter.cpp")
            .flag_if_supported("/utf-8")
            .flag_if_supported("/std:c++20")
            .flag_if_supported("/EHsc")
            .flag_if_supported("/bigobj");
        // C++/WinRT headers for Windows.Graphics.Capture ship with the Windows SDK.
        let kits = std::path::Path::new(r"C:\Program Files (x86)\Windows Kits\10\Include");
        let mut versions: Vec<_> = std::fs::read_dir(kits)
            .map(|d| d.flatten().map(|e| e.path()).collect())
            .unwrap_or_default();
        versions.sort();
        if let Some(dir) = versions
            .into_iter()
            .rev()
            .map(|v| v.join("cppwinrt"))
            .find(|d| d.join(r"winrt\Windows.Graphics.Capture.h").exists())
        {
            build.include(dir);
        }
        build.compile("desktop");
        for lib in [
            "d3d11",
            "dxgi",
            "pdh",
            "advapi32",
            "iphlpapi",
            "ws2_32",
            "shell32",
            "uuid",
            "user32",
            "gdi32",
            "gdiplus",
            "ole32",
            "mfplat",
            "mfuuid",
            "strmiids",
            "windowsapp",
        ] {
            println!("cargo:rustc-link-lib={lib}");
        }
        winresource::WindowsResource::new()
            .set_icon("icon.ico")
            .set("ProductName", "QUANT")
            .set("FileDescription", "QUANT")
            .set("OriginalFilename", "QUANT.exe")
            .compile()
            .unwrap();
    }
}

// The native Mac UI reads this file directly. Keep the existing Rust slice
// API and check for ambiguous extensions at build time on every platform.
fn converter_formats() {
    let source: serde_json::Value =
        serde_json::from_str(include_str!("ui/converter.json")).expect("invalid ui/converter.json");
    let extensions = |key: &str, list: &str| {
        let value = if list.is_empty() { &source[key] } else { &source[key][list] };
        let values = value.as_array().expect("expected an extension array");
        assert!(!values.is_empty(), "empty {key} {list}");
        values.iter().map(|value| {
            let ext = value.as_str().expect("expected a file extension");
            assert!(!ext.is_empty() && ext.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit()),
                    "invalid {key} {list} extension: {ext}");
            ext
        }).collect::<Vec<_>>()
    };
    let (mut inputs, mut outputs, mut code) = (Vec::new(), Vec::new(), String::new());
    for (group, name) in [("video", "VIDEO"), ("audio", "AUDIO"), ("image", "IMAGE"), ("subtitle", "SUBS")] {
        let from = extensions(group, "input");
        let to = extensions(group, "output");
        code += &format!("pub(crate) const {name}: &[&str] = &{to:?};\n");
        if group != "video" {
            code += &format!("const {name}_INPUT: &[&str] = &{from:?};\n");
            code += &format!("const {name}_CHOICES: &str = {:?};\n", to.join(" "));
        }
        inputs.extend(from);
        outputs.extend(to);
    }
    for list in [&inputs, &outputs] {
        assert_eq!(list.len(), list.iter().collect::<std::collections::HashSet<_>>().len(),
                   "duplicate converter extension");
    }
    let image2 = extensions("image2", "");
    let images = extensions("image", "input");
    assert!(image2.iter().all(|ext| images.contains(ext)));
    code += &format!("pub const INPUT: &[&str] = &{inputs:?};\n");
    code += &format!("pub(crate) const IMAGE2: &[&str] = &{image2:?};\n");
    code += &format!("const ALL_CHOICES: &str = {:?};\n", outputs.join(" "));
    let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    std::fs::write(out.join("converter.rs"), code).expect("write converter tables");
}

// Both UIs use the first group for each Unicode scalar. Preserve the desktop
// slice API and catch duplicates in the input before either app ships.
fn symbol_groups() {
    let source: serde_json::Value =
        serde_json::from_str(include_str!("ui/symbols.json")).expect("invalid ui/symbols.json");
    let groups = source.as_array().expect("expected an array of symbol groups");
    assert!(!groups.is_empty(), "empty symbol library");
    let mut names = std::collections::HashSet::new();
    let mut seen = std::collections::HashSet::new();
    let mut code = String::from("pub const GROUPS: &[Group] = &[\n");
    for group in groups {
        let en = group["en"].as_str().expect("missing English symbol category");
        let cs = group["cs"].as_str().expect("missing Czech symbol category");
        assert!(!en.trim().is_empty() && !cs.trim().is_empty() && names.insert(en),
                "empty or duplicate symbol category: {en}");
        let symbols = group["symbols"].as_array().expect("missing symbols")
            .iter().map(|value| {
                let s = value.as_str().expect("expected a symbol");
                assert!(s.chars().count() == 1 && seen.insert(s),
                        "expected one unique Unicode scalar in {en}: {s:?}");
                s
            }).collect::<Vec<_>>();
        assert!(!symbols.is_empty(), "empty symbol category: {en}");
        code += &format!("    Group {{ en: {en:?}, cs: {cs:?}, symbols: &{symbols:?} }},\n");
    }
    code += "];\n";
    let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    std::fs::write(out.join("symbols.rs"), code).expect("write symbol groups");
}
