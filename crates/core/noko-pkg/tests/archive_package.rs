#![cfg(unix)]

use noko_fsafe::{FileKind, Root};
use noko_pkg::{
    archive::{
        ArchiveError, ArchiveMethod, extract_archive, extract_package_archive, pack_archive,
        pack_archive_with_method, pack_package_archive,
    },
    integrity::{IntegrityError, inspect_package},
    manifest::{INTEGRITY_FORMAT, ManifestError, ManifestSource},
};
use serde_json::json;
use std::{
    collections::BTreeSet,
    fs,
    os::unix::{
        fs::{PermissionsExt, symlink},
        net::UnixListener,
    },
    path::{Path, PathBuf},
};

const WORKFLOW: &[u8] = br#"{"id":"sample","nodes":[]}"#;
const ACTION: &[u8] = b"#!/bin/sh\nexit 0\n";
const CHANGED_ACTION: &[u8] = b"#!/bin/sh\nexit 1\n";
const PLUGIN: &[u8] = br#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
workflow_ids = ["noko/sample"]
host_scopes = ["read"]
"#;
const LEGACY: &[u8] = br#"{
  "name":"fixture","version":"1.0.0","kind":"node-addon",
  "addons":[{
    "name":"example","version":"1","sourcePath":"bin/example.bundle",
    "execution":{"kind":"native-bundle","abiVersion":1}
  }]
}"#;

fn names(path: &Path) -> BTreeSet<String> {
    fs::read_dir(path)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect()
}

fn author_dir(base: &Path, wrapped: bool) -> (PathBuf, PathBuf) {
    let source = base.join("source");
    let package = if wrapped {
        source.join("wrapped")
    } else {
        source.clone()
    };
    fs::create_dir_all(&package).unwrap();
    (source, package)
}

fn write_workflow_manifest(path: &Path, digest: &str) {
    fs::write(
        path.join("noko-package.json"),
        serde_json::to_vec(&json!({
            "name": "fixture",
            "version": "1.0.0",
            "integrity": {"algorithm": "sha256", "format": INTEGRITY_FORMAT, "digest": digest}
        }))
        .unwrap(),
    )
    .unwrap();
}

fn plant_workflow(path: &Path) {
    fs::write(path.join("workflow.json"), WORKFLOW).unwrap();
    write_workflow_manifest(path, &format!("sha256:{}", "0".repeat(64)));
}

fn stamp_workflow(path: &Path) -> String {
    let digest = inspect_package(path).unwrap().digest().to_owned();
    write_workflow_manifest(path, &digest);
    digest
}

fn plant_plugin(path: &Path) {
    fs::write(path.join("noko-plugin.toml"), PLUGIN).unwrap();
    fs::create_dir(path.join("bin")).unwrap();
    let action = path.join("bin/run");
    fs::write(&action, ACTION).unwrap();
    fs::set_permissions(action, fs::Permissions::from_mode(0o755)).unwrap();
}

fn snapshot(path: &Path) -> Vec<(String, u32, Vec<u8>)> {
    Root::open(path, true, None)
        .unwrap()
        .inventory()
        .unwrap()
        .into_iter()
        .map(|entry| {
            let contents = if entry.info.kind == FileKind::Regular {
                fs::read(path.join(&entry.path)).unwrap()
            } else {
                Vec::new()
            };
            (entry.path, entry.info.mode, contents)
        })
        .collect()
}

#[test]
fn package_root_selects_supported_markers_before_publication() {
    for wrapped in [false, true] {
        for (workflow, plugin, legacy) in [
            (true, false, false),
            (false, true, false),
            (true, true, false),
            (false, false, true),
        ] {
            let temp = tempfile::tempdir().unwrap();
            let base = temp.path().canonicalize().unwrap();
            let (source, package) = author_dir(&base, wrapped);
            if workflow {
                plant_workflow(&package);
            }
            if plugin {
                plant_plugin(&package);
            }
            if legacy {
                fs::write(package.join("riela-package.json"), LEGACY).unwrap();
            }
            if workflow {
                stamp_workflow(&package);
            }
            fs::create_dir(source.join("__MACOSX")).unwrap();
            fs::write(source.join("__MACOSX/noise"), b"ignored").unwrap();
            fs::write(source.join(".DS_Store"), b"ignored").unwrap();
            let original = inspect_package(&package).unwrap();

            let archive = base.join("input.zip");
            pack_archive(&source, &archive).unwrap();
            let output = base.join("output");
            let selected = extract_package_archive(&archive, &output).unwrap();
            let expected = if wrapped {
                output.join("wrapped")
            } else {
                output.clone()
            };
            assert_eq!(selected, expected);
            assert!(!output.join("__MACOSX").exists() && !output.join(".DS_Store").exists());
            if wrapped {
                assert_eq!(names(&output), BTreeSet::from(["wrapped".into()]));
            }
            let inspected = inspect_package(&selected).unwrap();
            assert_eq!(inspected.digest(), original.digest());
            assert_eq!(inspected.manifests().plugin.is_some(), plugin);
            assert_eq!(
                inspected
                    .manifests()
                    .workflow
                    .as_ref()
                    .map(|(source, _)| *source),
                if legacy {
                    Some(ManifestSource::Riela)
                } else {
                    workflow.then_some(ManifestSource::Noko)
                }
            );
            if workflow {
                assert_eq!(fs::read(selected.join("workflow.json")).unwrap(), WORKFLOW);
            }
            if plugin {
                assert_eq!(fs::read(selected.join("bin/run")).unwrap(), ACTION);
            }
            if legacy {
                let (_, manifest) = inspected.manifests().workflow.as_ref().unwrap();
                assert_eq!(manifest.native_bundle_inspections().len(), 1);
                assert!(matches!(
                    manifest.require_execution_supported(),
                    Err(ManifestError::UnsupportedNativeBundle)
                ));
            }
        }
    }
}

