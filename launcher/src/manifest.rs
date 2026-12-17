use serde::Deserialize;
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

pub const SUPPORTED_SCHEMA_VERSION: u32 = 1;

pub const DEFAULT_HEALTHCHECK_HOST: &str = "127.0.0.1";
pub const DEFAULT_HEALTHCHECK_PORT: u16 = 4000;
pub const DEFAULT_HEALTHCHECK_PATH: &str = "/";
pub const DEFAULT_HEALTHCHECK_TIMEOUT_MS: u64 = 3000;

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct HealthcheckConfig {
    #[serde(default = "default_host")]
    pub host: String,
    #[serde(default = "default_port")]
    pub port: u16,
    #[serde(default = "default_path")]
    pub path: String,
    #[serde(default = "default_timeout_ms")]
    pub timeout_ms: u64,
}

impl Default for HealthcheckConfig {
    fn default() -> Self {
        Self {
            host: default_host(),
            port: default_port(),
            path: default_path(),
            timeout_ms: default_timeout_ms(),
        }
    }
}

fn default_host() -> String {
    DEFAULT_HEALTHCHECK_HOST.to_string()
}

fn default_port() -> u16 {
    DEFAULT_HEALTHCHECK_PORT
}

fn default_path() -> String {
    DEFAULT_HEALTHCHECK_PATH.to_string()
}

fn default_timeout_ms() -> u64 {
    DEFAULT_HEALTHCHECK_TIMEOUT_MS
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Manifest {
    pub schema_version: u32,
    pub release_name: String,
    pub release_vsn: String,
    pub erts_vsn: String,
    #[serde(default)]
    pub pre_start: Vec<String>,
    #[serde(default)]
    pub healthcheck: HealthcheckConfig,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
}

impl Manifest {
    /// Loads and validates `hako.json` if present. Returns `Ok(None)` when the
    /// file does not exist, and `Err(...)` if the file exists but cannot be
    /// read, parsed, or validated.
    pub fn load_optional(path: &Path) -> Result<Option<Self>, String> {
        if !path.exists() {
            return Ok(None);
        }

        let raw = fs::read_to_string(path)
            .map_err(|err| format!("failed to read {}: {}", path.display(), err))?;

        let manifest = Self::parse_str(&raw)
            .map_err(|err| format!("invalid manifest at {}: {}", path.display(), err))?;

        Ok(Some(manifest))
    }

    pub fn parse_str(raw: &str) -> Result<Self, String> {
        let manifest: Manifest =
            serde_json::from_str(raw).map_err(|err| format!("malformed JSON: {}", err))?;

        manifest.validate()?;
        Ok(manifest)
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.schema_version != SUPPORTED_SCHEMA_VERSION {
            return Err(format!(
                "unsupported hako.json schema_version {} (supported: {})",
                self.schema_version, SUPPORTED_SCHEMA_VERSION
            ));
        }

        if self.release_name.trim().is_empty() {
            return Err("manifest field release_name must be non-empty".to_string());
        }

        if self.release_vsn.trim().is_empty() {
            return Err("manifest field release_vsn must be non-empty".to_string());
        }

        if self.erts_vsn.trim().is_empty() {
            return Err("manifest field erts_vsn must be non-empty".to_string());
        }

        for (idx, expr) in self.pre_start.iter().enumerate() {
            if expr.trim().is_empty() {
                return Err(format!("manifest pre_start[{}] must be non-empty", idx));
            }
        }

        if self.healthcheck.host.trim().is_empty()
            || self.healthcheck.host.contains(['\r', '\n', ' '])
        {
            return Err(format!(
                "manifest healthcheck.host is invalid: {:?}",
                self.healthcheck.host
            ));
        }

        if self.healthcheck.port == 0 {
            return Err("manifest healthcheck.port must be in 1..=65535".to_string());
        }

        if !self.healthcheck.path.starts_with('/')
            || self.healthcheck.path.contains(['\r', '\n', ' '])
        {
            return Err(format!(
                "manifest healthcheck.path must start with '/' and contain no whitespace: {:?}",
                self.healthcheck.path
            ));
        }

        if self.healthcheck.timeout_ms == 0 {
            return Err("manifest healthcheck.timeout_ms must be > 0".to_string());
        }

        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_valid_manifest() {
        let json = r#"{
            "schema_version": 1,
            "release_name": "my_app",
            "release_vsn": "0.1.0",
            "erts_vsn": "15.2.7",
            "pre_start": ["MyApp.Release.migrate()"],
            "healthcheck": { "host": "127.0.0.1", "port": 4000, "path": "/health", "timeout_ms": 2500 },
            "env": { "PHX_SERVER": "true" }
        }"#;

        let manifest = Manifest::parse_str(json).expect("valid manifest");
        assert_eq!(manifest.schema_version, 1);
        assert_eq!(manifest.release_name, "my_app");
        assert_eq!(manifest.pre_start, vec!["MyApp.Release.migrate()"]);
        assert_eq!(manifest.healthcheck.path, "/health");
        assert_eq!(manifest.healthcheck.timeout_ms, 2500);
        assert_eq!(
            manifest.env.get("PHX_SERVER").map(String::as_str),
            Some("true")
        );
    }

    #[test]
    fn rejects_unsupported_schema_version() {
        let json = r#"{
            "schema_version": 99,
            "release_name": "my_app",
            "release_vsn": "0.1.0",
            "erts_vsn": "15.2.7"
        }"#;

        let err = Manifest::parse_str(json).unwrap_err();
        assert!(err.contains("schema_version 99"), "unexpected err: {}", err);
    }

    #[test]
    fn rejects_malformed_json() {
        let err = Manifest::parse_str("{not valid json").unwrap_err();
        assert!(err.contains("malformed JSON"), "unexpected err: {}", err);
    }

    #[test]
    fn rejects_invalid_healthcheck_path() {
        let json = r#"{
            "schema_version": 1,
            "release_name": "my_app",
            "release_vsn": "0.1.0",
            "erts_vsn": "15.2.7",
            "healthcheck": { "host": "127.0.0.1", "port": 4000, "path": "health", "timeout_ms": 1000 }
        }"#;

        let err = Manifest::parse_str(json).unwrap_err();
        assert!(err.contains("healthcheck.path"), "unexpected err: {}", err);
    }
}
