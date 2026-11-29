//! The user-initiated update check.
//!
//! This module is the whole of Scribe's update policy. It is called by one
//! menu item, once, when the user presses it: there is no timer, no startup
//! call, no idle check and no prompt. It fetches the manifest, compares the
//! published version with this build's own, and returns a sentence to show.
//! It never downloads, installs or writes anything; the browser is opened at
//! `/download` and the install stays the user's act.

use std::time::Duration;

use serde::Deserialize;

use crate::license::{self, STORE_URL};

/// This build's version, against which the manifest is compared.
pub const CURRENT_VERSION: &str = env!("CARGO_PKG_VERSION");

/// The one page a newer release is pointed at. Opening it is the only action.
pub const DOWNLOAD_URL: &str = "https://myware.org/download";

/// The canonical transport failure from ADR 0004.
const TRANSPORT_FAILURE: &str =
    "Could not reach myware.org. Check your connection and try again.";
/// The canonical timeout failure from ADR 0004.
const TIMEOUT_FAILURE: &str =
    "The store did not answer in time. Check your connection and try again.";

/// What a completed check found. The screen is the only thing that consumes
/// it; nothing is recorded or sent anywhere.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// This build is the published version.
    Latest,
    /// The manifest names a newer version.
    Newer { latest: String },
    /// The request did not get an answer in time.
    TimedOut,
    /// The manifest could not be fetched or read.
    Unreachable,
}

impl Outcome {
    /// Whether the caller should open [`DOWNLOAD_URL`].
    pub fn is_newer(&self) -> bool {
        matches!(self, Outcome::Newer { .. })
    }

    /// The one sentence a check reports, worded as ADR 0007 fixes it.
    pub fn message(&self) -> String {
        match self {
            Outcome::Latest => {
                format!("You're on the latest version ({CURRENT_VERSION}).")
            }
            Outcome::Newer { latest } => format!(
                "{latest} is available (you have {CURRENT_VERSION}). \
                 Download it from myware.org/download."
            ),
            Outcome::TimedOut => TIMEOUT_FAILURE.to_string(),
            Outcome::Unreachable => TRANSPORT_FAILURE.to_string(),
        }
    }
}

#[derive(Deserialize)]
struct Manifest {
    apps: Apps,
}

#[derive(Deserialize)]
struct Apps {
    #[serde(default)]
    scribe: Option<Release>,
}

#[derive(Deserialize)]
struct Release {
    version: String,
}

/// Fetch `/api/releases` and compare `apps.scribe.version` with this build.
///
/// The only caller is the menu item. The 20-second timeout matches redemption
/// so the two network calls in the app fail the same way.
pub fn check() -> Outcome {
    let url = format!("{}/api/releases", STORE_URL.trim_end_matches('/'));
    let response = match ureq::get(&url).timeout(Duration::from_secs(20)).call() {
        Ok(response) => response,
        Err(ureq::Error::Transport(error)) => {
            return if license::is_timeout(&error) {
                Outcome::TimedOut
            } else {
                Outcome::Unreachable
            };
        }
        Err(ureq::Error::Status(_, _)) => return Outcome::Unreachable,
    };

    let text = match response.into_string() {
        Ok(text) => text,
        Err(_) => return Outcome::Unreachable,
    };
    from_manifest(&text)
}

/// Turn a manifest body into an outcome. Split out so the shape can be tested
/// without a network call.
fn from_manifest(text: &str) -> Outcome {
    let Ok(manifest) = serde_json::from_str::<Manifest>(text) else {
        return Outcome::Unreachable;
    };
    let Some(release) = manifest.apps.scribe else {
        return Outcome::Unreachable;
    };
    if is_newer(&release.version, CURRENT_VERSION) {
        Outcome::Newer {
            latest: release.version,
        }
    } else {
        Outcome::Latest
    }
}

/// Whether `latest` is a higher dotted version than `current`.
///
/// Numeric components are compared in order, missing trailing components
/// count as zero, and a pre-release suffix does not make a version newer.
fn is_newer(latest: &str, current: &str) -> bool {
    let latest = version_parts(latest);
    let current = version_parts(current);
    let width = latest.len().max(current.len());
    for index in 0..width {
        let left = latest.get(index).copied().unwrap_or(0);
        let right = current.get(index).copied().unwrap_or(0);
        if left != right {
            return left > right;
        }
    }
    false
}

fn version_parts(text: &str) -> Vec<u64> {
    text.trim()
        .trim_start_matches('v')
        .split('.')
        .map(|part| {
            part.chars()
                .take_while(char::is_ascii_digit)
                .collect::<String>()
                .parse()
                .unwrap_or(0)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const MANIFEST: &str = r#"{
        "apps": {
            "scribe": {
                "version": "99.0.0",
                "artefacts": [
                    { "name": "scribe-linux-x86_64.tar.gz", "url": "/releases/scribe-linux-x86_64.tar.gz", "sha256": "…", "platform": "linux-x86_64" }
                ]
            },
            "voice": { "version": "0.2.0", "artefacts": [] }
        }
    }"#;

    #[test]
    fn a_higher_manifest_version_is_newer() {
        let outcome = from_manifest(MANIFEST);
        assert_eq!(
            outcome,
            Outcome::Newer {
                latest: "99.0.0".to_string()
            }
        );
        assert!(outcome.is_newer());
    }

    #[test]
    fn the_same_version_is_latest() {
        let text = format!(
            r#"{{ "apps": {{ "scribe": {{ "version": "{CURRENT_VERSION}" }} }} }}"#
        );
        assert_eq!(from_manifest(&text), Outcome::Latest);
    }

    #[test]
    fn an_older_manifest_version_is_not_newer() {
        let text = r#"{ "apps": { "scribe": { "version": "0.0.1" } } }"#;
        assert_eq!(from_manifest(text), Outcome::Latest);
    }

    #[test]
    fn a_missing_scribe_entry_is_unreachable() {
        assert_eq!(
            from_manifest(r#"{ "apps": { "voice": { "version": "9.9.9" } } }"#),
            Outcome::Unreachable
        );
    }

    #[test]
    fn malformed_json_is_unreachable() {
        assert_eq!(from_manifest("not json"), Outcome::Unreachable);
    }

    #[test]
    fn versions_compare_numerically_not_lexically() {
        assert!(is_newer("1.10.0", "1.9.0"));
        assert!(!is_newer("1.9.0", "1.10.0"));
        assert!(is_newer("2", "1.99.99"));
        assert!(!is_newer("1.0.0-beta", "1.0.0"));
    }

    #[test]
    fn the_messages_are_the_contract_wording() {
        assert_eq!(
            Outcome::Latest.message(),
            format!("You're on the latest version ({CURRENT_VERSION}).")
        );
        assert_eq!(
            Outcome::Newer {
                latest: "0.3.0".to_string()
            }
            .message(),
            format!(
                "0.3.0 is available (you have {CURRENT_VERSION}). \
                 Download it from myware.org/download."
            )
        );
        assert_eq!(
            Outcome::Unreachable.message(),
            "Could not reach myware.org. Check your connection and try again."
        );
    }
}