#[test]
fn package_root_rejects_duplicate_and_malformed_direct_or_wrapped_before_retry() {
    for wrapped in [false, true] {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let (source, package) = author_dir(&base, wrapped);
        plant_workflow(&package);
        stamp_workflow(&package);
        let manifest = package.join("noko-package.json");
        let correct = fs::read(&manifest).unwrap();
        let legacy = package.join("riela-package.json");
        fs::write(&legacy, LEGACY).unwrap();
        let output = base.join("output");

        let duplicate = base.join("duplicate.zip");
        pack_archive(&source, &duplicate).unwrap();
        let entries = names(&base);
        let bytes = fs::read(&duplicate).unwrap();
        assert!(matches!(
            extract_package_archive(&duplicate, &output),
            Err(ArchiveError::Package(IntegrityError::Manifest(
                ManifestError::DuplicateManifest
            )))
        ));
        assert_eq!(names(&base), entries);
        assert_eq!(fs::read(&duplicate).unwrap(), bytes);

        fs::remove_file(legacy).unwrap();
        fs::write(&manifest, br#"{"version":"1.0.0","unexpected":1}"#).unwrap();
        let malformed = base.join("malformed.zip");
        pack_archive(&source, &malformed).unwrap();
        let entries = names(&base);
        let bytes = fs::read(&malformed).unwrap();
        assert!(matches!(
            extract_package_archive(&malformed, &output),
            Err(ArchiveError::Package(IntegrityError::Manifest(_)))
        ));
        assert_eq!(names(&base), entries);
        assert_eq!(fs::read(&malformed).unwrap(), bytes);

        let raw = base.join("raw-output");
        extract_archive(&malformed, &raw).unwrap();
        let raw_root = if wrapped { raw.join("wrapped") } else { raw };
        assert_eq!(
            fs::read(raw_root.join("noko-package.json")).unwrap(),
            fs::read(&manifest).unwrap()
        );

        fs::write(&manifest, &correct).unwrap();
        let fixed = base.join("fixed.zip");
        pack_archive(&source, &fixed).unwrap();
        let selected = extract_package_archive(&fixed, &output).unwrap();
        assert_eq!(
            fs::read(selected.join("noko-package.json")).unwrap(),
            correct
        );
        assert_eq!(fs::read(selected.join("workflow.json")).unwrap(), WORKFLOW);
        assert!(
            names(&base)
                .iter()
                .all(|entry| !entry.starts_with("noko-pkg-stage-"))
        );
    }
}

#[test]
fn checked_package_pack_rejects_stale_combined_and_verifies_corrected_bytes() {
    for method in [ArchiveMethod::Store, ArchiveMethod::Deflate] {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let (source, package) = author_dir(&base, false);
        plant_workflow(&package);
        plant_plugin(&package);
        let trusted = stamp_workflow(&package);
        let action = package.join("bin/run");
        fs::write(&action, CHANGED_ACTION).unwrap();
        let new_digest = inspect_package(&package).unwrap().digest().to_owned();
        assert_ne!(new_digest, trusted);
        let archive = base.join("checked.nokopkg");
        let entries = names(&base);
        let authored = snapshot(&source);

        // The declaration is independently stale, even when external trust
        // describes the changed bytes.
        for expected in [None, Some(trusted.as_str()), Some(new_digest.as_str())] {
            assert!(matches!(
                pack_package_archive(&source, &archive, method, expected),
                Err(ArchiveError::DigestMismatch)
            ));
            assert_eq!(names(&base), entries);
            assert_eq!(snapshot(&source), authored);
        }

        fs::write(&action, ACTION).unwrap();
        let authored = snapshot(&source);
        assert_eq!(
            pack_package_archive(&source, &archive, method, Some(&trusted)).unwrap(),
            trusted
        );
        assert_eq!(snapshot(&source), authored);
        let expected_entries = BTreeSet::from(["checked.nokopkg".into(), "source".into()]);
        assert_eq!(names(&base), expected_entries);
        let selected = extract_package_archive(&archive, &base.join("verified")).unwrap();
        let inspection = inspect_package(&selected).unwrap();
        assert_eq!(inspection.digest(), trusted);
        assert_eq!(inspection.declared_checksum_matches(), Some(true));
        assert!(
            inspection.manifests().workflow.is_some() && inspection.manifests().plugin.is_some()
        );
        assert_eq!(fs::read(selected.join("bin/run")).unwrap(), ACTION);
    }
}

#[test]
fn checked_package_pack_preserves_wrapped_plugin_only_and_rejects_unbound_payload() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let (source, package) = author_dir(&base, true);
    plant_plugin(&package);
    let expected = inspect_package(&package).unwrap().digest().to_owned();
    let archive = base.join("plugin.nokopkg");
    let entries = names(&base);
    let authored = snapshot(&source);
    let stale = format!("sha256:{}", "0".repeat(64));
    assert!(matches!(
        pack_package_archive(&source, &archive, ArchiveMethod::Deflate, Some(&stale)),
        Err(ArchiveError::DigestMismatch)
    ));
    assert_eq!(names(&base), entries);
    assert_eq!(snapshot(&source), authored);
    let script = package.join("bin/run");
    fs::set_permissions(&script, fs::Permissions::from_mode(0o644)).unwrap();
    let authored = snapshot(&source);
    assert!(matches!(
        pack_package_archive(&source, &archive, ArchiveMethod::Deflate, None),
        Err(ArchiveError::UncoveredAction)
    ));
    assert_eq!(names(&base), entries);
    assert_eq!(snapshot(&source), authored);
    fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

    assert_eq!(
        pack_package_archive(&source, &archive, ArchiveMethod::Deflate, None).unwrap(),
        expected
    );
    let selected = extract_package_archive(&archive, &base.join("verified")).unwrap();
    let inspection = inspect_package(&selected).unwrap();
    assert_eq!(inspection.digest(), expected);
    assert!(inspection.manifests().workflow.is_none() && inspection.manifests().plugin.is_some());
    assert_eq!(fs::read(selected.join("noko-plugin.toml")).unwrap(), PLUGIN);
    assert!(!selected.join("noko-package.json").exists());
}

