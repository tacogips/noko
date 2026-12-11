//! ASCII TOML subset accepted by both parsers, including rejected syntax.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    if function != "parse" {
        return Vec::new();
    }
    // Exclude `a=1_000`: Lean accepts digit separators, while Gmail rejects them.
    [
        "",
        "# comment",
        "a=0",
        "a=-000",
        "a=1234567890123456789012345678901234567890",
        "a=-1234567890123456789012345678901234567890",
        "a=007",
        "a=-0",
        "a=-007",
        "  a  =  007  ",
        " [ s ] \n a = \"text with spaces\" ",
        "# comment\n\n a = 1\n  # another\n b = true",
        "a = 1\r\n[ s ]\r\nb = \"hello world\"\r\n",
        "=1",
        "a=\"",
        "x=true\n[z]\ny=\"text\"",
        "a=1\na=2",
        "[bad.section]",
        "a=[1]",
        "a=\"unterminated",
        "a=+1",
        "a=1=2",
        "[x]\na=false\n[]",
    ]
    .into_iter()
    .map(|input| json!({"input":input}))
    .collect()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function != "parse" {
        return None;
    }
    Some(
        (
            "[a-z][a-z0-9_-]{0,8}",
            "[a-z][a-z0-9_-]{0,8}",
            any::<i32>(),
            any::<bool>(),
            0u8..10,
        )
            .prop_map(|(key, section, number, flag, kind)| {
                let input = match kind {
                    0 => format!("{key}={number}"),
                    1 => format!("[{section}]\n{key}={flag}"),
                    2 => format!("{key}=\"{section}\"\n[{section}]\n{key}={number}"),
                    3 => format!("{key}={number}\n{key}={flag}"),
                    4 => format!("[{section}.bad]\n{key}=1"),
                    5 => format!("{key}=[{number}]"),
                    6 => {
                        format!(" # comment\n\n [ {section} ] \n {key} = \"text with spaces\" \n")
                    }
                    7 => format!(
                        " {key} = 000{} \r\n[ {section} ]\r\n other = {flag}\r\n",
                        number.unsigned_abs()
                    ),
                    8 => format!("{key}=-000{}", number.unsigned_abs()),
                    _ => format!(
                        "{key}=123456789012345678901234567890{:010}",
                        number.unsigned_abs()
                    ),
                };
                json!({"input":input})
            })
            .boxed(),
    )
}
pub fn exhaustive_domain_size(_function: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_function: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Common.TomlSubset",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
