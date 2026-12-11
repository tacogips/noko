use std::collections::HashSet;
pub fn sanitize_embedded_name(raw: &str, index: usize) -> String {
    let segment = raw.rsplit(['/', '\\']).next().unwrap_or("");
    let clean: String = segment
        .chars()
        .filter(|c| !matches!(*c, '\u{0}'..='\u{1f}' | '\u{7f}' | ':'))
        .collect();
    let name: String = clean.trim_matches(['.', ' ']).chars().take(120).collect();
    if !noko_fsafe::valid_component(name.as_bytes()) {
        format!("attachment-{index}.bin")
    } else {
        name
    }
}
pub fn dedupe_names(names: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    names
        .iter()
        .enumerate()
        .map(|(i, name)| {
            let name = sanitize_embedded_name(name, i);
            if seen.insert(name.clone()) {
                return name;
            }
            let (stem, ext) = name
                .rsplit_once('.')
                .map_or((name.as_str(), ""), |(s, e)| (s, e));
            for n in 2.. {
                let marker = format!("-{n}");
                let ext_budget = 120_usize.saturating_sub(marker.len() + 2);
                let ext: String = ext.chars().take(ext_budget).collect();
                let suffix = if ext.is_empty() {
                    marker
                } else {
                    format!("{marker}.{ext}")
                };
                let remaining = 120_usize.saturating_sub(suffix.chars().count());
                let candidate = format!(
                    "{}{suffix}",
                    stem.chars().take(remaining).collect::<String>()
                );
                if seen.insert(candidate.clone()) {
                    return candidate;
                }
            }
            unreachable!()
        })
        .collect()
}