#[test]
fn checked_package_pack_keeps_legacy_archives_read_only() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let (source, package) = author_dir(&base, false);
    fs::write(package.join("riela-package.json"), LEGACY).unwrap();
    let entries = names(&base);
    let authored = snapshot(&source);
    assert!(matches!(
        pack_package_archive(
            &source,
            &base.join("legacy.nokopkg"),
            ArchiveMethod::Store,
            None
        ),
        Err(ArchiveError::LegacyReadOnly)
    ));
    assert_eq!(names(&base), entries);
    assert_eq!(snapshot(&source), authored);
}

fn zip_members(path: &Path) -> BTreeSet<String> {
    let bytes = fs::read(path).unwrap();
    let end = bytes.len() - 22;
    let u16_at = |index| u16::from_le_bytes(bytes[index..index + 2].try_into().unwrap()) as usize;
    let u32_at = |index| u32::from_le_bytes(bytes[index..index + 4].try_into().unwrap()) as usize;
    assert_eq!(&bytes[end..end + 4], b"PK\x05\x06");
    let mut offset = u32_at(end + 16);
    let directory_end = offset + u32_at(end + 12);
    assert_eq!(directory_end, end);
    let mut names = BTreeSet::new();
    for _ in 0..u16_at(end + 10) {
        assert_eq!(&bytes[offset..offset + 4], b"PK\x01\x02");
        let name_len = u16_at(offset + 28);
        let extra_len = u16_at(offset + 30);
        let comment_len = u16_at(offset + 32);
        let start = offset + 46;
        let name = std::str::from_utf8(&bytes[start..start + name_len]).unwrap();
        assert!(names.insert(name.to_owned()), "duplicate member {name}");
        offset = start + name_len + extra_len + comment_len;
    }
    assert_eq!(offset, directory_end);
    names
}

