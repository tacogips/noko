//! Workflow package metadata and pinned root-manifest selection.

use crate::{
    error::{DecodeError, elements, object_keys, strict_json},
    legacy_md5::verify_legacy_md5,
    plugin_manifest::PluginManifest,
};
use noko_fsafe::{FsafeError, Root};
use noko_registry::{IntegrityStatus, PackageManifestView, WorkflowEntry};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
    sync::OnceLock,
};

pub(crate) const NOKO_MANIFEST: &str = "noko-package.json";
pub(crate) const RIELA_MANIFEST: &str = "riela-package.json";
pub(crate) const PLUGIN_MANIFEST: &str = "noko-plugin.toml";
pub(crate) const MANIFEST_LIMIT: u64 = 16 * 1024 * 1024;
pub const INTEGRITY_FORMAT: &str = "noko-pkg-sha256-v1";

/// A workflow manifest's declared kind, with legacy node-addon normalized on input.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "kebab-case")]
pub enum PackageKind {
    #[default]
    Workflow,
    #[serde(alias = "node-addon")]
    Plugin,
}

/// Strictly decoded workflow manifest. Optional fields retain their presence in
/// the canonical metadata, including explicitly empty arrays.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkflowManifest {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default)]
    pub kind: PackageKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub license: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub homepage: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repository: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub registry: Option<String>,
    #[serde(alias = "minimumRielaVersion", skip_serializing_if = "Option::is_none")]
    pub min_noko_version: Option<String>,
    #[serde(
        default,
        deserialize_with = "deserialize_tags",
        skip_serializing_if = "Option::is_none"
    )]
    pub tags: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub authors: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub examples: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub backends: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workflow: Option<WorkflowSelection>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workflows: Option<Vec<WorkflowSelection>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workflow_directory: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skill_directory: Option<String>,
    #[serde(alias = "addons", skip_serializing_if = "Option::is_none")]
    pub plugins: Option<Vec<LegacyPlugin>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skills: Option<Vec<Skill>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dependencies: Option<Vec<Dependency>>,
    #[serde(rename = "loop", skip_serializing_if = "Option::is_none")]
    pub loop_metadata: Option<LoopMetadata>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub environment_variables: Option<Vec<EnvironmentVariable>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub integrity: Option<ManifestIntegrity>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checksum: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checksum_algorithm: Option<String>,
}

/// A relative workflow selection or a legacy display-only workflow entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum WorkflowSelection {
    Path(String),
    Details(Workflow),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Workflow {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub description: String,
    #[serde(
        default,
        deserialize_with = "deserialize_tags",
        skip_serializing_if = "Option::is_none"
    )]
    pub tags: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub backends: Option<Vec<String>>,
}

