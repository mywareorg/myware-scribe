#![allow(dead_code)] // The store seam is exercised by the Windows/macOS clients.
//!
//! Free/Pro entitlement: tiers, features, offline grace and the platform
//! store provider seam.
//!
//! A `Provider` implementation supplies the purchased state. A token bought on
//! myware.org is redeemed once, its signed document is verified offline and
//! saved beside the record, and nothing is fetched again. `State` turns that
//! into an effective tier, honouring a 30-day offline grace period for store
//! receipts. A perpetual key never enters that window: its record carries no
//! check time. The Windows/Mac store clients plug in behind [`Provider`]
//! without touching the gating code.

use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use ed25519_dalek::{Signature, VerifyingKey};
use serde::{Deserialize, Serialize};

/// How long a previously verified Pro entitlement survives offline.
pub const GRACE_DAYS: u64 = 30;
/// The single paid product on both stores.
pub const PRODUCT_ID: &str = "pro";

/// The public half of the licence keypair the store signs documents with.
///
/// This is the *public* key and is safe to publish: every binary ships it, and
/// having it is what makes an offline check possible at all. The private half
/// exists only as `LICENCE_PRIVATE_KEY` in the store's `wrangler secret`, and
/// must never appear in this repository.
///
/// It verifies the signed licence documents `myware-store` issues; see that
/// repository's `docs/licensing.md` for the document shape, the signature and
/// what a valid one grants.
///
/// Rotating it is not ordinary config. A new public key means shipping a new
/// build of *both* apps, and revoking the old key in the store; documents
/// already issued keep verifying offline against the key they were issued
/// under and cannot be recalled. That is the property that separates this
/// constant from anything else in this file.
pub const LICENCE_PUBKEY_DEFAULT: &str =
    "11a1ac6317afb8a5fbb53d47933a24b7dac94138b9b76b662ddfd479d6040cb6";

/// True when `text` is empty or only ASCII whitespace.
///
/// A const helper because `str::trim` is not usable in a constant. An override
/// of "" or " " must fail the build, not quietly bake a key that verifies
/// nothing; that is exactly how the keyless build this constant fixes would
/// come back.
const fn is_blank(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b' ' | b'\t' | b'\n' | b'\r' => index += 1,
            _ => return false,
        }
    }
    true
}

/// The key a licence document is signed with: `MYWARE_SCRIBE_LICENCE_PUBKEY`
/// at build time when set, otherwise [`LICENCE_PUBKEY_DEFAULT`].
///
/// The fallback exists so a plain `cargo build` produces a binary that can
/// grant Pro. A release build still sets the variable, so an override wins and
/// a rotator cannot ship a stale committed key by accident.
///
/// This is a `match` and not `option_env!(..).or(Some(default))` because
/// `Option::or` is not a const fn: that spelling fails with E0658
/// (rust-lang/rust#143874). Do not "tidy" it back into `.or(..)`.
///
/// A variable that is set but blank is a build error rather than a silent
/// fallback to the default: an empty CI variable must not look like a build
/// that carries a key.
pub const PUBLIC_KEY: Option<&str> = match option_env!("MYWARE_SCRIBE_LICENCE_PUBKEY") {
    Some(key) if is_blank(key) => panic!(
        "MYWARE_SCRIBE_LICENCE_PUBKEY is set but blank; unset it to use the committed default, or set it to the hex public key"
    ),
    Some(key) => Some(key),
    None => Some(LICENCE_PUBKEY_DEFAULT),
};

/// Where a key is redeemed. Override at build time with `MYWARE_STORE_URL`.
pub const STORE_URL: &str = match option_env!("MYWARE_STORE_URL") {
    Some(url) => url,
    None => "https://myware.org",
};

/// The product named in the signed document.
const APP_ID: &str = "scribe";
/// The line between the signed document and its signature.
const SEAM: &str = "---";

/// Per-user configuration directory shared by the GUI and the CLI.
pub fn config_dir() -> Option<PathBuf> {
    if cfg!(windows) {
        std::env::var("APPDATA")
            .ok()
            .map(|base| PathBuf::from(base).join("myware-scribe"))
    } else {
        let base = std::env::var("XDG_CONFIG_HOME").ok().or_else(|| {
            std::env::var("HOME")
                .ok()
                .map(|home| format!("{home}/.config"))
        })?;
        Some(PathBuf::from(base).join("myware-scribe"))
    }
}

/// Path of the persisted license record.
pub fn license_path() -> Option<PathBuf> {
    config_dir().map(|dir| dir.join("license.json"))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Tier {
    Free,
    Pro,
}

impl Tier {
    pub fn label(self) -> &'static str {
        match self {
            Tier::Free => "Free",
            Tier::Pro => "Pro",
        }
    }
}

/// Which tier an interface element belongs to.
///
/// `Feature` answers "may this run?"; `Audience` answers "should this be on
/// screen?". Keeping them separate lets a control be shown-but-locked instead
/// of silently missing, and gives every widget an explicit tier tag.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Audience {
    /// Present in both tiers.
    Everyone,
    /// Free-tier onboarding and upgrade surfaces; hidden once Pro is active.
    FreeOnly,
    /// Pro controls and status surfaces; hidden on the free tier.
    ProOnly,
}

impl Audience {
    pub fn visible_for(self, tier: Tier) -> bool {
        match self {
            Audience::Everyone => true,
            Audience::FreeOnly => tier == Tier::Free,
            Audience::ProOnly => tier == Tier::Pro,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Audience::Everyone => "both",
            Audience::FreeOnly => "free",
            Audience::ProOnly => "pro",
        }
    }
}

/// Everything the paid tier unlocks. Free keeps speed-model transcription,
/// one speaker, copy, save, search and recording.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Feature {
    /// The `balanced` preset.
    BalancedPreset,
    /// The `accuracy` preset.
    AccuracyPreset,
    /// Speaker diarization / speaker labels.
    Diarization,
    /// More than one file per run.
    Batch,
    /// Editing transcript lines and renaming speakers.
    Editing,
    /// Audio playback and playhead seeking.
    Playback,
    /// GPU-accelerated transcription.
    GpuAcceleration,
    /// The generated briefing for a finished transcript.
    Briefing,
    /// Freeform labels for organizing files.
    Labels,
    /// Export formats and generated reports.
    Export,
}

