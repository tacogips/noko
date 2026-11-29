#![forbid(unsafe_code)]

mod reader;
pub use reader::{AnydocRaceHooks, SafeRootReader};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Format {
    Doc,
    Docx,
    Odt,
    Pdf,
    Ppt,
    Pptx,
    Rtf,
    Epub,
    Excel,
    Ods,
    Odp,
    Csv,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    Unsupported,
    Malformed,
    Encrypted,
    ResourceLimit,
    MissingPart,
    Io,
    InvalidArgument,
    Panic,
    Internal,
    Unknown,
    PolicyBlocked,
}

pub fn format_from_extension(extension: &str) -> Option<Format> {
    match extension.to_ascii_lowercase().as_str() {
        "doc" => Some(Format::Doc),
        "docx" | "docm" => Some(Format::Docx),
        "odt" => Some(Format::Odt),
        "pdf" => Some(Format::Pdf),
        "ppt" | "pps" | "pot" => Some(Format::Ppt),
        "pptx" | "pptm" | "ppsx" | "ppsm" => Some(Format::Pptx),
        "rtf" => Some(Format::Rtf),
        "epub" => Some(Format::Epub),
        "excel" | "xlsx" | "xlsm" | "xlsb" | "xls" => Some(Format::Excel),
        "ods" => Some(Format::Ods),
        "odp" => Some(Format::Odp),
        "csv" => Some(Format::Csv),
        _ => None,
    }
}

/// Identifies formats with an unambiguous leading signature.
pub fn detect_format(content: &[u8]) -> Option<Format> {
    if content.starts_with(b"%PDF-") {
        Some(Format::Pdf)
    } else if content.starts_with(b"{\\rtf") {
        Some(Format::Rtf)
    } else {
        None
    }
}

pub fn resolve_format(
    explicit: Option<Format>,
    content: Option<Format>,
    extension: Option<Format>,
) -> Option<Format> {
    explicit.or(content).or(extension)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    pub max_input_bytes: usize,
    pub max_markdown_bytes: usize,
    pub max_documents: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_input_bytes: 25_000_000,
            max_markdown_bytes: 1_000_000,
            max_documents: 10,
        }
    }
}

impl Limits {
    pub fn validate(self) -> Result<Self, ErrorKind> {
        if self.max_input_bytes > 256_000_000
            || self.max_markdown_bytes > 8_000_000
            || self.max_documents > 50
        {
            return Err(ErrorKind::ResourceLimit);
        }
        Ok(self)
    }
}

pub fn truncate_markdown(text: &str, max_bytes: usize) -> &str {
    let mut end = text.len().min(max_bytes);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

pub trait Engine {
    fn convert(&self, input: &[u8], format: Format) -> Result<String, ErrorKind>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExecMode {
    WorkflowPlugin,
    StandaloneCli,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConverterSelection<'a> {
    Native,
    OperatorBin(&'a str),
    StandaloneBin(&'a str),
}

pub fn select_converter<'a>(
    mode: ExecMode,
    operator_bin: Option<&'a str>,
    workflow_override: Option<&'a str>,
) -> Result<ConverterSelection<'a>, ErrorKind> {
    match (mode, operator_bin, workflow_override) {
        (ExecMode::WorkflowPlugin, _, Some(_)) => Err(ErrorKind::PolicyBlocked),
        (ExecMode::StandaloneCli, _, Some(bin)) => Ok(ConverterSelection::StandaloneBin(bin)),
        (_, Some(bin), None) => Ok(ConverterSelection::OperatorBin(bin)),
        (_, None, None) => Ok(ConverterSelection::Native),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aliases_and_precedence_follow_policy() {
        for alias in ["xlsx", "XLSX", "xlsm", "xlsb", "xls", "excel"] {
            assert_eq!(format_from_extension(alias), Some(Format::Excel));
        }
        for alias in ["pptm", "ppsx", "ppsm"] {
            assert_eq!(format_from_extension(alias), Some(Format::Pptx));
        }
        for alias in ["pps", "pot"] {
            assert_eq!(format_from_extension(alias), Some(Format::Ppt));
        }
        assert_eq!(format_from_extension("docm"), Some(Format::Docx));
        assert_eq!(
            resolve_format(Some(Format::Csv), Some(Format::Pdf), Some(Format::Doc)),
            Some(Format::Csv)
        );
        assert_eq!(
            resolve_format(None, Some(Format::Pdf), Some(Format::Doc)),
            Some(Format::Pdf)
        );
    }

    #[test]
    fn workflow_override_is_rejected_even_with_operator_binary() {
        assert_eq!(
            select_converter(
                ExecMode::WorkflowPlugin,
                Some("/operator"),
                Some("/workflow")
            ),
            Err(ErrorKind::PolicyBlocked)
        );
        assert_eq!(
            select_converter(ExecMode::WorkflowPlugin, Some("/operator"), None),
            Ok(ConverterSelection::OperatorBin("/operator"))
        );
    }

    #[test]
    fn limits_and_utf8_boundaries() {
        assert!(Limits::default().validate().is_ok());
        assert_eq!(
            Limits {
                max_documents: 51,
                ..Limits::default()
            }
            .validate(),
            Err(ErrorKind::ResourceLimit)
        );
        assert_eq!(truncate_markdown("aéz", 2), "a");
        assert_eq!(truncate_markdown("aéz", 3), "aé");
    }
}
