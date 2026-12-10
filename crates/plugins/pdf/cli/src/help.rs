use crate::Role;
pub fn usage(role: Role) -> String {
    let tool = if role == Role::Reader {
        "noko-pdf-reader"
    } else {
        "noko-pdf"
    };
    let mut text = format!(
        "Usage: {tool} [GLOBAL OPTIONS] <OPERATION> [OPTIONS] <INPUT>\n\nRead operations: info, outline, text, pages, attachments, images, extract-attachments, extract-images, validate, workflow-read\n\nGlobal options: --help, --version, --pretty, --repair, --password-file FILE, --password-stdin, --max-input-bytes N, --max-objects N, --max-pages N, --max-stream-bytes N, --max-decompressed-bytes N, --max-output-bytes N, --max-text-bytes N, --max-extracted-files N, --timeout-ms N\n"
    );
    if role == Role::Full {
        text.push_str("\nWrite operations: merge, split, extract-pages, delete-pages, reorder, rotate, set-metadata, clear-metadata, optimize, encrypt, decrypt, workflow-write\nWrite options: --output FILE, --output-dir DIR, --force, --in-place\n");
    }
    text
}