impl Feature {
    pub const ALL: [Feature; 10] = [
        Feature::BalancedPreset,
        Feature::AccuracyPreset,
        Feature::Diarization,
        Feature::Batch,
        Feature::Editing,
        Feature::Playback,
        Feature::GpuAcceleration,
        Feature::Briefing,
        Feature::Labels,
        Feature::Export,
    ];

    /// Human-readable name used by the paywall and toasts.
    pub fn label(self) -> &'static str {
        match self {
            Feature::BalancedPreset => "Balanced preset",
            Feature::AccuracyPreset => "Accuracy preset",
            Feature::Diarization => "Speaker labels",
            Feature::Batch => "Batch transcription",
            Feature::Editing => "Transcript editing",
            Feature::Playback => "Audio playback",
            Feature::GpuAcceleration => "GPU acceleration",
            Feature::Briefing => "Summaries",
            Feature::Labels => "Labels",
            Feature::Export => "Exports and reports",
        }
    }
}

/// The single source of truth for what each tier can do.
pub fn tier_allows(tier: Tier, feature: Feature) -> bool {
    match feature {
        Feature::BalancedPreset
        | Feature::AccuracyPreset
        | Feature::Diarization
        | Feature::Batch
        | Feature::Editing
        | Feature::Playback
        | Feature::GpuAcceleration
        | Feature::Briefing
        | Feature::Labels
        | Feature::Export => tier == Tier::Pro,
    }
}

/// Where the current tier came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    /// No entitlement: the free tier.
    None,
    /// A Microsoft Store receipt (or the dev override).
    Store,
    /// A token bought on myware.org and redeemed once. Different purchase,
    /// refund path and support story from a Store receipt, so it is its own
    /// source even though both grant the same tier.
    Key,
    /// Compiled in: the always-Pro edition, which has nothing to buy and
    /// nothing that can lapse.
    Bundled,
}

impl Source {
    /// Buyer-facing wording, not the enum name. The paywall prints this.
    pub fn label(self) -> &'static str {
        match self {
            Source::None => "Free",
            Source::Store => "Microsoft Store",
            Source::Key => "purchased at myware.org",
            Source::Bundled => "included",
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Source::None => "none",
            Source::Store => "store",
            Source::Key => "key",
            Source::Bundled => "bundled",
        }
    }

    /// Read the marker out of a stored record.
    ///
    /// `Record::source` stays a free-form `Option<String>`, so a record written
    /// by another build still deserialises. An unknown marker is read as
    /// `Source::None`, never as a purchase: the marker is bookkeeping, not
    /// evidence, and a renamed or forged value must not invent an entitlement.
    fn parse(value: Option<&str>) -> Self {
        match value {
            Some("key") => Source::Key,
            Some("store") => Source::Store,
            Some("bundled") => Source::Bundled,
            Some(_) | None => Source::None,
        }
    }
}

/// True in the always-Pro edition (`--features pro`, the direct-download
/// build). The tier is a property of the binary: there is no store to ask and
/// no receipt that can lapse, so the grace window below does not apply. Tests
/// keep the normal rules so those paths stay covered.
pub const UNLOCKED: bool = cfg!(feature = "pro");

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PurchaseState {
    #[default]
    Idle,
    Pending,
    Active,
    Cancelled,
    Failed,
    /// No store is available (portable build, unsupported platform, store
    /// integration not built yet).
    Unavailable,
}

impl PurchaseState {
    pub fn label(self) -> &'static str {
        match self {
            PurchaseState::Idle => "Not purchased",
            PurchaseState::Pending => "Waiting for the store…",
            PurchaseState::Active => "Pro is active",
            PurchaseState::Cancelled => "Purchase cancelled",
            PurchaseState::Failed => "Purchase failed",
            PurchaseState::Unavailable => "Not available in this build",
        }
    }
}

/// Effective access for the current moment.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Access {
    pub tier: Tier,
    pub source: Source,
}

impl Default for Access {
    fn default() -> Self {
        Self {
            tier: Tier::Free,
            source: Source::None,
        }
    }
}

/// Persisted license record. The gate is a convenience and a store receipt
/// remains the authority; `last_seen_unix` only stops a clock rollback from
/// stretching the offline grace window. Deleting the file still resets it.
/// Never used to delete user data on downgrade.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Record {
    #[serde(default)]
    pub pro: bool,
    /// Unix seconds of the last successful entitlement check.
    #[serde(default)]
    pub checked_unix: Option<u64>,
    /// Latest wall-clock time this record has been observed at. A clock rolled
    /// back below this cannot stretch the grace window.
    #[serde(default)]
    pub last_seen_unix: Option<u64>,
    #[serde(default)]
    pub source: Option<String>,
    /// Local opt-out used by the development Free/Pro switch.
    #[serde(default)]
    pub force_free: bool,
}

fn unix(now: SystemTime) -> u64 {
    now.duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_secs()
}

fn days_between(from: u64, to: u64) -> u64 {
    to.saturating_sub(from) / 86_400
}

/// The clock to judge access by: never earlier than the last moment this
/// record was seen, so moving the system clock back cannot stretch the offline
/// grace window.
fn observed_now(record: &Record, now_s: u64) -> u64 {
    now_s.max(record.last_seen_unix.unwrap_or(0))
}

/// The signed half of a licence document.
#[derive(Debug, Clone, Deserialize)]
pub struct Claims {
    /// Who it was issued to. Printed, never checked.
    pub subject: String,
    pub tier: Tier,
    /// Unix seconds, for a human reading the file.
    #[serde(default)]
    pub issued: Option<u64>,
    /// Unix seconds. Absent means no expiry, which is what a perpetual licence is.
    #[serde(default)]
    pub expires: Option<u64>,
    /// The product the unlock was spent on. Absent is accepted for documents
    /// issued before the field existed; anything other than `scribe` is not.
    #[serde(default)]
    pub app: Option<String>,
}

