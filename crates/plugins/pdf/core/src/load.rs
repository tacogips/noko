use crate::{
    error::{ErrorKind, PdfError},
    limits::Limits,
};
use lopdf::{Document, LoadOptions, ObjectId, Stream};
use std::collections::HashSet;

#[derive(Debug)]
pub struct LoadedDocument {
    pub doc: Document,
    pub encrypted: bool,
    pub input_len: u64,
}
fn invalid() -> PdfError {
    PdfError::new(ErrorKind::InvalidPdf, "invalid PDF page tree")
}
fn exceeded() -> PdfError {
    PdfError::new(ErrorKind::LimitExceeded, "PDF limit exceeded")
}
fn walk(doc: &Document, max_pages: u64) -> Result<Vec<ObjectId>, PdfError> {
    let root = doc
        .trailer
        .get(b"Root")
        .map_err(|_| invalid())?
        .as_reference()
        .map_err(|_| invalid())?;
    let catalog = doc
        .get_object(root)
        .map_err(|_| invalid())?
        .as_dict()
        .map_err(|_| invalid())?;
    let pages = catalog
        .get(b"Pages")
        .map_err(|_| invalid())?
        .as_reference()
        .map_err(|_| invalid())?;
    let mut stack = vec![(pages, 0_u8)];
    let mut visited = HashSet::new();
    let mut output = Vec::new();
    while let Some((id, depth)) = stack.pop() {
        if depth > 64 || !visited.insert(id) {
            return Err(invalid());
        }
        let dict = doc
            .get_object(id)
            .map_err(|_| invalid())?
            .as_dict()
            .map_err(|_| invalid())?;
        let node_type = match dict.get(b"Type") {
            Ok(value) => value.as_name().map_err(|_| invalid())?,
            Err(_) if dict.has(b"Kids") => b"Pages".as_slice(),
            Err(_) => b"Page".as_slice(),
        };
        match Some(node_type) {
            Some(b"Page") => {
                output.push(id);
                if output.len() as u64 > max_pages {
                    return Err(exceeded());
                }
            }
            Some(b"Pages") => {
                if let Ok(count) = dict.get(b"Count") {
                    let count = count.as_i64().map_err(|_| invalid())?;
                    if count < 0 {
                        return Err(invalid());
                    }
                    if count as u64 > max_pages {
                        return Err(exceeded());
                    }
                }
                let kids = dict
                    .get(b"Kids")
                    .map_err(|_| invalid())?
                    .as_array()
                    .map_err(|_| invalid())?;
                for kid in kids.iter().rev() {
                    stack.push((kid.as_reference().map_err(|_| invalid())?, depth + 1));
                }
            }
            _ => return Err(invalid()),
        }
    }
    Ok(output)
}

