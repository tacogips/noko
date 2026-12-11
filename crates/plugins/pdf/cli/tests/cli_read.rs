use noko_plugin_pdf_cli::{Context, Role, SupervisorMode, dispatch};
use noko_plugin_pdf_core::synth;
fn ctx(path: &std::path::Path) -> Context {
    Context {
        working_directory: path.to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    }
}
fn run_code(ctx: &Context, args: &[&str], expected_code: u8) -> serde_json::Value {
    let args = args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
    let response = dispatch(Role::Reader, &args, ctx, None);
    assert_eq!(response.exit_code, expected_code, "{}", response.output);
    serde_json::from_str(&response.output).unwrap()
}
fn run(ctx: &Context, args: &[&str]) -> serde_json::Value {
    run_code(ctx, args, 0)
}
#[test]
fn reads_and_enforces_tier_and_limits() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("input.pdf"), synth::simple(2, "hello")).unwrap();
    let ctx = ctx(dir.path());
    for op in [
        "info",
        "text",
        "pages",
        "outline",
        "attachments",
        "images",
        "validate",
    ] {
        let value = run(&ctx, &[op, "input.pdf"]);
        assert_eq!(value["status"], "ok", "{op}: {value}");
    }
    assert_eq!(run(&ctx, &["info", "input.pdf"])["result"]["pageCount"], 2);
    assert!(
        run(&ctx, &["text", "input.pdf"])["result"]["pages"][0]["text"]
            .as_str()
            .unwrap()
            .contains("hello")
    );
    assert_eq!(
        run(&ctx, &["pages", "input.pdf"])["result"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(
        run(&ctx, &["validate", "input.pdf"])["result"]["valid"],
        true
    );
    assert_eq!(
        run_code(&ctx, &["merge", "missing.pdf"], 3)["error"]["kind"],
        "tierDenied"
    );
    assert_eq!(
        run_code(&ctx, &["info", "--unknown"], 2)["error"]["kind"],
        "usage"
    );
    assert_eq!(
        run_code(&ctx, &["info", "input.pdf", "--password-file"], 2)["error"]["kind"],
        "usage"
    );
    for flag in ["--user-password", "--owner-password"] {
        assert_eq!(
            run_code(&ctx, &["info", "input.pdf", flag, "secret"], 2)["error"]["kind"],
            "usage"
        );
    }
    std::fs::write(
        dir.path().join("encrypted.pdf"),
        synth::encrypted_aes256("secret"),
    )
    .unwrap();
    assert_eq!(
        run_code(&ctx, &["info", "encrypted.pdf"], 6)["error"]["kind"],
        "passwordRequired"
    );
    assert_eq!(
        run_code(&ctx, &["info", "input.pdf", "--max-input-bytes", "1"], 5)["error"]["kind"],
        "limitExceeded"
    );
}
#[test]
fn attachment_names_are_confined_and_existing_output_is_denied() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("out")).unwrap();
    std::fs::write(
        dir.path().join("input.pdf"),
        synth::with_attachment("../../payload.txt", b"hello"),
    )
    .unwrap();
    let ctx = ctx(dir.path());
    assert_eq!(
        run(
            &ctx,
            &["extract-attachments", "input.pdf", "--output-dir", "out"]
        )["status"],
        "ok"
    );
    assert_eq!(
        std::fs::read(dir.path().join("out/payload.txt")).unwrap(),
        b"hello"
    );
    assert!(!dir.path().join("payload.txt").exists());
    assert_eq!(
        run_code(
            &ctx,
            &["extract-attachments", "input.pdf", "--output-dir", "out"],
            3
        )["error"]["kind"],
        "outputExists"
    );
}
#[test]
fn extract_images_and_reject_stream_bomb() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("out")).unwrap();
    std::fs::write(dir.path().join("image.pdf"), synth::with_jpeg_image()).unwrap();
    let ctx = ctx(dir.path());
    assert_eq!(
        run(
            &ctx,
            &["extract-images", "image.pdf", "--output-dir", "out"]
        )["status"],
        "ok"
    );
    assert!(
        std::fs::read_dir(dir.path().join("out"))
            .unwrap()
            .next()
            .is_some()
    );
    std::fs::write(dir.path().join("bomb.pdf"), synth::flate_bomb(100_000)).unwrap();
    assert_eq!(
        run_code(&ctx, &["text", "bomb.pdf", "--max-stream-bytes", "32"], 5)["error"]["kind"],
        "limitExceeded"
    );
    assert_eq!(
        run_code(
            &ctx,
            &[
                "text",
                "bomb.pdf",
                "--max-stream-bytes",
                "4096",
                "--max-decompressed-bytes",
                "1024"
            ],
            5
        )["error"]["kind"],
        "limitExceeded"
    );
}