/// Check a licence document against a public key.
///
/// The key is an argument rather than the constant so the tests can sign with
/// a key of their own; production passes [`PUBLIC_KEY`], which is the build's
/// override or the committed default.
pub fn verify(text: &str, key: Option<&str>, now: u64) -> Result<Claims, String> {
    let (payload, signature) = split(text)?;
    let Some(key) = key else {
        return Err("this build has no licence key, so a licence cannot be verified".to_string());
    };
    let key = VerifyingKey::from_bytes(&key_bytes(key)?).map_err(|_| {
        "the built-in licence key is not a valid Ed25519 point; rebuild with the right one"
            .to_string()
    })?;
    let signature = Signature::from_bytes(&signature_bytes(signature)?);
    // The payload is taken verbatim: the signature covers the bytes in the
    // file, including the newline immediately before the seam.
    key.verify_strict(payload.as_bytes(), &signature)
        .map_err(|_| "the signature does not match this document".to_string())?;

    let claims: Claims =
        toml::from_str(payload).map_err(|error| format!("the licence does not parse: {error}"))?;
    if let Some(app) = claims.app.as_deref() {
        if app != APP_ID {
            let product = match app {
                "voice" => "Voice",
                other => other,
            };
            return Err(format!(
                "That token was issued for {product}, not for Scribe."
            ));
        }
    }
    if let Some(expires) = claims.expires {
        if now >= expires {
            return Err("the licence has expired".to_string());
        }
    }
    Ok(claims)
}

/// Split a document into the exact bytes that were signed and the signature.
///
/// The payload is taken verbatim rather than re-serialised, so the signature
/// covers what is in the file and a hand-edited field cannot mean something
/// else after a round trip through a parser.
fn split(text: &str) -> Result<(&str, &str), String> {
    let mut offset = 0;
    for line in text.split_inclusive('\n') {
        if line.trim_end() == SEAM {
            return Ok((&text[..offset], &text[offset + line.len()..]));
        }
        offset += line.len();
    }
    Err(format!(
        "the licence has no `{SEAM}` line between the document and its signature"
    ))
}

fn decode_hex(text: &str) -> Option<Vec<u8>> {
    let text = text.trim();
    if !text.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(text.len() / 2);
    for pair in text.as_bytes().chunks(2) {
        let hi = hex_nibble(pair[0])?;
        let lo = hex_nibble(pair[1])?;
        out.push((hi << 4) | lo);
    }
    Some(out)
}

fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn key_bytes(hex_text: &str) -> Result<[u8; 32], String> {
    let bytes = decode_hex(hex_text)
        .ok_or_else(|| "the built-in licence key is not hex".to_string())?;
    bytes
        .try_into()
        .map_err(|_| "the built-in licence key is not 32 bytes".to_string())
}

fn signature_bytes(hex_text: &str) -> Result<[u8; 64], String> {
    let bytes =
        decode_hex(hex_text).ok_or_else(|| "the signature is not hex".to_string())?;
    bytes
        .try_into()
        .map_err(|_| "the signature is not 64 bytes".to_string())
}

/// The signed document saved at acquisition.
fn document_path() -> Option<PathBuf> {
    config_dir().map(|dir| dir.join("licence.txt"))
}

/// The saved document, re-verified. `None` means there is no key document;
/// `Some(Err(..))` means one is present but not valid now.
pub fn installed(now: u64) -> Option<Result<Claims, String>> {
    let path = document_path()?;
    match std::fs::read_to_string(&path) {
        Ok(text) => Some(verify(&text, PUBLIC_KEY, now)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => Some(Err(format!(
            "could not read the saved licence: {error}"
        ))),
    }
}

fn persist_document(document: &str) -> Result<(), String> {
    let path = document_path()
        .ok_or_else(|| "there is no configuration directory to save the licence in".to_string())?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|error| format!("could not create {}: {error}", parent.display()))?;
    }
    std::fs::write(&path, document)
        .map_err(|error| format!("could not save the licence: {error}"))
}

fn redeem_url() -> String {
    format!("{}/api/redeem", STORE_URL.trim_end_matches('/'))
}

/// True when a transport error wraps an I/O timeout.
///
/// ureq 2.x has no `ErrorKind::Timeout`: a timeout is `ErrorKind::Io` with a
/// wrapped `std::io::Error`, so walk the `source()` chain to the I/O error and
/// check its kind. Never match on the message text.
pub(crate) fn is_timeout(error: &ureq::Transport) -> bool {
    use std::error::Error as _;

    let mut cause = error.source();
    while let Some(source) = cause {
        if let Some(io) = source.downcast_ref::<std::io::Error>() {
            return matches!(
                io.kind(),
                std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock
            );
        }
        cause = source.source();
    }
    false
}

#[derive(Debug, Deserialize)]
struct RedeemResponse {
    document: String,
    #[serde(default)]
    app: Option<String>,
    /// How many unlocks the key still has. Older stores do not send it.
    #[serde(default, rename = "usesRemaining")]
    uses_remaining: Option<u64>,
}

/// A completed redemption: the record to adopt and, when the store reports it,
/// how many unlocks the key has left.
#[derive(Debug, Clone)]
pub struct Redemption {
    pub record: Record,
    pub uses_remaining: Option<u64>,
}

