use noko_plugin_pdf_cli::{Context, SupervisorMode};
use noko_plugin_pdf_core::synth;
fn run(ctx: &Context, args: &[&str]) -> serde_json::Value {
    let args = args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
    let response = noko_plugin_pdf_cli_full::dispatch(&args, ctx);
    let v: serde_json::Value = serde_json::from_str(&response.output).unwrap();
    assert_eq!(response.exit_code, 0, "{args:?}: {v}");
    v
}
#[test]
fn writes_and_preserves_input() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("first.pdf"), synth::simple(1, "first page")).unwrap();
    std::fs::write(
        dir.path().join("second.pdf"),
        synth::simple(1, "second page"),
    )
    .unwrap();
    std::fs::write(dir.path().join("password"), b"secret\n").unwrap();
    std::fs::create_dir(dir.path().join("out")).unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    };
    run(
        &ctx,
        &["merge", "first.pdf", "second.pdf", "--output", "a.pdf"],
    );
    let original = std::fs::read(dir.path().join("a.pdf")).unwrap();
    let cases: &[&[&str]] = &[
        &["merge", "a.pdf", "a.pdf", "--output", "merge.pdf"],
        &["split", "a.pdf", "--each-page", "--output-dir", "out"],
        &[
            "extract-pages",
            "a.pdf",
            "--pages",
            "1",
            "--output",
            "extract.pdf",
        ],
        &[
            "delete-pages",
            "a.pdf",
            "--pages",
            "1",
            "--output",
            "delete.pdf",
        ],
        &[
            "reorder",
            "a.pdf",
            "--order",
            "2,1",
            "--output",
            "reorder.pdf",
        ],
        &[
            "rotate",
            "a.pdf",
            "--pages",
            "1",
            "--degrees",
            "90",
            "--output",
            "rotate.pdf",
        ],
        &[
            "set-metadata",
            "a.pdf",
            "--title",
            "Title",
            "--output",
            "meta.pdf",
        ],
        &[
            "set-metadata",
            "meta.pdf",
            "--clear-metadata",
            "--output",
            "clear.pdf",
        ],
        &["optimize", "a.pdf", "--output", "optimized.pdf"],
        &[
            "encrypt",
            "a.pdf",
            "--user-password-file",
            "password",
            "--output",
            "encrypted.pdf",
        ],
    ];
    for args in cases {
        run(&ctx, args);
        assert_eq!(std::fs::read(dir.path().join("a.pdf")).unwrap(), original);
    }
    for (file, count) in [
        ("merge.pdf", 4),
        ("out/part-1.pdf", 1),
        ("out/part-2.pdf", 1),
        ("extract.pdf", 1),
        ("delete.pdf", 1),
        ("optimized.pdf", 2),
    ] {
        assert_eq!(
            run(&ctx, &["info", file])["result"]["pageCount"],
            count,
            "{file}"
        );
    }
    let reordered = run(&ctx, &["text", "reorder.pdf"]);
    assert!(
        reordered["result"]["pages"][0]["text"]
            .as_str()
            .unwrap()
            .contains("second page")
    );
    assert_eq!(
        run(&ctx, &["pages", "rotate.pdf"])["result"][0]["rotate"],
        90
    );
    assert_eq!(
        run(&ctx, &["info", "meta.pdf"])["result"]["info"]["Title"],
        "Title"
    );
    let cleared = std::fs::read(dir.path().join("clear.pdf")).unwrap();
    let cleared =
        noko_plugin_pdf_core::load::load_document(&cleared, &Default::default(), None, false)
            .unwrap();
    assert!(cleared.doc.trailer.get(b"Info").is_err());
    let args = ["info", "encrypted.pdf"].map(str::to_owned);
    let encrypted = noko_plugin_pdf_cli_full::dispatch(&args, &ctx);
    assert_eq!(encrypted.exit_code, 6);
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&encrypted.output).unwrap()["error"]["kind"],
        "passwordRequired"
    );
    run(
        &ctx,
        &[
            "decrypt",
            "encrypted.pdf",
            "--password-file",
            "password",
            "--output",
            "decrypted.pdf",
        ],
    );
    assert_eq!(
        run(&ctx, &["info", "decrypted.pdf"])["result"]["encrypted"],
        false
    );
    assert_eq!(std::fs::read(dir.path().join("a.pdf")).unwrap(), original);
    let before: std::collections::BTreeSet<_> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    run(
        &ctx,
        &[
            "rotate",
            "a.pdf",
            "--pages",
            "1",
            "--degrees",
            "90",
            "--in-place",
        ],
    );
    assert_ne!(std::fs::read(dir.path().join("a.pdf")).unwrap(), original);
    let after: std::collections::BTreeSet<_> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    assert_eq!(before, after, "in-place rotation left a temporary file");
}
#[test]
fn output_policy_rejects_alias_and_conflicting_in_place() {
    let dir = tempfile::tempdir().unwrap();
    let original = synth::simple(1, "hello");
    std::fs::write(dir.path().join("a.pdf"), &original).unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    };
    for args in [
        vec![
            "rotate",
            "a.pdf",
            "--pages",
            "1",
            "--degrees",
            "90",
            "--output",
            "a.pdf",
            "--force",
        ],
        vec![
            "rotate",
            "a.pdf",
            "--pages",
            "1",
            "--degrees",
            "90",
            "--output",
            "other.pdf",
            "--in-place",
        ],
    ] {
        let args = args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
        let r = noko_plugin_pdf_cli_full::dispatch(&args, &ctx);
        let v: serde_json::Value = serde_json::from_str(&r.output).unwrap();
        assert_eq!(v["error"]["kind"], "policyDenied");
        assert_eq!(std::fs::read(dir.path().join("a.pdf")).unwrap(), original);
        assert!(!dir.path().join("other.pdf").exists());
    }
}
#[test]
fn merge_rejects_excess_inputs_before_opening() {
    let dir = tempfile::tempdir().unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    };
    let mut args = vec!["merge".to_owned()];
    args.extend((0..65).map(|n| format!("missing-{n}.pdf")));
    args.extend(["--output".to_owned(), "result.pdf".to_owned()]);
    let response = noko_plugin_pdf_cli_full::dispatch(&args, &ctx);
    let value: serde_json::Value = serde_json::from_str(&response.output).unwrap();
    assert_eq!(value["error"]["kind"], "usage");
    assert!(!dir.path().join("result.pdf").exists());
}
#[test]
fn encrypt_reads_bounded_password_files_and_documented_algorithm() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::simple(1, "hello")).unwrap();
    std::fs::write(dir.path().join("user"), b"secret\n").unwrap();
    std::fs::write(dir.path().join("owner"), b"owner\n").unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    };
    run(
        &ctx,
        &[
            "encrypt",
            "a.pdf",
            "--algorithm",
            "aes-256",
            "--user-password-file",
            "user",
            "--owner-password-file",
            "owner",
            "--output",
            "encrypted.pdf",
        ],
    );
    run(
        &ctx,
        &[
            "decrypt",
            "encrypted.pdf",
            "--password-file",
            "user",
            "--output",
            "plain.pdf",
        ],
    );
    std::fs::write(dir.path().join("large"), vec![b'x'; 4097]).unwrap();
    let args = [
        "encrypt",
        "a.pdf",
        "--user-password-file",
        "large",
        "--output",
        "bad.pdf",
    ]
    .map(str::to_owned);
    let response = noko_plugin_pdf_cli_full::dispatch(&args, &ctx);
    let value: serde_json::Value = serde_json::from_str(&response.output).unwrap();
    assert_eq!(value["error"]["kind"], "limitExceeded");
    assert!(!dir.path().join("bad.pdf").exists());
}
