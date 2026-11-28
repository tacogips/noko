//! Homebrew formula and cask rendering.
use crate::{
    ReleaseError,
    manifest::{Manifest, Target, UnitKind},
};
use std::collections::BTreeMap;
fn quoted(s: &str) -> String {
    format!(
        "\"{}\"",
        s.replace('\\', "\\\\")
            .replace('"', "\\\"")
            .replace('#', "\\#")
            .replace('\n', "\\n")
            .replace('\r', "\\r")
    )
}
pub fn render_formula(
    m: &Manifest,
    formula: &str,
    version: &str,
    base_url: &str,
    checksums: &BTreeMap<Target, String>,
) -> Result<String, ReleaseError> {
    let u = m
        .units
        .iter()
        .find(|u| u.kind == UnitKind::Formula && u.formulas.iter().any(|f| f == formula))
        .ok_or_else(|| ReleaseError::Invalid(format!("unknown formula {formula}")))?;
    let class = formula
        .split('-')
        .map(|p| {
            let mut c = p.chars();
            c.next()
                .map(|x| x.to_ascii_uppercase().to_string() + c.as_str())
                .unwrap_or_default()
        })
        .collect::<String>();
    let mut out = format!(
        "class {class} < Formula\n  desc {}\n  version {}\n",
        quoted(&u.description),
        quoted(version)
    );
    for (os, targets) in [
        ("macos", [Target::DarwinArm64, Target::DarwinX64]),
        ("linux", [Target::LinuxArm64, Target::LinuxX64]),
    ] {
        if targets.iter().any(|t| u.targets.contains(t)) {
            out.push_str(&format!("  on_{os} do\n"));
            for t in targets.iter().filter(|t| u.targets.contains(t)) {
                let sum = checksums.get(t).ok_or_else(|| {
                    ReleaseError::Invalid(format!("missing checksum {}", t.as_str()))
                })?;
                let arch = if matches!(t, Target::DarwinArm64 | Target::LinuxArm64) {
                    "arm"
                } else {
                    "intel"
                };
                let url = format!(
                    "{}/{}/{}-{}-{}.tar.gz",
                    base_url.trim_end_matches('/'),
                    version,
                    u.name,
                    version,
                    t.as_str()
                );
                out.push_str(&format!(
                    "    on_{arch} do\n      url {}\n      sha256 {}\n    end\n",
                    quoted(&url),
                    quoted(sum)
                ));
            }
            out.push_str("  end\n");
        }
    }
    out.push_str(&format!(
        "  def install\n    bin.install {}\n",
        quoted(formula)
    ));
    for item in &u.libexec {
        out.push_str(&format!("    libexec.install {}\n", quoted(item)));
    }
    out.push_str(&format!(
        "  end\n  test do\n    system bin/{}, {}\n  end\nend\n",
        quoted(formula),
        quoted(&u.version_command)
    ));
    Ok(out)
}
pub fn render_cask(m: &Manifest, version: &str, sha256: &str) -> Result<String, ReleaseError> {
    let u = m
        .units
        .iter()
        .find(|u| u.name == "noko-app" && u.kind == UnitKind::Cask)
        .ok_or_else(|| ReleaseError::Invalid("missing noko-app cask".into()))?;
    Ok(format!(
        "cask \"noko-app\" do\n  version {}\n  sha256 {}\n  arch arm: \"arm64\"\n  url \"https://github.com/tacogips/noko/releases/download/v#{{version}}/noko-app-#{{version}}-darwin-#{{arch}}.tar.gz\"\n  name \"Noko\"\n  desc {}\n  app \"Noko.app\"\nend\n",
        quoted(version),
        quoted(sha256),
        quoted(&u.description)
    ))
}
