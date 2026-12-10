use crate::xml_text;
use noko_plugin_anydoc_core::ErrorKind;

// Extract worksheet cells in document order, resolving shared string indexes.
pub(crate) fn extract(parts: &[(String, Vec<u8>)]) -> Result<String, ErrorKind> {
    let mut shared = Vec::new();
    if let Some((_, bytes)) = parts
        .iter()
        .find(|(name, _)| name == "xl/sharedStrings.xml")
    {
        let xml = std::str::from_utf8(bytes).map_err(|_| ErrorKind::Malformed)?;
        for item in xml.split("<si>").skip(1) {
            let item = item.split_once("</si>").ok_or(ErrorKind::Malformed)?.0;
            shared.push(xml_text(item.as_bytes())?);
        }
    }
    let mut sheets: Vec<_> = parts
        .iter()
        .filter(|(name, _)| name.starts_with("xl/worksheets/sheet"))
        .collect();
    sheets.sort_by(|a, b| {
        let number = |name: &str| {
            name.strip_prefix("xl/worksheets/sheet")
                .and_then(|suffix| suffix.strip_suffix(".xml"))
                .and_then(|digits| digits.parse::<u64>().ok())
        };
        number(&a.0).cmp(&number(&b.0)).then_with(|| a.0.cmp(&b.0))
    });
    let mut output = Vec::new();
    for (_, bytes) in sheets {
        let xml = std::str::from_utf8(bytes).map_err(|_| ErrorKind::Malformed)?;
        let sheet_data = xml
            .split_once("<sheetData")
            .and_then(|(_, rest)| rest.split_once('>'))
            .and_then(|(_, rest)| rest.split_once("</sheetData>"))
            .map(|(data, _)| data)
            .unwrap_or("");
        for row in sheet_data.split("<row").skip(1) {
            let row = row.split_once("</row>").ok_or(ErrorKind::Malformed)?.0;
            let mut cells = Vec::new();
            for cell in row.split("<c ").skip(1) {
                let (attributes, rest) = cell.split_once('>').ok_or(ErrorKind::Malformed)?;
                if attributes.trim_end().ends_with('/') {
                    cells.push(String::new());
                    continue;
                }
                let body = rest.split_once("</c>").ok_or(ErrorKind::Malformed)?.0;
                let value = if attributes
                    .split_whitespace()
                    .any(|a| a == "t=\"s\"" || a == "t='s'")
                {
                    let value = body
                        .split_once("<v>")
                        .and_then(|(_, v)| v.split_once("</v>"))
                        .ok_or(ErrorKind::Malformed)?
                        .0;
                    let index = value.parse::<usize>().map_err(|_| ErrorKind::Malformed)?;
                    shared.get(index).ok_or(ErrorKind::Malformed)?.clone()
                } else {
                    let value = body
                        .split_once("<v>")
                        .and_then(|(_, value)| value.split_once("</v>"))
                        .map(|(value, _)| value)
                        .or_else(|| {
                            body.split_once("<is>")
                                .and_then(|(_, value)| value.split_once("</is>"))
                                .map(|(value, _)| value)
                        })
                        .unwrap_or("");
                    xml_text(value.as_bytes())?
                };
                cells.push(value);
            }
            if !cells.is_empty() {
                output.push(cells.join("\t"));
            }
        }
    }
    Ok(output.join("\n"))
}
