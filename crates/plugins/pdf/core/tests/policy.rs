use noko_plugin_pdf_core::{
    error::{ErrorKind, exit_code, kind_name},
    names::{dedupe_names, sanitize_embedded_name},
    policy::{Operation, OutputRequest, Tier, admit, decide_output, operation_is_write},
    selection::{parse_page_selection, parse_permutation},
};

#[test]
fn page_selection_and_permutation() {
    assert_eq!(
        parse_page_selection("3,1-2,2,4-", 5).unwrap(),
        vec![3, 1, 2, 4, 5]
    );
    for spec in ["", "0", "6", "3-2", "1,,2", "-2", "1-6", "1-2-3"] {
        assert_eq!(
            parse_page_selection(spec, 5).unwrap_err().kind,
            ErrorKind::Usage,
            "{spec}"
        );
    }
    assert_eq!(parse_permutation("3,1,2", 3).unwrap(), vec![3, 1, 2]);
    for spec in ["1,2", "1,2,2,3", "1-4"] {
        assert_eq!(
            parse_permutation(spec, 3).unwrap_err().kind,
            ErrorKind::Usage,
            "{spec}"
        );
    }
}

#[test]
fn embedded_names_are_safe_and_unique() {
    for (raw, expected) in [
        ("../../etc/passwd", "passwd"),
        ("C:\\dir\\a:b\0.txt", "ab.txt"),
        (" .hidden. ", "hidden"),
        ("...", "attachment-7.bin"),
        ("", "attachment-7.bin"),
    ] {
        let name = sanitize_embedded_name(raw, 7);
        assert_eq!(name, expected);
        assert!(noko_fsafe::valid_component(name.as_bytes()));
    }
    let long = sanitize_embedded_name(&"a".repeat(200), 1);
    assert_eq!(long.chars().count(), 120);
    assert!(noko_fsafe::valid_component(long.as_bytes()));
    let names = ["file.txt", "file.txt", "file-1.txt", "file.txt"].map(String::from);
    let unique = dedupe_names(&names);
    assert_eq!(unique.len(), names.len());
    let set: std::collections::HashSet<_> = unique.iter().collect();
    assert_eq!(set.len(), unique.len());
    assert!(
        unique
            .iter()
            .all(|n| noko_fsafe::valid_component(n.as_bytes()))
    );
}

#[test]
fn tier_and_output_policies() {
    let reads = [
        Operation::Info,
        Operation::Outline,
        Operation::Text,
        Operation::Pages,
        Operation::Attachments,
        Operation::Images,
        Operation::ExtractAttachments,
        Operation::ExtractImages,
        Operation::Validate,
        Operation::WorkflowRead,
    ];
    let writes = [
        Operation::Merge,
        Operation::Split,
        Operation::ExtractPages,
        Operation::DeletePages,
        Operation::Reorder,
        Operation::Rotate,
        Operation::SetMetadata,
        Operation::Optimize,
        Operation::Decrypt,
        Operation::Encrypt,
        Operation::WorkflowWrite,
    ];
    for op in reads {
        assert!(!operation_is_write(op));
        for plugin in [false, true] {
            assert!(admit(Tier::Reader, op, plugin).is_ok());
            assert!(admit(Tier::Full, op, plugin).is_ok());
        }
    }
    for op in writes {
        assert!(operation_is_write(op));
        for plugin in [false, true] {
            assert_eq!(
                admit(Tier::Reader, op, plugin).unwrap_err().kind,
                ErrorKind::TierDenied
            );
            assert!(admit(Tier::Full, op, plugin).is_ok());
        }
    }
    for bits in 0..64 {
        let r = OutputRequest {
            in_place: bits & 1 != 0,
            in_place_flag: bits & 2 != 0,
            target_exists: bits & 4 != 0,
            force: bits & 8 != 0,
            same_as_input: bits & 16 != 0,
            plugin_mode: bits & 32 != 0,
        };
        let policy_denied =
            (r.in_place && (!r.in_place_flag || r.plugin_mode)) || (r.same_as_input && !r.in_place);
        let result = decide_output(&r);
        if policy_denied {
            assert_eq!(result.unwrap_err().kind, ErrorKind::PolicyDenied);
        } else if r.target_exists && !r.force {
            assert_eq!(result.unwrap_err().kind, ErrorKind::OutputExists);
        } else {
            assert!(result.is_ok());
        }
    }
}

#[test]
fn error_contract_is_stable() {
    for (kind, name, code) in [
        (ErrorKind::Usage, "usage", 2),
        (ErrorKind::PolicyDenied, "policyDenied", 3),
        (ErrorKind::TierDenied, "tierDenied", 3),
        (ErrorKind::OutputExists, "outputExists", 3),
        (ErrorKind::PathEscape, "pathEscape", 3),
        (ErrorKind::InvalidPdf, "invalidPdf", 4),
        (ErrorKind::Unsupported, "unsupported", 4),
        (ErrorKind::LimitExceeded, "limitExceeded", 5),
        (ErrorKind::Timeout, "timeout", 5),
        (ErrorKind::PasswordRequired, "passwordRequired", 6),
        (ErrorKind::WrongPassword, "wrongPassword", 6),
        (ErrorKind::Io, "io", 7),
        (ErrorKind::LibraryPanic, "libraryPanic", 8),
        (ErrorKind::WorkerFailed, "workerFailed", 8),
        (ErrorKind::Internal, "internal", 8),
    ] {
        assert_eq!(kind_name(kind), name);
        assert_eq!(exit_code(kind), code);
    }
}