/// Redeem a token bought on myware.org. This is the only request the token path
/// makes; the returned document is verified and saved, and nothing is fetched
/// again.
pub fn redeem_key(key: &str, email: &str, now: u64) -> Result<Redemption, String> {
    let key = key.trim();
    let email = email.trim();
    if key.is_empty() {
        return Err("Enter the token from your purchase email.".to_string());
    }
    if email.is_empty() {
        return Err("Enter the email you used at checkout.".to_string());
    }

    let body = serde_json::json!({ "key": key, "app": APP_ID, "email": email });
    let request = ureq::post(&redeem_url())
        .timeout(Duration::from_secs(20))
        .set("Content-Type", "application/json");
    let response = match request.send_string(&body.to_string()) {
        Ok(response) => response,
        Err(ureq::Error::Status(status, response)) => {
            let text = response.into_string().unwrap_or_default();
            return Err(redeem_error(status, &text));
        }
        Err(ureq::Error::Transport(error)) => {
            return Err(if is_timeout(&error) {
                "The store did not answer in time. Check your connection and try again."
                    .to_string()
            } else {
                "Could not reach myware.org. Check your connection and try again.".to_string()
            });
        }
    };

    let text = response
        .into_string()
        .map_err(|_| "myware.org sent an unreadable reply. Try again later.".to_string())?;
    let redeemed: RedeemResponse = serde_json::from_str(&text)
        .map_err(|_| "myware.org sent an unreadable reply. Try again later.".to_string())?;
    if let Some(app) = redeemed.app.as_deref() {
        if app != APP_ID {
            return Err("myware.org returned a token for another app.".to_string());
        }
    }

    install_document_inner(&redeemed.document, now)?;
    Ok(Redemption {
        record: perpetual_record(),
        uses_remaining: redeemed.uses_remaining,
    })
}

/// Verify an already-obtained document and save it. Shared by the network
/// redemption and by `license install --file`; there is one persistence path.
fn install_document_inner(document: &str, now: u64) -> Result<(), String> {
    let claims = verify(document, PUBLIC_KEY, now).map_err(|_| {
        "The token could not be verified. Update the app and try again.".to_string()
    })?;
    if claims.tier != Tier::Pro {
        return Err("That token did not unlock Pro.".to_string());
    }
    persist_document(document)
}

/// The record a perpetual key produces. `checked_unix` is `None`: there is no
/// periodic re-check, so [`access_for`] never starts the grace window and the
/// key cannot fall to Free on day 31.
fn perpetual_record() -> Record {
    Record {
        pro: true,
        checked_unix: None,
        last_seen_unix: None,
        source: Some(Source::Key.as_str().to_string()),
        force_free: false,
    }
}

fn redeem_error(status: u16, body: &str) -> String {
    let server = serde_json::from_str::<serde_json::Value>(body)
        .ok()
        .and_then(|value| value.get("error")?.as_str().map(str::to_string));
    match status {
        400 => match server.as_deref() {
            Some("invalid email") => "That email address is not valid.".to_string(),
            Some("invalid key format") => {
                "That does not look like a MyWare token. Check it and try again.".to_string()
            }
            _ => "myware.org rejected the request. Check the token and email and try again."
                .to_string(),
        },
        403 => "That token has been revoked. Contact support if you did not ask for this."
            .to_string(),
        404 => {
            "That token was not recognised. Check the token in your purchase email and try again."
                .to_string()
        }
        409 => {
            "That token has no unlocks left. Each app needs its own unlock; another pack is at myware.org/pricing."
                .to_string()
        }
        429 => "Too many attempts. Wait a minute and try again.".to_string(),
        503 => {
            "The MyWare store cannot issue tokens right now. Try again later, or contact support."
                .to_string()
        }
        _ => format!("myware.org could not complete the unlock (error {status}). Try again later."),
    }
}

/// True when this process has a package identity, so the platform Store has
/// something to answer about.
///
/// Only a packaged Windows build has one. Every other platform, and the
/// portable Windows build, report `false`, which is what stops a store record
/// from granting Pro outside a Store install. The GUI's store client delegates
/// here so the detection has a single owner.
#[cfg(windows)]
pub fn store_authority() -> bool {
    use windows_sys::Win32::Foundation::APPMODEL_ERROR_NO_PACKAGE;
    use windows_sys::Win32::Storage::Packaging::Appx::GetCurrentPackageFullName;

    let mut length = 0u32;
    let status = unsafe { GetCurrentPackageFullName(&mut length, std::ptr::null_mut()) };
    status != APPMODEL_ERROR_NO_PACKAGE
}

#[cfg(not(windows))]
pub fn store_authority() -> bool {
    false
}

/// Evidence, independent of the cached record, that an offline check found.
///
/// Built by [`State::load`] and [`State::refresh`] from the saved document and
/// the platform Store authority. In a shipped build this is the only evidence
/// Pro may be granted on: the record is a cache, never proof.
#[derive(Debug, Clone, Default)]
pub struct Corroboration {
    /// A saved key document that verified offline against the build's public
    /// key. `Some` even when the claims are for another tier or product; the
    /// resolver checks the tier.
    pub key: Option<Claims>,
    /// A packaged Store-identity process may vouch for a store receipt's
    /// 30-day grace window.
    pub store_authority: bool,
}

/// Development builds and tests keep trusting the cached record: the debug
/// toggle and the suite depend on it. Every other build corroborates. This is
/// the single switch that decides which path a binary takes; shipped release
/// builds are therefore always strict.
const TRUST_CACHED_RECORD: bool = cfg!(debug_assertions) || cfg!(test);

/// Pure effective-access calculation.
///
/// `pro_override` lets the dev provider force a tier without touching the
/// persisted record. `corroboration` carries the evidence a release build
/// requires; development builds and tests ignore it (see
/// [`TRUST_CACHED_RECORD`]) and keep reading the record.
pub fn access_for(
    record: &Record,
    pro_override: Option<bool>,
    corroboration: &Corroboration,
    now: SystemTime,
) -> Access {
    resolve_access(
        record,
        pro_override,
        corroboration,
        now,
        !TRUST_CACHED_RECORD,
    )
}