// Serde's default handles omission. A present field must decode as an array.
fn deserialize_tags<'de, D>(deserializer: D) -> Result<Option<Vec<String>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Vec::deserialize(deserializer).map(Some)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ExecutionKind {
    Declarative,
    Container,
    LocalCommand,
    NativeBundle,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Execution {
    pub kind: ExecutionKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub entrypoint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub containerfile_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image_digest: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub abi_version: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bundle_identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code_signature_requirement: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub runtime_hints: Option<Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Capability {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub required: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_policy: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LegacyPlugin {
    pub name: String,
    pub version: String,
    pub source_path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub execution: Option<Execution>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<Vec<Capability>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_digest: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SkillVendor {
    Codex,
    Claude,
    Cursor,
    Agents,
    Gemini,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Skill {
    pub vendor: SkillVendor,
    pub name: String,
    pub source_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Dependency {
    Name(String),
    Details(DependencyDetails),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DependencyDetails {
    pub package_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub registry: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<PackageKind>,
    #[serde(alias = "addons", skip_serializing_if = "Option::is_none")]
    pub plugins: Option<Vec<DependencyPlugin>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DependencyPlugin {
    pub name: String,
    pub version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_digest: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub execution_kind: Option<ExecutionKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub abi_version: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bundle_identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dependency_closure_digest: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code_signature_requirement_digest: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_scope: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capability_grant: Option<BTreeMap<String, CapabilityGrant>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub optional: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CapabilityGrant {
    pub allowed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum EnvironmentVariable {
    Name(String),
    Details(EnvironmentDetails),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EnvironmentDetails {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default = "default_required")]
    pub required: bool,
    #[serde(default)]
    pub secret: bool,
}

fn default_required() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LoopMetadata {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub promotion_ready: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage_contract: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub required_mock_scenarios: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_results: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub required_gates: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub required_policies: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minimum_evidence_schema_version: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ManifestIntegrity {
    #[serde(alias = "digestAlgorithm", default = "sha256")]
    pub algorithm: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub format: Option<String>,
    pub digest: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub signatures: Option<Vec<Signature>>,
}

fn sha256() -> String {
    "sha256".into()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Signature {
    pub key_id: String,
    #[serde(default = "ed25519")]
    pub algorithm: String,
    pub signature: String,
}

fn ed25519() -> String {
    "ed25519".into()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ManifestSource {
    Noko,
    Riela,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NativeBundleInspection {
    pub plugin_name: String,
    pub version: String,
    pub source_path: Option<String>,
    pub abi_version: Option<u64>,
    pub bundle_identifier: Option<String>,
    pub cache_status: &'static str,
}

#[derive(Debug, thiserror::Error)]
pub enum ManifestError {
    #[error("DUPLICATE_MANIFEST")]
    DuplicateManifest,
    #[error("INVALID_MANIFEST: {0}")]
    InvalidManifest(String),
    #[error("INVALID_MANIFEST: {0}")]
    Decode(#[from] DecodeError),
    #[error("D20: legacy native-bundle execution is unsupported; migrate to noko-plugin.toml")]
    UnsupportedNativeBundle,
    #[error("filesystem: {0}")]
    Filesystem(#[from] noko_fsafe::FsafeError),
}

fn invalid(message: impl Into<String>) -> ManifestError {
    ManifestError::InvalidManifest(message.into())
}

/// Validate canonical package identifiers without treating them as filesystem paths.
#[must_use]
pub fn valid_package_name(name: &str) -> bool {
    static NAME: OnceLock<regex::Regex> = OnceLock::new();
    NAME.get_or_init(|| {
        regex::Regex::new(r"\A(?:@[a-z0-9][a-z0-9._-]{0,79}/)?[a-z0-9][a-z0-9._-]{0,79}\z")
            .expect("valid package-name pattern")
    })
    .is_match(name)
}

pub(crate) fn valid_sha256(value: &str) -> bool {
    value
        .strip_prefix("sha256:")
        .is_some_and(|hex| valid_hex(hex, 64))
}

fn valid_hex(value: &str, length: usize) -> bool {
    value.len() == length && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn relative_path(value: &str, allow_root: bool) -> Result<&str, ManifestError> {
    if allow_root && value == "." {
        return Ok("");
    }
    if !noko_fsafe::valid_rel(value)
        || value.contains(['\\', ':'])
        || value.chars().any(char::is_control)
    {
        return Err(invalid("unsafe package-relative path"));
    }
    Ok(value)
}

impl WorkflowManifest {
    /// Strictly decode and validate a root manifest.
    pub fn decode(bytes: &[u8], source: ManifestSource) -> Result<Self, ManifestError> {
        let raw = strict_json(bytes)?;
        workflow_keys(&raw)?;
        if source == ManifestSource::Noko
            && let Some(integrity) = raw.get("integrity")
            && integrity.get("algorithm").is_none()
            && integrity.get("digestAlgorithm").is_none()
        {
            return Err(invalid("missing integrity algorithm"));
        }
        let mut manifest: Self =
            serde_json::from_value(raw).map_err(|error| DecodeError::Invalid(error.to_string()))?;
        manifest.validate(source)?;
        if let Some(integrity) = &mut manifest.integrity {
            // A bare Riela digest is over the Riela payload, not a Noko v1 digest:
            // leave its format absent so no consumer can take it for one.
            if valid_sha256(&integrity.digest) {
                integrity.format = Some(INTEGRITY_FORMAT.into());
            }
            integrity.digest.make_ascii_lowercase();
        }
        Ok(manifest)
    }

    fn validate(&self, source: ManifestSource) -> Result<(), ManifestError> {
        if !valid_package_name(&self.name) {
            return Err(invalid("invalid package name"));
        }
        match &self.version {
            Some(version) if version.trim().is_empty() => {
                return Err(invalid("empty package version"));
            }
            None if source == ManifestSource::Noko => {
                return Err(invalid("missing package version"));
            }
            _ => {}
        }
        match &self.integrity {
            Some(integrity)
                if integrity.algorithm == "sha256"
                    && ((valid_sha256(&integrity.digest)
                        && integrity.format.as_deref() == Some(INTEGRITY_FORMAT))
                        || (source == ManifestSource::Riela
                            && integrity.format.is_none()
                            && (valid_sha256(&integrity.digest)
                                || valid_hex(&integrity.digest, 64)))) => {}
            Some(_) => return Err(invalid("invalid integrity")),
            None if source == ManifestSource::Noko => return Err(invalid("missing integrity")),
            None => {}
        }
        match (source, &self.checksum_algorithm, &self.checksum) {
            (_, None, None) => {}
            (ManifestSource::Riela, Some(algorithm), Some(checksum))
                if algorithm == "md5" && valid_hex(checksum, 32) => {}
            _ => return Err(invalid("invalid legacy checksum")),
        }
        for value in [&self.workflow_directory, &self.skill_directory]
            .into_iter()
            .flatten()
        {
            relative_path(value, true)?;
        }
        for selection in self.workflow.iter().chain(self.workflows.iter().flatten()) {
            if let WorkflowSelection::Path(value) = selection {
                relative_path(value, true)?;
            }
        }
        for skill in self.skills.iter().flatten() {
            if skill.name.trim().is_empty() {
                return Err(invalid("empty skill name"));
            }
            relative_path(&skill.source_path, false)?;
        }
        // Riela add-on names are namespaced identifiers and never paths, so only
        // emptiness is rejected for them.
        let valid_pin = |name: &str, version: &str| {
            !version.trim().is_empty()
                && match source {
                    ManifestSource::Noko => valid_package_name(name),
                    ManifestSource::Riela => !name.trim().is_empty(),
                }
        };
        for plugin in self.plugins.iter().flatten() {
            if !valid_pin(&plugin.name, &plugin.version) {
                return Err(invalid("invalid plugin metadata"));
            }
            relative_path(&plugin.source_path, false)?;
            if let Some(execution) = &plugin.execution {
                for path in [&execution.entrypoint, &execution.containerfile_path]
                    .into_iter()
                    .flatten()
                {
                    relative_path(path, false)?;
                }
            }
        }
        for dependency in self.dependencies.iter().flatten() {
            let id = match dependency {
                Dependency::Name(id) => id,
                Dependency::Details(dependency) => {
                    for plugin in dependency.plugins.iter().flatten() {
                        if !valid_pin(&plugin.name, &plugin.version) {
                            return Err(invalid("invalid dependency plugin pin"));
                        }
                    }
                    &dependency.package_id
                }
            };
            if !valid_package_name(id) || *id == self.name {
                return Err(invalid("invalid dependency package ID"));
            }
        }
        if source == ManifestSource::Noko {
            self.require_execution_supported()?;
        }
        Ok(())
    }

    /// Serialize a new workflow manifest without silently emitting legacy integrity.
    pub fn encode_noko(&self) -> Result<Vec<u8>, ManifestError> {
        self.validate(ManifestSource::Noko)?;
        let mut manifest = self.clone();
        if let Some(integrity) = &mut manifest.integrity {
            integrity.digest.make_ascii_lowercase();
        }
        serde_json::to_vec_pretty(&manifest).map_err(|error| invalid(error.to_string()))
    }

    /// Canonical typed metadata excludes only self-referential checksum fields.
    pub fn canonical_metadata(&self) -> Result<Value, serde_json::Error> {
        let mut value = serde_json::to_value(self)?;
        if let Value::Object(map) = &mut value {
            map.remove("integrity");
            map.remove("checksum");
            map.remove("checksumAlgorithm");
        }
        value.sort_all_objects();
        Ok(value)
    }

    /// Report legacy native bundle declarations without inspecting or loading binaries.
    #[must_use]
    pub fn native_bundle_inspections(&self) -> Vec<NativeBundleInspection> {
        let mut inspections = Vec::new();
        for plugin in self.plugins.iter().flatten() {
            if let Some(execution) = &plugin.execution
                && execution.kind == ExecutionKind::NativeBundle
            {
                inspections.push(NativeBundleInspection {
                    plugin_name: plugin.name.clone(),
                    version: plugin.version.clone(),
                    source_path: Some(plugin.source_path.clone()),
                    abi_version: execution.abi_version,
                    bundle_identifier: execution.bundle_identifier.clone(),
                    cache_status: "unsupported_legacy_dlopen",
                });
            }
        }
        for dependency in self.dependencies.iter().flatten() {
            if let Dependency::Details(dependency) = dependency {
                for plugin in dependency.plugins.iter().flatten() {
                    if plugin.execution_kind == Some(ExecutionKind::NativeBundle) {
                        inspections.push(NativeBundleInspection {
                            plugin_name: plugin.name.clone(),
                            version: plugin.version.clone(),
                            source_path: None,
                            abi_version: plugin.abi_version,
                            bundle_identifier: plugin.bundle_identifier.clone(),
                            cache_status: "unsupported_legacy_dlopen",
                        });
                    }
                }
            }
        }
        inspections
    }

    /// Fail closed at the package admission boundary before any native execution.
    pub fn require_execution_supported(&self) -> Result<(), ManifestError> {
        if self.native_bundle_inspections().is_empty() {
            Ok(())
        } else {
            Err(ManifestError::UnsupportedNativeBundle)
        }
    }

    /// Check externally supplied legacy payload bytes without granting v1 verification.
    #[must_use]
    pub fn verify_legacy_payload(&self, source: ManifestSource, payload: &[u8]) -> bool {
        source == ManifestSource::Riela
            && self.integrity.is_none()
            && self.checksum_algorithm.as_deref() == Some("md5")
            && self
                .checksum
                .as_deref()
                .is_some_and(|digest| verify_legacy_md5(payload, digest))
    }
}

fn workflow_keys(value: &Value) -> Result<(), DecodeError> {
    object_keys(
        value,
        "/",
        &[
            "name",
            "version",
            "kind",
            "description",
            "title",
            "license",
            "homepage",
            "repository",
            "registry",
            "minNokoVersion",
            "minimumRielaVersion",
            "tags",
            "authors",
            "examples",
            "backends",
            "workflow",
            "workflows",
            "workflowDirectory",
            "skillDirectory",
            "plugins",
            "addons",
            "skills",
            "dependencies",
            "loop",
            "environmentVariables",
            "integrity",
            "checksum",
            "checksumAlgorithm",
        ],
    )?;
    let choice = |value: &Value, path: &str| {
        object_keys(value, path, &["title", "description", "tags", "backends"])
    };
    if let Some(workflow) = value.get("workflow") {
        choice(workflow, "/workflow")?;
    }
    elements(value, "workflows", "", choice)?;
    for field in ["plugins", "addons"] {
        elements(value, field, "", |entry, path| {
            object_keys(
                entry,
                path,
                &[
                    "name",
                    "version",
                    "sourcePath",
                    "execution",
                    "capabilities",
                    "contentDigest",
                ],
            )?;
            if let Some(execution) = entry.get("execution") {
                object_keys(
                    execution,
                    &format!("{path}/execution"),
                    &[
                        "kind",
                        "entrypoint",
                        "containerfilePath",
                        "image",
                        "imageDigest",
                        "abiVersion",
                        "bundleIdentifier",
                        "codeSignatureRequirement",
                        "runtimeHints",
                    ],
                )?;
            }
            elements(entry, "capabilities", path, |capability, path| {
                object_keys(
                    capability,
                    path,
                    &["name", "required", "scope", "reason", "defaultPolicy"],
                )
            })
        })?;
    }
    elements(value, "skills", "", |entry, path| {
        object_keys(entry, path, &["vendor", "name", "sourcePath"])
    })?;
    elements(value, "dependencies", "", dependency_keys)?;
    elements(value, "environmentVariables", "", |entry, path| {
        object_keys(entry, path, &["name", "description", "required", "secret"])
    })?;
    if let Some(data) = value.get("loop") {
        object_keys(
            data,
            "/loop",
            &[
                "promotionReady",
                "usageContract",
                "requiredMockScenarios",
                "expectedResults",
                "requiredGates",
                "requiredPolicies",
                "minimumEvidenceSchemaVersion",
            ],
        )?;
    }
    if let Some(data) = value.get("integrity") {
        object_keys(
            data,
            "/integrity",
            &[
                "algorithm",
                "digestAlgorithm",
                "format",
                "digest",
                "signatures",
            ],
        )?;
        elements(data, "signatures", "/integrity", |signature, path| {
            object_keys(signature, path, &["keyId", "algorithm", "signature"])
        })?;
    }
    Ok(())
}

fn dependency_keys(value: &Value, path: &str) -> Result<(), DecodeError> {
    object_keys(
        value,
        path,
        &[
            "packageId",
            "registry",
            "branch",
            "kind",
            "plugins",
            "addons",
        ],
    )?;
    for field in ["plugins", "addons"] {
        elements(value, field, path, |plugin, path| {
            object_keys(
                plugin,
                path,
                &[
                    "name",
                    "version",
                    "contentDigest",
                    "executionKind",
                    "abiVersion",
                    "bundleIdentifier",
                    "dependencyClosureDigest",
                    "codeSignatureRequirementDigest",
                    "sourceScope",
                    "capabilityGrant",
                    "optional",
                ],
            )?;
            if let Some(grants) = plugin.get("capabilityGrant").and_then(Value::as_object) {
                for (name, grant) in grants {
                    object_keys(
                        grant,
                        &format!("{path}/capabilityGrant/{name}"),
                        &["allowed", "scope"],
                    )?;
                }
            }
            Ok(())
        })?;
    }
    Ok(())
}

fn read_workflow_manifest<E: From<ManifestError>>(
    noko: bool,
    riela: bool,
    read: &mut impl FnMut(&str) -> Result<Vec<u8>, E>,
) -> Result<Option<(ManifestSource, WorkflowManifest)>, E> {
    let (source, file) = match (noko, riela) {
        (true, true) => return Err(ManifestError::DuplicateManifest.into()),
        (true, false) => (ManifestSource::Noko, NOKO_MANIFEST),
        (false, true) => (ManifestSource::Riela, RIELA_MANIFEST),
        (false, false) => return Ok(None),
    };
    let bytes = read(file)?;
    Ok(Some((source, WorkflowManifest::decode(&bytes, source)?)))
}

fn read_regular(root: &Root, path: &str) -> Result<Vec<u8>, ManifestError> {
    #[cfg(unix)]
    {
        use std::io::Read as _;

        let expected = root.stat_at(path)?;
        if expected.info.size > MANIFEST_LIMIT {
            return Err(FsafeError::TooLarge.into());
        }
        let mut reader = crate::checked_file::CheckedFile::open(root, path, expected)?;
        let mut bytes = vec![0; reader.size() as usize];
        reader
            .file
            .read_exact(&mut bytes)
            .map_err(|source| FsafeError::Io {
                op: "read package manifest",
                path: path.to_owned(),
                source,
            })?;
        reader.verify(root, path)?;
        Ok(bytes)
    }
    #[cfg(not(unix))]
    {
        let _ = (root, path);
        Err(FsafeError::Unsupported.into())
    }
}

/// Read the root workflow manifest, applying the legacy fallback only when absent.
pub fn read_root(path: &Path) -> Result<Option<(ManifestSource, WorkflowManifest)>, ManifestError> {
    let root = Root::open(path, true, None)?;
    let names = root.names_at("")?;
    read_workflow_manifest(
        names.iter().any(|name| name == NOKO_MANIFEST),
        names.iter().any(|name| name == RIELA_MANIFEST),
        &mut |name| read_regular(&root, name),
    )
}

/// The decoded manifests present in one package.
#[derive(Debug)]
pub struct PackageManifests {
    pub workflow: Option<(ManifestSource, WorkflowManifest)>,
    pub plugin: Option<PluginManifest>,
}

impl PackageManifests {
    /// Read both supported manifest kinds through a pinned, read-only directory.
    pub fn read_pinned(root: &Root) -> Result<Self, ManifestError> {
        let names = root.names_at("")?;
        Self::read_with(
            |leaf| names.iter().any(|name| name == leaf),
            |leaf| read_regular(root, leaf),
        )
    }

    pub(crate) fn read_with<E: From<ManifestError>>(
        present: impl Fn(&str) -> bool,
        mut read: impl FnMut(&str) -> Result<Vec<u8>, E>,
    ) -> Result<Self, E> {
        let workflow =
            read_workflow_manifest(present(NOKO_MANIFEST), present(RIELA_MANIFEST), &mut read)?;
        let plugin = if present(PLUGIN_MANIFEST) {
            let bytes = read(PLUGIN_MANIFEST)?;
            let input =
                std::str::from_utf8(&bytes).map_err(|_| invalid("plugin manifest is not UTF-8"))?;
            Some(PluginManifest::decode(input).map_err(ManifestError::from)?)
        } else {
            None
        };
        if workflow.is_none() && plugin.is_none() {
            return Err(invalid("package manifest missing").into());
        }
        Ok(Self { workflow, plugin })
    }

    /// Resolve manifest declarations to their requested package-relative directories.
    pub(crate) fn workflow_paths(&self) -> Result<BTreeSet<PathBuf>, ManifestError> {
        let Some((_, manifest)) = &self.workflow else {
            return Ok(BTreeSet::new());
        };
        if manifest.kind != PackageKind::Workflow {
            return Ok(BTreeSet::new());
        }
        let base = match &manifest.workflow_directory {
            Some(path) => relative_path(path, true)?,
            None => "",
        };
        let mut selected = BTreeSet::new();
        for selection in manifest
            .workflow
            .iter()
            .chain(manifest.workflows.iter().flatten())
        {
            if let WorkflowSelection::Path(path) = selection {
                let path = Path::new(relative_path(path, true)?);
                let directory = if path.file_name().is_some_and(|name| name == "workflow.json") {
                    path.parent()
                        .ok_or_else(|| invalid("invalid workflow selection"))?
                } else {
                    path
                };
                selected.insert(Path::new(base).join(directory));
            }
        }
        if selected.is_empty() {
            selected.insert(PathBuf::from(base));
        }

        Ok(selected)
    }

    pub(crate) fn make_view(
        &self,
        workflows: Vec<WorkflowEntry>,
        integrity: IntegrityStatus,
    ) -> Result<PackageManifestView, ManifestError> {
        if let Some((_, workflow)) = &self.workflow {
            workflow.require_execution_supported()?;
        }
        let kind = match (&self.workflow, &self.plugin) {
            (Some((_, manifest)), Some(_)) if manifest.kind == PackageKind::Workflow => {
                noko_registry::PackageKind::Combined
            }
            (Some((_, manifest)), None) if manifest.kind == PackageKind::Workflow => {
                noko_registry::PackageKind::Workflow
            }
            _ => noko_registry::PackageKind::Plugin,
        };
        let (name, version) = match (&self.workflow, &self.plugin) {
            (Some((_, workflow)), _) => (
                workflow.name.clone(),
                workflow
                    .version
                    .clone()
                    .ok_or_else(|| invalid("package version missing"))?,
            ),
            (None, Some(plugin)) => (plugin.id.clone(), plugin.version.clone()),
            (None, None) => return Err(invalid("package manifest missing")),
        };
        let plugin_actions = self
            .plugin
            .as_ref()
            .map(PluginManifest::action_bindings)
            .transpose()
            .map_err(invalid)?
            .unwrap_or_default();
        Ok(PackageManifestView {
            name,
            version,
            kind,
            workflows,
            integrity,
            plugin_actions,
        })
    }
}
