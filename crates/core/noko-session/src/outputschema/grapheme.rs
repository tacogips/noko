//! Unicode extended grapheme boundary counting.
use regex::Regex;
use std::sync::OnceLock;

struct Properties {
    control: Regex,
    extend: Regex,
    spacing: Regex,
    prepend: Regex,
    regional: Regex,
    l: Regex,
    v: Regex,
    t: Regex,
    lv: Regex,
    lvt: Regex,
    pictographic: Regex,
}
fn properties() -> &'static Properties {
    static PROPERTIES: OnceLock<Properties> = OnceLock::new();
    PROPERTIES.get_or_init(|| {
        let build = |property: &str| {
            Regex::new(&format!(r"^\p{{{property}}}$")).expect("static Unicode property")
        };
        Properties {
            control: build("gcb=Control"),
            extend: build("gcb=Extend"),
            spacing: build("gcb=SpacingMark"),
            prepend: build("gcb=Prepend"),
            regional: build("gcb=Regional_Indicator"),
            l: build("gcb=L"),
            v: build("gcb=V"),
            t: build("gcb=T"),
            lv: build("gcb=LV"),
            lvt: build("gcb=LVT"),
            pictographic: build("Extended_Pictographic"),
        }
    })
}
fn has(regex: &Regex, ch: char) -> bool {
    regex.is_match(ch.encode_utf8(&mut [0; 4]))
}
/// Count extended grapheme clusters.
#[must_use]
pub fn count(value: &str) -> usize {
    let chars: Vec<char> = value.chars().collect();
    if chars.is_empty() {
        return 0;
    }
    let p = properties();
    let mut total = 1;
    let mut regional_run = usize::from(has(&p.regional, chars[0]));
    for i in 1..chars.len() {
        let a = chars[i - 1];
        let b = chars[i];
        let control = |ch| ch == '\r' || ch == '\n' || has(&p.control, ch);
        let emoji_join = if a == '\u{200d}' && has(&p.pictographic, b) {
            let mut j = i - 1;
            while j > 0 && has(&p.extend, chars[j - 1]) {
                j -= 1;
            }
            j > 0 && has(&p.pictographic, chars[j - 1])
        } else {
            false
        };
        let indic_join = if super::indic::consonant(b) {
            let mut j = i;
            let mut linker_seen = false;
            while j > 0 {
                let previous = chars[j - 1];
                if super::indic::linker(previous) {
                    linker_seen = true;
                    j -= 1;
                } else if super::indic::extend(previous) {
                    j -= 1;
                } else {
                    break;
                }
            }
            linker_seen && j > 0 && super::indic::consonant(chars[j - 1])
        } else {
            false
        };
        let no_break = if a == '\r' && b == '\n' {
            true
        } else if control(a) || control(b) {
            false
        } else {
            (has(&p.l, a) && (has(&p.l, b) || has(&p.v, b) || has(&p.lv, b) || has(&p.lvt, b)))
                || ((has(&p.lv, a) || has(&p.v, a)) && (has(&p.v, b) || has(&p.t, b)))
                || ((has(&p.lvt, a) || has(&p.t, a)) && has(&p.t, b))
                || has(&p.extend, b)
                || b == '\u{200d}'
                || has(&p.spacing, b)
                || has(&p.prepend, a)
                || emoji_join
                || indic_join
                || (has(&p.regional, a) && has(&p.regional, b) && regional_run % 2 == 1)
        };
        if !no_break {
            total += 1;
        }
        if has(&p.regional, b) {
            regional_run += 1;
        } else {
            regional_run = 0;
        }
    }
    total
}