/// The resolution itself, with `strict` made explicit so the strict path is
/// testable even when the test binary would otherwise trust the record.
fn resolve_access(
    record: &Record,
    pro_override: Option<bool>,
    corroboration: &Corroboration,
    now: SystemTime,
    strict: bool,
) -> Access {
    // 1. The always-Pro edition never consults a receipt or the clock.
    if UNLOCKED && !cfg!(test) {
        return Access {
            tier: Tier::Pro,
            source: Source::Bundled,
        };
    }
    // 2. An explicit development override wins.
    if let Some(force) = pro_override {
        return if force {
            Access {
                tier: Tier::Pro,
                source: Source::Store,
            }
        } else {
            Access::default()
        };
    }
    // 3. A local opt-out beats a purchased entitlement.
    if record.force_free {
        return Access::default();
    }
    if !strict {
        return record_access(record, now);
    }

    // 4. A saved key that verified offline grants Pro regardless of the cache.
    if let Some(claims) = &corroboration.key {
        if claims.tier == Tier::Pro {
            return Access {
                tier: Tier::Pro,
                source: Source::Key,
            };
        }
    }
    // 5. A store receipt only when a Store authority exists and the check is
    // inside the 30-day grace window.
    if record.pro
        && record.source.as_deref() == Some(Source::Store.as_str())
        && corroboration.store_authority
    {
        let now_s = observed_now(record, unix(now));
        let checked = record.checked_unix.unwrap_or(now_s);
        if days_between(checked, now_s) <= GRACE_DAYS {
            return Access {
                tier: Tier::Pro,
                source: Source::Store,
            };
        }
    }
    // 6. Nothing corroborated it.
    Access::default()
}

/// The development/test path: the record is trusted as the old model did,
/// including its purchase marker. An unknown marker no longer reads as a
/// purchase; the tier still survives.
fn record_access(record: &Record, now: SystemTime) -> Access {
    if !record.pro {
        return Access::default();
    }
    let now_s = observed_now(record, unix(now));
    let checked = record.checked_unix.unwrap_or(now_s);
    if days_between(checked, now_s) > GRACE_DAYS {
        return Access::default();
    }
    Access {
        tier: Tier::Pro,
        source: Source::parse(record.source.as_deref()),
    }
}

/// Build the corroboration for `now`. Development builds and tests skip the
/// I/O entirely; their resolver trusts the record.
fn corroboration(now: SystemTime) -> Corroboration {
    if TRUST_CACHED_RECORD {
        return Corroboration::default();
    }
    Corroboration {
        key: installed(unix(now)).and_then(Result::ok),
        store_authority: store_authority(),
    }
}

/// Persisted state + the access derived from it.
#[derive(Debug, Clone, Default)]
pub struct State {
    pub record: Record,
    pub access: Access,
    pub purchase: PurchaseState,
}

impl State {
    /// Load the record (a missing or corrupt file is the free tier).
    pub fn load(path: &Path, now: SystemTime) -> Self {
        let record = std::fs::read_to_string(path)
            .ok()
            .and_then(|text| serde_json::from_str::<Record>(&text).ok())
            .unwrap_or_default();
        let access = access_for(&record, None, &corroboration(now), now);
        let purchase = if access.tier == Tier::Pro {
            PurchaseState::Active
        } else {
            PurchaseState::Idle
        };
        Self {
            record,
            access,
            purchase,
        }
    }

    pub fn save(&self, path: &Path) {
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(text) = serde_json::to_string_pretty(&self.record) {
            let _ = std::fs::write(path, text);
        }
    }

    /// Recompute `access` from the record. Returns true when the effective
    /// tier changed (callers may need to clamp the selected preset).
    pub fn refresh(&mut self, pro_override: Option<bool>, now: SystemTime) -> bool {
        let now_s = unix(now);
        self.record.last_seen_unix = Some(match self.record.last_seen_unix {
            Some(seen) => seen.max(now_s),
            None => now_s,
        });
        let before = self.access.tier;
        self.access = access_for(&self.record, pro_override, &corroboration(now), now);
        if self.access.source == Source::None && self.access.tier == Tier::Free {
            self.purchase = PurchaseState::Idle;
        } else {
            self.purchase = PurchaseState::Active;
        }
        before != self.access.tier
    }

    /// Adopt a record a provider has already verified (a redeemed key). It is
    /// saved exactly like a store record, by [`Self::save`].
    pub fn adopt(&mut self, record: Record, now: SystemTime) {
        self.record = record;
        self.refresh(None, now);
    }

    /// Record a successful store entitlement check.
    pub fn grant_pro(&mut self, now: SystemTime) {
        self.record.force_free = false;
        self.record.pro = true;
        self.record.checked_unix = Some(unix(now));
        self.record.source = Some(Source::Store.as_str().to_string());
        self.refresh(None, now);
    }

    /// Record a refund/expiry.
    pub fn revoke_pro(&mut self, now: SystemTime) {
        self.record.force_free = true;
        self.record.pro = false;
        self.record.checked_unix = Some(unix(now));
        self.record.source = Some(Source::None.as_str().to_string());
        self.refresh(None, now);
    }

    /// Drop a store entitlement the store no longer reports (a refund, or a
    /// subscription that ended). Unlike [`Self::revoke_pro`] this leaves the
    /// development switch alone.
    pub fn expire_store(&mut self, now: SystemTime) {
        self.record.pro = false;
        self.record.checked_unix = Some(unix(now));
        self.record.source = Some(Source::None.as_str().to_string());
        self.refresh(None, now);
    }
}

/// What a store integration must provide. Implementations live beside this
/// module (`store_windows`, later `store_macos`); the free/portable builds use
/// [`NoneProvider`].
pub trait Provider {
    fn name(&self) -> &'static str;
    /// Localized price, when the store reports one.
    fn price(&self) -> Option<String>;
    /// Ask the store to start the purchase. Blocking; call off the UI thread.
    fn purchase(&mut self) -> PurchaseState;
    /// Restore a previous purchase and return the resulting state.
    fn restore(&mut self) -> PurchaseState;
    /// Deep link to the store's manage/cancel page.
    fn manage_url(&self) -> Option<String>;
}

/// No store: the portable/unsigned build. Buying is not possible, so the tier
/// stays free unless the `pro` feature is compiled in.
#[derive(Debug, Default)]
pub struct NoneProvider;

impl Provider for NoneProvider {
    fn name(&self) -> &'static str {
        "none"
    }
    fn price(&self) -> Option<String> {
        None
    }
    fn purchase(&mut self) -> PurchaseState {
        PurchaseState::Unavailable
    }
    fn restore(&mut self) -> PurchaseState {
        PurchaseState::Unavailable
    }
    fn manage_url(&self) -> Option<String> {
        None
    }
}

