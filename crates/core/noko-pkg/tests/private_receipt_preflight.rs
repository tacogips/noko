#![cfg(unix)]

use std::{
    collections::BTreeSet,
    fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::Path,
};

use noko_pkg::{
    materialize,
    package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
    skills::SkillScope,
};

#[test]
fn rejected_removal_does_not_block_an_unrelated_package_removal() {
    rejected_receipt_keeps_store_usable(false);
}

#[test]
fn rejected_overwrite_does_not_block_an_unrelated_package_removal() {
    rejected_receipt_keeps_store_usable(true);
}

fn rejected_receipt_keeps_store_usable(overwrite: bool) {
    let temporary = tempfile::tempdir().unwrap();
    let base = temporary.path().canonicalize().unwrap();
    let scope = base.join(".noko");
    let admin = base.join("admin");
    fs::create_dir(&admin).unwrap();
    fs::create_dir_all(scope.join("packages")).unwrap();
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope.clone(), admin.clone()),
        SkillScope::Project {
            working_directory: &base,
        },
    );
    for (name, version, directory, payload) in [
        ("first", "1.0.0", "first-source", b"first bytes".as_slice()),
        (
            "second",
            "1.0.0",
            "second-source",
            b"second bytes".as_slice(),
        ),
        (
            "first",
            "2.0.0",
            "first-update",
            b"updated bytes".as_slice(),
        ),
    ] {
        let path = base.join(directory);
        fs::create_dir(&path).unwrap();
        fs::write(
            path.join("noko-plugin.toml"),
            format!("id = \"{name}\"\nname = \"{name}\"\nversion = \"{version}\"\n"),
        )
        .unwrap();
        fs::write(path.join("payload"), payload).unwrap();
    }
    let first = materialize::source(&base.join("first-source"), &base, None).unwrap();
    let second = materialize::source(&base.join("second-source"), &base, None).unwrap();
    let sources = [&first, &second].map(|materialized| InstallSource {
        materialized,
        expected_digest: materialized.inspection().digest(),
        branch: None,
    });
    store
        .install(&sources, OperationOptions::default(), |_| false)
        .unwrap();

    let packages = scope.join("packages");
    let admissions = packages.join(".pkg-admissions");
    let receipt = admissions.join("first.json");
    fs::set_permissions(&receipt, fs::Permissions::from_mode(0o400)).unwrap();
    let first_path = packages.join("first");
    let second_path = packages.join("second");
    let first_payload = first_path.join("payload");
    let second_payload = second_path.join("payload");
    let other_receipt = admissions.join("second.json");
    let lock = admin.join("noko-lock.json");
    let tracked = [
        &first_path,
        &first_payload,
        &receipt,
        &second_path,
        &second_payload,
        &other_receipt,
        &lock,
    ];
    let before = tracked.map(|path| evidence(path));
    let package_entries = names(&packages);
    let admin_entries = names(&admin);
    let admission_entries = names(&admissions);

    let result = if overwrite {
        let materialized = materialize::source(&base.join("first-update"), &base, None).unwrap();
        let replacement = InstallSource {
            materialized: &materialized,
            expected_digest: materialized.inspection().digest(),
            branch: None,
        };
        store.update(
            "first",
            &[replacement],
            OperationOptions {
                overwrite: true,
                ..OperationOptions::default()
            },
            |_| false,
        )
    } else {
        store.remove("first")
    };
    assert!(result.is_err(), "accepted a receipt with mode 0400");
    assert_eq!(tracked.map(|path| evidence(path)), before);

    let removed = store
        .remove("second")
        .expect("receipt rejection must not block unrelated operations");
    assert_eq!(removed.lock.packages.len(), 1);
    assert!(removed.lock.packages.contains_key("first"));
    assert_eq!(evidence(&first_path), before[0]);
    assert_eq!(evidence(&first_payload), before[1]);
    assert_eq!(evidence(&receipt), before[2]);

    assert_eq!(
        names(&packages),
        package_entries
            .into_iter()
            .filter(|name| name != "second")
            .collect()
    );
    assert_eq!(names(&admin), admin_entries);
    assert_eq!(
        names(&admissions),
        admission_entries
            .into_iter()
            .filter(|name| name != "second.json")
            .collect()
    );
}

fn evidence(path: &Path) -> (u64, u64, u32, Option<Vec<u8>>) {
    let metadata = fs::metadata(path).unwrap();
    (
        metadata.dev(),
        metadata.ino(),
        metadata.mode(),
        metadata.is_file().then(|| fs::read(path).unwrap()),
    )
}

fn names(path: &Path) -> BTreeSet<String> {
    fs::read_dir(path)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect()
}
