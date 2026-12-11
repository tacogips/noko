use std::{error::Error, fs, path::PathBuf};

use noko_plugin_pdf_core::synth;

fn main() -> Result<(), Box<dyn Error>> {
    let output = PathBuf::from(
        std::env::args_os()
            .nth(1)
            .ok_or("expected output directory")?,
    );
    fs::create_dir_all(&output)?;
    let fixtures = [
        ("sample.pdf", synth::simple(2, "sample")),
        ("encrypted.pdf", synth::encrypted_aes256("noko-test")),
        ("bomb.pdf", synth::flate_bomb(2 * 1024 * 1024)),
        ("truncated.pdf", synth::truncated_xref()),
        ("cycle.pdf", synth::pages_cycle()),
        ("huge-count.pdf", synth::huge_declared_count()),
        (
            "attachment-traversal.pdf",
            synth::with_attachment("../../etc/passwd", b"fixture"),
        ),
    ];
    for (name, bytes) in fixtures {
        fs::write(output.join(name), bytes)?;
    }
    Ok(())
}