#[test]
fn checked_package_pack_omits_version_control_members_from_both_encodings() {
    for method in [ArchiveMethod::Store, ArchiveMethod::Deflate] {
        for wrapped in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let base = temp.path().canonicalize().unwrap();
            let (source, package) = author_dir(&base, wrapped);
            plant_workflow(&package);
            fs::write(package.join(".gitignore"), b"kept rule\n").unwrap();
            fs::create_dir(package.join("nested")).unwrap();
            fs::write(package.join("nested/payload.txt"), b"kept payload").unwrap();
            let digest = stamp_workflow(&package);

            let mut excluded = vec![
                (package.join(".git/config"), b"analogue config".as_slice()),
                (package.join(".git/objects/fixture"), b"analogue history"),
                (package.join(".hg"), b"analogue hg marker"),
                (package.join(".svn/entries"), b"analogue svn directory"),
                (package.join("nested/.git"), b"analogue git marker"),
                (
                    package.join("nested/.hg/store/fixture"),
                    b"analogue hg history",
                ),
                (package.join("nested/.svn"), b"analogue svn marker"),
            ];
            if wrapped {
                excluded.push((source.join(".git/config"), b"analogue outer config"));
            }
            for (path, bytes) in &excluded {
                fs::create_dir_all(path.parent().unwrap()).unwrap();
                fs::write(path, bytes).unwrap();
            }
            let inspection = inspect_package(&package).unwrap();
            assert_eq!(inspection.digest(), digest);
            assert_eq!(inspection.declared_checksum_matches(), Some(true));

            let authored = snapshot(&source);
            let generic = base.join("generic.zip");
            pack_archive_with_method(&source, &generic, method).unwrap();
            let generic_members = zip_members(&generic);
            for (path, _) in &excluded {
                assert!(
                    generic_members.contains(path.strip_prefix(&source).unwrap().to_str().unwrap())
                );
            }
            let archive = base.join("distribution.nokopkg");
            assert_eq!(
                pack_package_archive(&source, &archive, method, Some(&digest)).unwrap(),
                digest
            );
            let mut expected: BTreeSet<_> = [
                ".gitignore",
                "nested/",
                "nested/payload.txt",
                "noko-package.json",
                "workflow.json",
            ]
            .into_iter()
            .map(|name| {
                if wrapped {
                    format!("wrapped/{name}")
                } else {
                    name.to_owned()
                }
            })
            .collect();
            if wrapped {
                expected.insert("wrapped/".to_owned());
            }
            assert_eq!(zip_members(&archive), expected);
            assert_eq!(snapshot(&source), authored);
            assert_eq!(inspect_package(&package).unwrap().digest(), digest);

            let selected = extract_package_archive(&archive, &base.join("selected")).unwrap();
            assert_eq!(inspect_package(&selected).unwrap().digest(), digest);
            assert_eq!(fs::read(selected.join("workflow.json")).unwrap(), WORKFLOW);
            assert_eq!(
                fs::read(selected.join("nested/payload.txt")).unwrap(),
                b"kept payload"
            );
            assert_eq!(
                fs::read(selected.join(".gitignore")).unwrap(),
                b"kept rule\n"
            );
            assert_eq!(
                names(&base),
                BTreeSet::from([
                    "distribution.nokopkg".into(),
                    "generic.zip".into(),
                    "selected".into(),
                    "source".into()
                ])
            );
        }
    }
}

#[test]
fn checked_package_pack_still_rejects_unsafe_entries_inside_omitted_paths() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let (source, package) = author_dir(&base, false);
    plant_workflow(&package);
    let digest = stamp_workflow(&package);
    let output = base.join("distribution.nokopkg");
    fs::create_dir(package.join(".git")).unwrap();
    let link = package.join(".git/link");
    symlink("../workflow.json", &link).unwrap();
    assert!(matches!(
        pack_package_archive(&source, &output, ArchiveMethod::Store, Some(&digest)),
        Err(ArchiveError::Unsafe(noko_fsafe::FsafeError::Symlink))
    ));
    assert_eq!(fs::read_link(&link).unwrap(), Path::new("../workflow.json"));
    assert_eq!(names(&base), BTreeSet::from(["source".into()]));
    fs::remove_file(link).unwrap();

    fs::create_dir(package.join(".hg")).unwrap();
    let socket_path = package.join(".hg/socket");
    let _socket = UnixListener::bind(&socket_path).unwrap();
    assert!(matches!(
        pack_package_archive(&source, &output, ArchiveMethod::Deflate, Some(&digest)),
        Err(ArchiveError::Unsafe(noko_fsafe::FsafeError::SpecialFile))
    ));
    assert_eq!(
        names(&package.join(".hg")),
        BTreeSet::from(["socket".into()])
    );
    assert_eq!(names(&base), BTreeSet::from(["source".into()]));
    assert_eq!(fs::read(package.join("workflow.json")).unwrap(), WORKFLOW);
}