/// A licence key bought on myware.org.
///
/// Redeeming is the one network call this path makes; the returned document is
/// verified offline and saved. There is no implicit purchase, because a key
/// and the buyer's email are required, so [`Provider::purchase`] is
/// `Unavailable` and the paywall calls [`Self::redeem`] instead.
#[derive(Debug, Default)]
pub struct KeyProvider;

impl KeyProvider {
    /// Redeem a key and return the record to adopt. Blocking; call off the UI
    /// thread.
    pub fn redeem(&self, key: &str, email: &str) -> Result<Record, String> {
        self.redeem_with_remaining(key, email).map(|done| done.record)
    }

    /// Redeem a key and keep the store's unlock count, for a caller that wants
    /// to show it (the CLI does).
    pub fn redeem_with_remaining(&self, key: &str, email: &str) -> Result<Redemption, String> {
        redeem_key(key, email, unix(SystemTime::now()))
    }

    /// Install a document obtained elsewhere (another machine, or a support
    /// email) without a network call. Verification and persistence are the
    /// same ones the redeem path uses.
    pub fn install_document(&self, document: &str) -> Result<Record, String> {
        install_document_inner(document, unix(SystemTime::now()))?;
        Ok(perpetual_record())
    }
}

impl Provider for KeyProvider {
    fn name(&self) -> &'static str {
        "myware"
    }
    fn price(&self) -> Option<String> {
        None
    }
    fn purchase(&mut self) -> PurchaseState {
        PurchaseState::Unavailable
    }
    /// Offline check of the saved document. Nothing is fetched.
    fn restore(&mut self) -> PurchaseState {
        match installed(unix(SystemTime::now())) {
            Some(Ok(claims)) if claims.tier == Tier::Pro => PurchaseState::Active,
            _ => PurchaseState::Idle,
        }
    }
    fn manage_url(&self) -> Option<String> {
        None
    }
}

