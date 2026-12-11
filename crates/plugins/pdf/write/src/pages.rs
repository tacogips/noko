use crate::{plain, save_bounded, usage};
use lopdf::{Document, Object, ObjectId, dictionary};
use noko_plugin_pdf_core::{
    Limits, PdfError,
    load::{LoadedDocument, page_ids},
};
use std::collections::HashSet;

// Preserve attributes inherited from ancestors before flattening the page tree.
pub(crate) fn inherited(
    doc: &Document,
    id: ObjectId,
    key: &[u8],
) -> Result<Option<Object>, PdfError> {
    let mut current = id;
    let mut seen = HashSet::new();
    while seen.insert(current) {
        let d = doc.get_dictionary(current).map_err(PdfError::from)?;
        if let Ok(value) = d.get(key) {
            return Ok(Some(value.clone()));
        }
        match d.get(b"Parent").and_then(Object::as_reference) {
            Ok(parent) => current = parent,
            Err(_) => return Ok(None),
        }
    }
    Err(PdfError::new(
        noko_plugin_pdf_core::ErrorKind::InvalidPdf,
        "cyclic page tree",
    ))
}
pub(crate) fn flatten(doc: &mut Document, ids: &[ObjectId]) -> Result<Vec<String>, PdfError> {
    let original_pages: HashSet<_> = doc.get_pages().into_values().collect();
    let selected: HashSet<_> = ids.iter().copied().collect();
    let removed: Vec<_> = original_pages.difference(&selected).copied().collect();
    let mut old_nodes = HashSet::new();
    for &id in &original_pages {
        let mut current = id;
        while let Ok(parent) = doc
            .get_dictionary(current)
            .and_then(|dict| dict.get(b"Parent"))
            .and_then(Object::as_reference)
        {
            if !old_nodes.insert(parent) {
                break;
            }
            current = parent;
        }
    }
    let mut attrs = Vec::new();
    for &id in ids {
        attrs.push(
            [b"MediaBox".as_slice(), b"CropBox", b"Resources", b"Rotate"]
                .iter()
                .map(|key| inherited(doc, id, key))
                .collect::<Result<Vec<_>, _>>()?,
        );
    }
    let root = doc
        .trailer
        .get(b"Root")
        .and_then(Object::as_reference)
        .map_err(PdfError::from)?;
    let pages = doc.add_object(dictionary! { "Type" => "Pages", "Count" => ids.len() as i64, "Kids" => ids.iter().copied().map(Object::Reference).collect::<Vec<_>>() });
    for (&id, attributes) in ids.iter().zip(attrs) {
        let page = doc.get_dictionary_mut(id).map_err(PdfError::from)?;
        for (key, value) in [b"MediaBox".as_slice(), b"CropBox", b"Resources", b"Rotate"]
            .iter()
            .zip(attributes)
        {
            if let Some(value) = value {
                page.set(*key, value);
            }
        }
        page.set("Parent", pages);
    }
    doc.get_dictionary_mut(root)
        .map_err(PdfError::from)?
        .set("Pages", pages);
    let warnings = if removed.is_empty() {
        Vec::new()
    } else {
        crate::page_prune::prune(doc, root, &removed.iter().copied().collect())?
    };

    for id in removed.into_iter().chain(old_nodes) {
        doc.objects.remove(&id);
    }
    doc.prune_objects();
    Ok(warnings)
}
fn selected(doc: &LoadedDocument, pages: &[u32]) -> Result<Vec<ObjectId>, PdfError> {
    let ids = page_ids(doc);
    let mut seen = HashSet::new();
    if pages.is_empty() {
        return Err(usage());
    }
    pages
        .iter()
        .map(|&p| {
            if p == 0 || !seen.insert(p) {
                return Err(usage());
            }
            ids.get((p - 1) as usize).copied().ok_or_else(usage)
        })
        .collect()
}
/// The output of a page operation and any recovery warnings.
#[derive(Debug)]
pub struct PageOutput<T> {
    /// Serialized PDF output, or a collection of serialized PDFs for split operations.
    pub output: T,
    /// Recoverable problems encountered while pruning page-associated data.
    pub warnings: Vec<String>,
}