// lopdf's page helpers require explicit types even though the page tree walker
// accepts the common omission. Normalize only nodes whose types were omitted.
fn normalize_page_types(doc: &mut Document) -> Result<(), PdfError> {
    let root = doc
        .trailer
        .get(b"Root")
        .map_err(|_| invalid())?
        .as_reference()
        .map_err(|_| invalid())?;
    let pages = doc
        .get_object(root)
        .map_err(|_| invalid())?
        .as_dict()
        .map_err(|_| invalid())?
        .get(b"Pages")
        .map_err(|_| invalid())?
        .as_reference()
        .map_err(|_| invalid())?;
    let mut stack = vec![pages];
    while let Some(id) = stack.pop() {
        let dict = doc
            .get_object_mut(id)
            .map_err(|_| invalid())?
            .as_dict_mut()
            .map_err(|_| invalid())?;
        let is_branch = match dict.get(b"Type") {
            Ok(value) => value.as_name().map_err(|_| invalid())? == b"Pages",
            Err(_) => {
                let branch = dict.has(b"Kids");
                dict.set(
                    "Type",
                    lopdf::Object::Name(if branch {
                        b"Pages".to_vec()
                    } else {
                        b"Page".to_vec()
                    }),
                );
                branch
            }
        };
        if is_branch {
            for child in dict
                .get(b"Kids")
                .map_err(|_| invalid())?
                .as_array()
                .map_err(|_| invalid())?
            {
                stack.push(child.as_reference().map_err(|_| invalid())?);
            }
        }
    }
    Ok(())
}
pub fn load_document(
    bytes: &[u8],
    limits: &Limits,
    password: Option<&str>,
    repair: bool,
) -> Result<LoadedDocument, PdfError> {
    if bytes.len() as u64 > limits.max_input_bytes {
        return Err(exceeded());
    }
    if !bytes[..bytes.len().min(1024)]
        .windows(5)
        .any(|window| window == b"%PDF-")
    {
        return Err(PdfError::new(ErrorKind::InvalidPdf, "missing PDF header"));
    }
    let options = LoadOptions {
        strict: false,
        max_decompressed_size: Some(usize::try_from(limits.max_stream_bytes).unwrap_or(usize::MAX)),
        password: None,
        force_reconstruct: repair,
        ..Default::default()
    };
    let initial =
        Document::load_mem_with_options(bytes, options.clone()).map_err(PdfError::from)?;
    let unsupported = initial
        .encryption_state
        .as_ref()
        .is_some_and(|state| state.version() == 1 || state.revision() == 5)
        || initial
            .trailer
            .get(b"Encrypt")
            .ok()
            .and_then(|entry| match entry {
                lopdf::Object::Reference(id) => initial.get_object(*id).ok(),
                other => Some(other),
            })
            .and_then(|object| object.as_dict().ok())
            .is_some_and(|dict| {
                dict.get(b"V").ok().and_then(|v| v.as_i64().ok()) == Some(1)
                    || dict.get(b"R").ok().and_then(|v| v.as_i64().ok()) == Some(5)
            });
    if unsupported {
        return Err(PdfError::new(
            ErrorKind::Unsupported,
            "unsupported encryption",
        ));
    }
    let mut doc = if password.is_some() && initial.trailer.has(b"Encrypt") {
        let mut options = options;
        options.password = password.map(str::to_owned);
        Document::load_mem_with_options(bytes, options).map_err(|e| {
            let mut err = PdfError::from(e);
            if password.is_none() && err.kind == ErrorKind::WrongPassword {
                err.kind = ErrorKind::PasswordRequired;
                err.message = "password required".into();
            }
            err
        })?
    } else {
        initial
    };
    let encrypted = doc.was_encrypted() || doc.trailer.has(b"Encrypt");
    if doc.trailer.has(b"Encrypt") && !doc.was_encrypted() {
        return Err(PdfError::new(
            ErrorKind::PasswordRequired,
            "password required",
        ));
    }
    if !repair
        && doc
            .xref_recovery
            .is_some_and(|recovery| recovery != lopdf::xref::XrefRecovery::OffsetCorrected)
    {
        return Err(PdfError::new(
            ErrorKind::InvalidPdf,
            "PDF cross-reference requires repair",
        ));
    }
    if doc.objects.len() as u64 > limits.max_objects {
        return Err(exceeded());
    }
    walk(&doc, limits.max_pages)?;
    normalize_page_types(&mut doc)?;
    Ok(LoadedDocument {
        doc,
        encrypted,
        input_len: bytes.len() as u64,
    })
}
/// Return pages in tree order. The document must have been validated by
/// `load_document` and its page tree must not have been modified since loading.
pub fn page_ids(doc: &LoadedDocument) -> Vec<ObjectId> {
    walk(&doc.doc, u64::MAX).unwrap_or_default()
}
#[derive(Debug, Clone)]
pub struct Budget {
    pub remaining: u64,
    pub max_stream_bytes: u64,
}
impl Budget {
    pub fn new(limits: &Limits) -> Self {
        Self {
            remaining: limits.max_total_decompressed_bytes,
            max_stream_bytes: limits.max_stream_bytes,
        }
    }
}
pub fn decode_stream_limited(stream: &Stream, budget: &mut Budget) -> Result<Vec<u8>, PdfError> {
    let limit =
        usize::try_from(budget.remaining.min(budget.max_stream_bytes)).unwrap_or(usize::MAX);
    let bytes = if stream.dict.get(b"Filter").is_err() {
        if stream.content.len() > limit {
            return Err(exceeded());
        }
        stream.content.clone()
    } else {
        stream
            .decompressed_content_with_limit(limit)
            .map_err(PdfError::from)?
    };
    budget.remaining -= bytes.len() as u64;
    Ok(bytes)
}
