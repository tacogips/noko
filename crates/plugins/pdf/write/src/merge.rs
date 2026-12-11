use crate::{limit, pages::inherited, plain, save_bounded, usage};
use lopdf::{Document, Object, dictionary};
use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    load::{LoadedDocument, page_ids},
};
/// Merges pages in input order. Outlines are intentionally discarded.
pub fn merge(inputs: Vec<LoadedDocument>, limits: &Limits) -> Result<Vec<u8>, PdfError> {
    if inputs.len() < 2 {
        return Err(usage());
    }
    if inputs.len() as u64 > limits.max_merge_inputs {
        return Err(usage());
    }
    let mut merged = Document::with_version("1.7");
    let mut ids = Vec::new();
    let mut next = 1;
    for (index, mut input) in inputs.into_iter().enumerate() {
        plain(&input)?;
        input.doc.renumber_objects_with(next);
        if index == 0
            && let Ok(info) = input.doc.trailer.get(b"Info")
        {
            merged.trailer.set("Info", info.clone());
        }
        next = input.doc.max_id.checked_add(1).ok_or_else(limit)?;
        let pages = page_ids(&input);
        for id in &pages {
            let attrs = [b"MediaBox".as_slice(), b"CropBox", b"Resources", b"Rotate"]
                .iter()
                .map(|key| inherited(&input.doc, *id, key))
                .collect::<Result<Vec<_>, _>>()?;
            let page = input.doc.get_dictionary_mut(*id).map_err(PdfError::from)?;
            for (key, value) in [b"MediaBox".as_slice(), b"CropBox", b"Resources", b"Rotate"]
                .iter()
                .zip(attrs)
            {
                if let Some(value) = value {
                    page.set(*key, value);
                }
            }
        }
        ids.extend(pages);
        merged.objects.extend(input.doc.objects);
        merged.max_id = next - 1;
        if ids.len() as u64 > limits.max_pages || merged.objects.len() as u64 > limits.max_objects {
            return Err(limit());
        }
    }
    let pages_id = merged.add_object(dictionary! { "Type" => "Pages", "Count" => ids.len() as i64, "Kids" => ids.iter().copied().map(Object::Reference).collect::<Vec<_>>() });
    for id in ids {
        merged
            .get_dictionary_mut(id)
            .map_err(PdfError::from)?
            .set("Parent", pages_id);
    }
    let root = merged.add_object(dictionary! { "Type" => "Catalog", "Pages" => pages_id });
    merged.trailer.set("Root", root);
    merged.prune_objects();
    if merged.objects.len() as u64 > limits.max_objects {
        return Err(PdfError::new(
            ErrorKind::LimitExceeded,
            "PDF limit exceeded",
        ));
    }
    save_bounded(&mut merged, limits)
}