/// Pick the provider for this build. There is deliberately no development
/// override: a shipped binary must not be able to grant itself Pro. Store
/// clients are selected by the platform client, and the always-Pro edition is
/// compiled in instead.
pub fn provider() -> Box<dyn Provider> {
    Box::new(NoneProvider)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::{Signer, SigningKey};

    fn at(seconds: u64) -> SystemTime {
        UNIX_EPOCH + Duration::from_secs(seconds)
    }

    #[test]
    fn audiences_map_to_tiers() {
        assert!(Audience::Everyone.visible_for(Tier::Free));
        assert!(Audience::Everyone.visible_for(Tier::Pro));
        assert!(Audience::FreeOnly.visible_for(Tier::Free));
        assert!(!Audience::FreeOnly.visible_for(Tier::Pro));
        assert!(Audience::ProOnly.visible_for(Tier::Pro));
        assert!(!Audience::ProOnly.visible_for(Tier::Free));
    }

    #[test]
    fn free_tier_unlocks_nothing_paid() {
        for feature in Feature::ALL {
            assert!(!tier_allows(Tier::Free, feature), "{}", feature.label());
            assert!(tier_allows(Tier::Pro, feature), "{}", feature.label());
        }
    }

    #[test]
    fn refresh_records_the_latest_clock() {
        let mut state = State::default();
        state.grant_pro(at(100));
        assert_eq!(state.record.last_seen_unix, Some(100));
        state.refresh(None, at(100 + 86_400));
        assert_eq!(state.record.last_seen_unix, Some(100 + 86_400));
        // A later refresh with an earlier clock never moves the floor back.
        state.refresh(None, at(50));
        assert_eq!(state.record.last_seen_unix, Some(100 + 86_400));
    }

    #[test]
    fn paid_entitlement_survives_grace_then_expires() {
        let record = Record {
            pro: true,
            checked_unix: Some(2_000_000),
            source: Some("store".to_string()),
            ..Record::default()
        };
        let fresh = access_for(&record, None, &Corroboration::default(), at(2_000_000));
        assert_eq!(fresh.tier, Tier::Pro);

        let stale = access_for(
            &record,
            None,
            &Corroboration::default(),
            at(2_000_000 + 2 * 86_400),
        );
        assert_eq!(stale.tier, Tier::Pro);

        let expired = access_for(
            &record,
            None,
            &Corroboration::default(),
            at(2_000_000 + 31 * 86_400),
        );
        assert_eq!(expired.tier, Tier::Free);
    }

    #[test]
    fn dev_override_wins_over_the_record() {
        let record = Record::default();
        assert_eq!(
            access_for(&record, Some(true), &Corroboration::default(), at(0)).tier,
            Tier::Pro,
            "override should force Pro"
        );
        let paid = Record {
            pro: true,
            checked_unix: Some(0),
            ..Record::default()
        };
        assert_eq!(
            access_for(&paid, Some(false), &Corroboration::default(), at(0)).tier,
            Tier::Free
        );
    }

    #[test]
    fn a_local_opt_out_beats_a_paid_entitlement() {
        let mut state = State::default();
        state.grant_pro(at(10));
        assert_eq!(state.access.tier, Tier::Pro);
        state.revoke_pro(at(20));
        assert_eq!(state.access.tier, Tier::Free);
        state.grant_pro(at(30));
        assert_eq!(state.access.tier, Tier::Pro);
    }

    #[test]
    fn state_round_trips_through_disk() {
        let dir = std::env::temp_dir().join(format!("myware-license-{}", std::process::id()));
        let path = dir.join("license.json");
        let mut state = State::default();
        state.grant_pro(at(5_000));
        state.save(&path);
        let loaded = State::load(&path, at(5_000));
        assert_eq!(loaded.access.tier, Tier::Pro);
        assert_eq!(loaded.access.source, Source::Store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn signing_key() -> SigningKey {
        // Fixed bytes: a test key, never a real one.
        SigningKey::from_bytes(&[7u8; 32])
    }

    fn public_key(key: &SigningKey) -> String {
        encode_hex(key.verifying_key().as_bytes())
    }

    fn encode_hex(bytes: &[u8]) -> String {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let mut out = String::with_capacity(bytes.len() * 2);
        for byte in bytes {
            out.push(HEX[(*byte >> 4) as usize] as char);
            out.push(HEX[(*byte & 0x0f) as usize] as char);
        }
        out
    }

    /// The exact payload the store signs, ending with the newline before the
    /// seam.
    fn payload(app: Option<&str>, tier: &str, expires: Option<u64>) -> String {
        let mut payload = format!(
            "subject = \"someone@example.com\"\ntier = \"{tier}\"\nissued = 1794947741\n"
        );
        if let Some(app) = app {
            payload.push_str(&format!("app = \"{app}\"\n"));
        }
        if let Some(expires) = expires {
            payload.push_str(&format!("expires = {expires}\n"));
        }
        payload
    }

    fn sign(payload: &str, key: &SigningKey) -> String {
        let signature = key.sign(payload.as_bytes());
        format!("{payload}{SEAM}\n{}\n", encode_hex(&signature.to_bytes()))
    }

    #[test]
    fn a_signed_document_grants_pro() {
        let key = signing_key();
        let text = sign(&payload(Some(APP_ID), "pro", None), &key);
        let claims = verify(&text, Some(&public_key(&key)), 1_800_000_000).expect("verify");
        assert_eq!(claims.tier, Tier::Pro);
        assert_eq!(claims.subject, "someone@example.com");
        assert_eq!(claims.expires, None);
        assert_eq!(claims.app.as_deref(), Some(APP_ID));
    }

    #[test]
    fn the_signature_covers_the_newline_before_the_seam() {
        let key = signing_key();
        let fields = payload(Some(APP_ID), "pro", None);
        let text = sign(&fields, &key);
        let (signed, signature) = split(&text).expect("split");
        assert!(signed.ends_with('\n'), "the newline is part of the payload");
        assert_eq!(signature.trim().len(), 128);
        assert!(verify(&text, Some(&public_key(&key)), 1_800_000_000).is_ok());

        // Sign the same fields without the newline, then add one: the verifier
        // must reject it because the signed bytes differ.
        let without = fields.trim_end_matches('\n');
        let signature = key.sign(without.as_bytes());
        let shifted = format!("{without}\n{SEAM}\n{}\n", encode_hex(&signature.to_bytes()));
        assert!(verify(&shifted, Some(&public_key(&key)), 1_800_000_000).is_err());
    }

    #[test]
    fn editing_the_document_invalidates_it() {
        let key = signing_key();
        let text = sign(&payload(Some(APP_ID), "pro", None), &key)
            .replace("tier = \"pro\"", "tier = \"free\"");
        assert!(
            verify(&text, Some(&public_key(&key)), 1_800_000_000).is_err(),
            "a hand-edited tier still verified"
        );
    }

    #[test]
    fn a_document_for_another_app_is_rejected() {
        let key = signing_key();
        let text = sign(&payload(Some("voice"), "pro", None), &key);
        let error = verify(&text, Some(&public_key(&key)), 1_800_000_000)
            .expect_err("a Voice document unlocked Scribe");
        assert_eq!(error, "That token was issued for Voice, not for Scribe.");

        // Absent is accepted: documents issued before the field existed.
        let text = sign(&payload(None, "pro", None), &key);
        assert!(verify(&text, Some(&public_key(&key)), 1_800_000_000).is_ok());
    }

    #[test]
    fn an_expired_licence_is_reported_rather_than_honoured() {
        let key = signing_key();
        let text = sign(&payload(Some(APP_ID), "pro", Some(1_700_000_000)), &key);
        assert!(verify(&text, Some(&public_key(&key)), 1_700_000_001).is_err());
        assert!(verify(&text, Some(&public_key(&key)), 1_699_999_999).is_ok());
    }

    #[test]
    fn a_document_without_expires_never_expires() {
        let key = signing_key();
        let text = sign(&payload(Some(APP_ID), "pro", None), &key);
        let claims = verify(&text, Some(&public_key(&key)), u64::MAX - 1).expect("verify");
        assert_eq!(claims.tier, Tier::Pro);
    }

    #[test]
    fn a_build_without_a_key_grants_nothing() {
        let key = signing_key();
        let text = sign(&payload(Some(APP_ID), "pro", None), &key);
        let error = verify(&text, None, 1_800_000_000).expect_err("a keyless build verified");
        assert!(error.contains("no licence key"), "{error}");
    }

    #[test]
    fn a_plain_build_carries_a_usable_key() {
        // Without an override a plain build still has the committed default,
        // so a purchased key can be verified.
        match option_env!("MYWARE_SCRIBE_LICENCE_PUBKEY") {
            Some(from_env) => assert_eq!(PUBLIC_KEY, Some(from_env)),
            None => assert_eq!(PUBLIC_KEY, Some(LICENCE_PUBKEY_DEFAULT)),
        }
        let key = PUBLIC_KEY.expect("a build must carry a licence public key");
        println!("PUBLIC_KEY in effect: {}…", &key[..8]);
        let bytes = key_bytes(key).expect("the licence key is 32 bytes of hex");
        VerifyingKey::from_bytes(&bytes).expect("the licence key is an Ed25519 point");
    }

    #[test]
    fn the_default_key_is_the_one_published_in_the_store_contract() {
        // myware-store/docs/licensing.md "Key management" publishes this key, and the
        // deployed LICENCE_PRIVATE_KEY was verified to be its private half on
        // 2026-12-14. Rotating the contract key means changing this pin in every app
        // in lockstep — a failure here is drift, not noise.
        assert_eq!(
            LICENCE_PUBKEY_DEFAULT,
            "11a1ac6317afb8a5fbb53d47933a24b7dac94138b9b76b662ddfd479d6040cb6"
        );
    }

    #[test]
    fn a_document_without_a_seam_is_not_a_licence() {
        assert!(verify("subject = \"x\"\n", None, 0).is_err());
    }

    #[test]
    fn a_perpetual_key_stays_pro_past_grace() {
        // The shape a redeemed key writes: no check time, so `access_for`
        // never starts the grace window.
        let mut state = State::default();
        state.adopt(perpetual_record(), at(1_794_947_741));
        assert_eq!(state.access.tier, Tier::Pro);
        assert_eq!(state.record.checked_unix, None);

        let far = at(1_794_947_741 + 10 * 365 * 86_400);
        assert_eq!(
            access_for(&state.record, None, &Corroboration::default(), far).tier,
            Tier::Pro,
            "a perpetual key fell to Free after GRACE_DAYS"
        );
    }

    #[test]
    fn redeem_errors_tell_the_buyer_what_to_do() {
        assert_eq!(
            redeem_error(404, r#"{"error":"unknown key"}"#),
            "That token was not recognised. Check the token in your purchase email and try again."
        );
        assert_eq!(
            redeem_error(403, r#"{"error":"key revoked"}"#),
            "That token has been revoked. Contact support if you did not ask for this."
        );
        assert_eq!(
            redeem_error(409, r#"{"error":"this key has no uses left"}"#),
            "That token has no unlocks left. Each app needs its own unlock; another pack is at myware.org/pricing."
        );
        assert_eq!(
            redeem_error(503, r#"{"error":"licensing not configured"}"#),
            "The MyWare store cannot issue tokens right now. Try again later, or contact support."
        );
        assert_eq!(
            redeem_error(400, r#"{"error":"invalid email"}"#),
            "That email address is not valid."
        );
    }

    #[test]
    fn a_key_records_its_own_source() {
        let record = perpetual_record();
        assert_eq!(record.source.as_deref(), Some("key"));
        let mut state = State::default();
        state.adopt(record, at(1_794_947_741));
        assert_eq!(state.access.tier, Tier::Pro);
        assert_eq!(state.access.source, Source::Key);
        assert_eq!(state.access.source.label(), "purchased at myware.org");
    }

    #[test]
    fn an_old_or_unknown_source_marker_still_loads_pro() {
        // A record written before `Key` existed, or by a newer build that
        // renamed a marker. Development builds trust the record, so the tier
        // survives; an unknown marker no longer reads as a purchase.
        for marker in ["store", "some-future-store", ""] {
            let text = format!(
                r#"{{"pro":true,"source":"{marker}","checked_unix":null}}"#
            );
            let record: Record = serde_json::from_str(&text).expect("an old record must load");
            assert!(record.pro);
            let mut state = State {
                record,
                ..State::default()
            };
            state.refresh(None, at(1_794_947_741));
            assert_eq!(state.access.tier, Tier::Pro, "marker {marker:?}");
        }
        assert_eq!(Source::parse(Some("store")), Source::Store);
        assert_eq!(Source::parse(Some("key")), Source::Key);
        assert_eq!(Source::parse(Some("unheard-of")), Source::None);
        assert_eq!(Source::parse(Some("")), Source::None);
    }

    fn pro_claims() -> Claims {
        Claims {
            subject: "someone@example.com".to_string(),
            tier: Tier::Pro,
            issued: None,
            expires: None,
            app: Some(APP_ID.to_string()),
        }
    }

    #[test]
    fn strict_access_ignores_an_uncorroborated_record() {
        // A forged or legacy record, even one that calls itself a store
        // receipt, grants nothing without independent evidence.
        for marker in ["store", "key", "unheard-of", ""] {
            let record = Record {
                pro: true,
                checked_unix: Some(2_000_000),
                source: Some(marker.to_string()),
                ..Record::default()
            };
            let access = resolve_access(
                &record,
                None,
                &Corroboration::default(),
                at(2_000_000),
                true,
            );
            assert_eq!(access.tier, Tier::Free, "marker {marker:?}");
            assert_eq!(access.source, Source::None, "marker {marker:?}");
        }
    }

    #[test]
    fn strict_access_grants_pro_from_a_verified_key_even_without_a_record() {
        let record = Record::default();
        let corroboration = Corroboration {
            key: Some(pro_claims()),
            store_authority: false,
        };
        let access = resolve_access(&record, None, &corroboration, at(2_000_000), true);
        assert_eq!(access.tier, Tier::Pro);
        assert_eq!(access.source, Source::Key);
    }

    #[test]
    fn strict_access_honours_a_store_record_only_with_authority_inside_grace() {
        let record = Record {
            pro: true,
            checked_unix: Some(2_000_000),
            source: Some("store".to_string()),
            ..Record::default()
        };
        let authority = Corroboration {
            key: None,
            store_authority: true,
        };
        let within = resolve_access(&record, None, &authority, at(2_000_000 + 86_400), true);
        assert_eq!(within.tier, Tier::Pro);
        assert_eq!(within.source, Source::Store);

        // Outside the grace window the authority does not help.
        let expired = resolve_access(
            &record,
            None,
            &authority,
            at(2_000_000 + 31 * 86_400),
            true,
        );
        assert_eq!(expired.tier, Tier::Free);

        // Without a Store authority the record is only a cache.
        for marker in ["store", "key"] {
            let mut record = record.clone();
            record.source = Some(marker.to_string());
            let absent = resolve_access(
                &record,
                None,
                &Corroboration::default(),
                at(2_000_000),
                true,
            );
            assert_eq!(absent.tier, Tier::Free, "marker {marker:?}");
        }
    }

    #[test]
    fn strict_access_still_honours_the_local_opt_out() {
        let record = Record {
            force_free: true,
            ..Record::default()
        };
        let corroboration = Corroboration {
            key: Some(pro_claims()),
            store_authority: true,
        };
        assert_eq!(
            resolve_access(&record, None, &corroboration, at(0), true).tier,
            Tier::Free
        );
    }

    #[test]
    fn the_shipped_path_requires_corroboration() {
        // The single switch that separates the development and shipped paths.
        assert_eq!(
            TRUST_CACHED_RECORD,
            cfg!(debug_assertions) || cfg!(test),
        );
    }
}