pub fn extract_pages_with_warnings(
    mut doc: LoadedDocument,
    pages: &[u32],
    limits: &Limits,
) -> Result<PageOutput<Vec<u8>>, PdfError> {
    plain(&doc)?;
    let ids = selected(&doc, pages)?;
    let warnings = flatten(&mut doc.doc, &ids)?;
    Ok(PageOutput {
        output: save_bounded(&mut doc.doc, limits)?,
        warnings,
    })
}

pub fn extract_pages(
    doc: LoadedDocument,
    pages: &[u32],
    limits: &Limits,
) -> Result<Vec<u8>, PdfError> {
    Ok(extract_pages_with_warnings(doc, pages, limits)?.output)
}

pub fn delete_pages_with_warnings(
    doc: LoadedDocument,
    pages: &[u32],
    limits: &Limits,
) -> Result<PageOutput<Vec<u8>>, PdfError> {
    plain(&doc)?;
    selected(&doc, pages)?;
    let deleted: HashSet<_> = pages.iter().copied().collect();
    let keep: Vec<_> = (1..=page_ids(&doc).len() as u32)
        .filter(|p| !deleted.contains(p))
        .collect();
    if keep.is_empty() {
        return Err(usage());
    }
    extract_pages_with_warnings(doc, &keep, limits)
}

pub fn delete_pages(
    doc: LoadedDocument,
    pages: &[u32],
    limits: &Limits,
) -> Result<Vec<u8>, PdfError> {
    Ok(delete_pages_with_warnings(doc, pages, limits)?.output)
}

pub fn reorder(
    doc: LoadedDocument,
    permutation: &[u32],
    limits: &Limits,
) -> Result<Vec<u8>, PdfError> {
    if permutation.len() != page_ids(&doc).len() {
        return Err(usage());
    }
    extract_pages(doc, permutation, limits)
}
pub fn rotate(
    mut doc: LoadedDocument,
    pages: &[u32],
    degrees: i32,
    limits: &Limits,
) -> Result<Vec<u8>, PdfError> {
    plain(&doc)?;
    if ![90, 180, 270, -90].contains(&degrees) {
        return Err(usage());
    }
    let selected = selected(&doc, pages)?;
    for id in selected {
        let old = inherited(&doc.doc, id, b"Rotate")?
            .map(|v| v.as_i64())
            .transpose()
            .map_err(PdfError::from)?
            .unwrap_or(0);
        doc.doc
            .get_dictionary_mut(id)
            .map_err(PdfError::from)?
            .set("Rotate", (old + i64::from(degrees)).rem_euclid(360));
    }
    doc.doc.prune_objects();
    save_bounded(&mut doc.doc, limits)
}
pub fn split_ranges_with_warnings(
    doc: LoadedDocument,
    ranges: Vec<Vec<u32>>,
    limits: &Limits,
) -> Result<PageOutput<Vec<Vec<u8>>>, PdfError> {
    plain(&doc)?;
    if ranges.len() as u64 > limits.max_extracted_files {
        return Err(crate::limit());
    }
    let mut output = Vec::with_capacity(ranges.len());
    let mut warnings = Vec::new();
    for range in &ranges {
        let result = extract_pages_with_warnings(
            LoadedDocument {
                doc: doc.doc.clone(),
                encrypted: doc.encrypted,
                input_len: doc.input_len,
            },
            range,
            limits,
        )?;
        output.push(result.output);
        warnings.extend(result.warnings);
    }
    Ok(PageOutput { output, warnings })
}

pub fn split_ranges(
    doc: LoadedDocument,
    ranges: Vec<Vec<u32>>,
    limits: &Limits,
) -> Result<Vec<Vec<u8>>, PdfError> {
    Ok(split_ranges_with_warnings(doc, ranges, limits)?.output)
}

pub fn split_each_with_warnings(
    doc: LoadedDocument,
    limits: &Limits,
) -> Result<PageOutput<Vec<Vec<u8>>>, PdfError> {
    let n = page_ids(&doc).len();
    if n as u64 > limits.max_extracted_files {
        return Err(crate::limit());
    }
    split_ranges_with_warnings(doc, (1..=n as u32).map(|p| vec![p]).collect(), limits)
}

pub fn split_each(doc: LoadedDocument, limits: &Limits) -> Result<Vec<Vec<u8>>, PdfError> {
    Ok(split_each_with_warnings(doc, limits)?.output)
}
