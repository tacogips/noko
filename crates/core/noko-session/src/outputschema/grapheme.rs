//! Unicode extended grapheme boundaries.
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
/// Enumerate extended grapheme clusters with their starting UTF-8 byte offsets.
///
/// The iterator shares its segmentation rules with `count` and holds only
/// the preceding scalar and the short context required by the boundary rules.
pub fn cluster_indices(value: &str) -> impl Iterator<Item = (usize, &str)> {
    let p = properties();
    let mut input = value.char_indices();
    let mut previous = input.next().map(|(_, scalar)| scalar);
    let mut start = 0;
    let mut context = Context::default();
    if let Some(scalar) = previous {
        context.advance(scalar, p);
    }
    std::iter::from_fn(move || {
        let mut last = previous?;
        for (offset, scalar) in input.by_ref() {
            let joined = context.joins(last, scalar, p);
            context.advance(scalar, p);
            last = scalar;
            if !joined {
                previous = Some(last);
                let old_start = std::mem::replace(&mut start, offset);
                return Some((old_start, &value[old_start..offset]));
            }
        }
        previous = None;
        Some((start, &value[start..]))
    })
}

/// Count extended grapheme clusters.
#[must_use]
pub fn count(value: &str) -> usize {
    cluster_indices(value).count()
}

#[derive(Default)]
struct Context {
    regional_odd: bool,
    pictographic_before_extends: bool,
    pictographic_zwj: bool,
    indic_consonant: bool,
    indic_linker_seen: bool,
}

impl Context {
    fn advance(&mut self, scalar: char, p: &Properties) {
        self.regional_odd = has(&p.regional, scalar) && !self.regional_odd;
        self.pictographic_zwj = scalar == '\u{200d}' && self.pictographic_before_extends;
        if !has(&p.extend, scalar) {
            self.pictographic_before_extends = has(&p.pictographic, scalar);
        }
        if super::indic::linker(scalar) {
            self.indic_linker_seen = true;
        } else if !super::indic::extend(scalar) {
            self.indic_consonant = super::indic::consonant(scalar);
            self.indic_linker_seen = false;
        }
    }

    fn joins(&self, a: char, b: char, p: &Properties) -> bool {
        let control = |ch| ch == '\r' || ch == '\n' || has(&p.control, ch);
        if a == '\r' && b == '\n' {
            return true;
        }
        if control(a) || control(b) {
            return false;
        }
        (has(&p.l, a) && (has(&p.l, b) || has(&p.v, b) || has(&p.lv, b) || has(&p.lvt, b)))
            || ((has(&p.lv, a) || has(&p.v, a)) && (has(&p.v, b) || has(&p.t, b)))
            || ((has(&p.lvt, a) || has(&p.t, a)) && has(&p.t, b))
            || has(&p.extend, b)
            || b == '\u{200d}'
            || has(&p.spacing, b)
            || has(&p.prepend, a)
            || (self.pictographic_zwj && has(&p.pictographic, b))
            || (self.indic_linker_seen && self.indic_consonant && super::indic::consonant(b))
            || (self.regional_odd && has(&p.regional, b))
    }
}
