//! Headless CLI (`myware-scribe --cli ...`).

use std::path::{Path, PathBuf};

use crate::audio;
use crate::event::Event;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::license::{self, Feature, Tier};
use crate::pipeline::{self, PipelineMode, PipelineOptions};

pub fn run(args: &[String]) -> i32 {
    match args.first().map(String::as_str) {
        Some("models") => return run_models(&args[1..]),
        Some("probe") => return run_probe(&args[1..]),
        Some("license") => return run_license(&args[1..]),
        _ => {}
    }

    let mut inputs: Vec<PathBuf> = Vec::new();
    // speed is the default and the free tier's preset (README, CLI section):
    // defaulting to balanced would refuse to run at all for a free user.
    let mut preset = String::from("speed");
    let mut num_speakers: Option<i32> = Some(2);
    let mut output_dir: Option<PathBuf> = None;
    let mut timestamps = true;
    let mut progress_json = false;
    let mut cache = true;
    let mut mode = PipelineMode::Diarized;
    // Label an ASR-only run's lone turn SPEAKER 1. The GUI sets this when the
    // user picks a single speaker, so the lines still carry a label without
    // loading the diarizer.
    let mut single_speaker = false;
    // Diagnostic: run the diarizer only and print the turn map, so a long
    // file can be analysed in minutes instead of a full transcript run.
    let mut diarize_only = false;
    // Every preset is multilingual, so default to Whisper's detection;
    // `--language <code>` pins one.
    let mut language: Option<String> = None;
    // Off by default in scripts: a CLI user asking for exactly what is in the
    // file should get exactly that. The GUI turns it on.
    let mut normalize = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--preset" => {
                i += 1;
                if let Some(value) = args.get(i) {
                    preset = value.clone();
                }
            }
            "--speed" => preset = "speed".to_string(),
            "--balanced" => preset = "balanced".to_string(),
            "--accuracy" => preset = "accuracy".to_string(),
            "--num-speakers" => {
                i += 1;
                num_speakers = args.get(i).and_then(|v| v.parse().ok());
            }

            "--output-dir" => {
                i += 1;
                output_dir = args.get(i).map(PathBuf::from);
            }
            "--no-timestamps" => timestamps = false,
            "--progress-json" => progress_json = true,
            "--asr-only" => mode = PipelineMode::AsrOnly,
            "--single-speaker" => single_speaker = true,
            "--diarize-only" => diarize_only = true,
            "--no-cache" => cache = false,
            "--normalize" => normalize = true,
            "--no-normalize" => normalize = false,
            "--language" => {
                i += 1;
                let value = args.get(i).map(|value| value.trim()).unwrap_or("");
                if value.is_empty() || value.eq_ignore_ascii_case("auto") {
                    language = None;
                } else if value.len() <= 16
                    && value
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
                {
                    language = Some(value.to_string());
                } else {
                    eprintln!("invalid language code: {value}");
                    return 2;
                }
            }
            other if other.starts_with('-') => {
                eprintln!("unknown option: {other}");
                return 2;
            }
            other => inputs.push(PathBuf::from(other)),
        }
        i += 1;
    }

    if !preset.eq_ignore_ascii_case("speed")
        && !preset.eq_ignore_ascii_case("balanced")
        && !preset.eq_ignore_ascii_case("accuracy")
    {
        eprintln!("unknown preset: {preset} (use speed, balanced or accuracy)");
        return 2;
    }
    if inputs.is_empty() {
        eprintln!("usage: myware-scribe --cli <audio>... [--preset speed|balanced|accuracy] [--language <code>] [--asr-only] [--single-speaker] [--progress-json] [--normalize]");
        return 2;
    }

    // The CLI shares the GUI's entitlement gate: the Store build must not be
    // unlockable by adding `--cli --preset accuracy`.
    let now = SystemTime::now();
    let license_file =
        license::license_path().unwrap_or_else(|| std::path::PathBuf::from("license.json"));
    let mut license_state = license::State::load(&license_file, now);
    license_state.refresh(None, now);
    // Keep the clock floor current so a CLI-only user cannot roll the clock back
    // between runs and stretch the offline grace window.
    license_state.save(&license_file);
    let tier = license_state.access.tier;

    if tier == Tier::Free {
        let preset_feature = if preset.eq_ignore_ascii_case("balanced") {
            Some(Feature::BalancedPreset)
        } else if preset.eq_ignore_ascii_case("accuracy") {
            Some(Feature::AccuracyPreset)
        } else {
            None
        };
        if let Some(feature) = preset_feature {
            eprintln!(
                "{} is a Pro feature. Use --preset speed, or buy Pro in the app.",
                feature.label()
            );
            return 1;
        }
        if inputs.len() > 1 {
            eprintln!(
                "{} is a Pro feature. Transcribe one file per run on the free tier.",
                Feature::Batch.label()
            );
            return 1;
        }
        mode = PipelineMode::AsrOnly;
    }
    // Diarization is Pro on every other path, so the diagnostic must not be a
    // loophole around the Free-tier gate.
    if diarize_only && !license::tier_allows(tier, Feature::Diarization) {
        eprintln!(
            "{} is a Pro feature. Upgrade to Pro to run --diarize-only.",
            Feature::Diarization.label()
        );
        return 1;
    }
    if diarize_only {
        return diarize_only_run(&inputs, num_speakers);
    }

    // A single speaker never needs diarization: same fast path as the GUI.
    // `--single-speaker` also asks for a label on that fast path.
    if single_speaker {
        mode = PipelineMode::AsrOnly;
    } else if mode == PipelineMode::Diarized {
        mode = pipeline::route(num_speakers);
    }

    let opts = PipelineOptions {
        inputs,
        output_dir,
        preset,
        num_speakers,
        timestamps,
        cache,
        language,
        mode,
        single_speaker,
        normalize,
        cancel: None,
    };

    let mut code = 0;
    pipeline::run(&opts, &mut |event| {
        match &event {
            Event::Error { message } => {
                eprintln!("error: {message}");
                code = 1;
            }
            Event::Log { message } => {
                if progress_json {
                    eprintln!("{message}");
                } else {
                    println!("{message}");
                }
            }
            Event::Done { txt, .. } => {
                if !progress_json && !txt.is_empty() {
                    println!("{txt}");
                }
            }
            _ => {}
        }
        if progress_json {
            if let Ok(line) = serde_json::to_string(&event) {
                println!("{line}");
            }
        }
    });
    code
}

/// Print the diarization turn map for one file as TSV: `start\tend\tspeaker`.
///
/// The turns go through the same cleanup the pipeline applies (`clean_turns`),
/// so a scored baseline describes the shipped turn geometry rather than the
/// raw model output. A leading `#` line carries the timing and the cleanup
/// counts; `diarize-score.py` treats it as a comment.
fn diarize_only_run(inputs: &[std::path::PathBuf], num_speakers: Option<i32>) -> i32 {
    let Some(input) = inputs.first() else {
        eprintln!("usage: myware-scribe --cli <audio> --diarize-only");
        return 1;
    };
    let (samples, rate) = match crate::audio::decode(input) {
        Ok(decoded) => decoded,
        Err(message) => {
            eprintln!("error: {message}");
            return 1;
        }
    };
    let audio_seconds = if rate > 0 {
        samples.len() as f64 / rate as f64
    } else {
        0.0
    };
    let started = std::time::Instant::now();
    let raw = match crate::diarize::diarize(
        samples.as_slice(),
        &crate::models::segmentation_model(),
        &crate::models::embedding_model(),
        num_speakers,
        crate::diarize::CLUSTER_THRESHOLD,
    ) {
        Ok(turns) => turns,
        Err(message) => {
            eprintln!("error: {message}");
            return 1;
        }
    };
    let elapsed = started.elapsed().as_secs_f64();
    let raw_turns = raw.len();
    let (turns, merged, dropped) = crate::pipeline::clean_turns(raw);
    println!(
        "# diarize {elapsed:.2}s audio {audio_seconds:.1}s threads {} raw {raw_turns} \
         merged {merged} dropped {dropped} kept {} speaker(s) {}",
        crate::diarize::threads(),
        turns.len(),
        turns
            .iter()
            .map(|turn| turn.speaker.as_str())
            .collect::<std::collections::BTreeSet<_>>()
            .len(),
    );
    for turn in &turns {
        println!("{:.3}\t{:.3}\t{}", turn.start, turn.end, turn.speaker);
    }
    0
}

/// `myware-scribe --cli license install|show`.
///
/// `install` is the headless way to activate: it redeems a token with the same
/// client the GUI uses (or installs a document already obtained), saves the
/// record and prints the outcome. There is no re-check afterwards.
fn run_license(args: &[String]) -> i32 {
    match args.first().map(String::as_str) {
        Some("install") => run_license_install(&args[1..]),
        Some("show") => run_license_show(),
        _ => {
            eprintln!("{LICENSE_USAGE}");
            2
        }
    }
}

const LICENSE_USAGE: &str = "\
usage: myware-scribe --cli license install --key <token> --email <you@example.com>
       myware-scribe --cli license install --file <path>
       myware-scribe --cli license show";

fn run_license_install(args: &[String]) -> i32 {
    let mut key: Option<String> = None;
    let mut email: Option<String> = None;
    let mut file: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--key" => {
                i += 1;
                match args.get(i) {
                    Some(value) => key = Some(value.clone()),
                    None => {
                        eprintln!("--key needs a value");
                        return 2;
                    }
                }
            }
            "--email" => {
                i += 1;
                match args.get(i) {
                    Some(value) => email = Some(value.clone()),
                    None => {
                        eprintln!("--email needs a value");
                        return 2;
                    }
                }
            }
            "--file" => {
                i += 1;
                match args.get(i) {
                    Some(value) => file = Some(PathBuf::from(value)),
                    None => {
                        eprintln!("--file needs a value");
                        return 2;
                    }
                }
            }
            other => {
                eprintln!("unknown option: {other}");
                return 2;
            }
        }
        i += 1;
    }

    if let Some(path) = file {
        if key.is_some() || email.is_some() {
            eprintln!("use --file on its own, or --key with --email");
            return 2;
        }
        let document = match std::fs::read_to_string(&path) {
            Ok(document) => document,
            Err(error) => {
                eprintln!("error: could not read {}: {error}", path.display());
                return 1;
            }
        };
        return match license::KeyProvider.install_document(&document) {
            Ok(record) => finish_install(record, None, Some(&path)),
            Err(message) => {
                eprintln!("error: {message}");
                1
            }
        };
    }

    let key = key.unwrap_or_default();
    let email = email.unwrap_or_default();
    let key = key.trim();
    let email = email.trim();
    if key.is_empty() && email.is_empty() {
        eprintln!("Enter both the token and the checkout email.");
        return 2;
    }
    if key.is_empty() {
        eprintln!("Enter the token from your purchase email.");
        return 2;
    }
    if email.is_empty() {
        eprintln!("Enter the email you used at checkout.");
        return 2;
    }

    match license::KeyProvider.redeem_with_remaining(key, email) {
        Ok(done) => finish_install(done.record, done.uses_remaining, None),
        Err(message) => {
            eprintln!("error: {message}");
            1
        }
    }
}

/// Adopt the record exactly as the GUI does, save it, then print what happened.
fn finish_install(
    record: license::Record,
    uses_remaining: Option<u64>,
    file: Option<&Path>,
) -> i32 {
    let now = SystemTime::now();
    let path = license::license_path().unwrap_or_else(|| PathBuf::from("license.json"));
    let mut state = license::State::load(&path, now);
    state.adopt(record, now);
    state.save(&path);

    match file {
        Some(path) => println!("Pro unlocked from {}.", path.display()),
        None => println!("Pro unlocked."),
    }
    if let Some(remaining) = uses_remaining {
        if remaining == 1 {
            println!("1 unlock remains on this token.");
        } else {
            println!("{remaining} unlocks remain on this token.");
        }
    }
    0
}

/// `myware-scribe --cli license show`: the tier the gate will use plus what
/// the saved document says. Read-only.
fn run_license_show() -> i32 {
    let now = SystemTime::now();
    let path = license::license_path().unwrap_or_else(|| PathBuf::from("license.json"));
    let state = license::State::load(&path, now);
    println!("Tier: {}", state.access.tier.label());
    println!("Source: {}", state.access.source.label());

    let now_s = now
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    match license::installed(now_s) {
        None => {
            println!("Token: none");
            0
        }
        Some(Ok(claims)) => {
            println!("Purchased by: {}", claims.subject);
            match claims.expires {
                Some(expires) => println!("Expires: {expires}"),
                None => println!("Expires: never"),
            }
            0
        }
        Some(Err(problem)) => {
            println!("Token: invalid ({problem})");
            1
        }
    }
}

/// `myware-scribe --cli models [download] [--force] [--verify]`
/// `myware-scribe --cli models notice` prints model attribution.
///
/// Without a subcommand this verifies the installed files.
fn run_models(args: &[String]) -> i32 {
    let mut download = false;
    let mut force = false;
    let mut verify = false;
    let mut notice = false;

    for arg in args {
        match arg.as_str() {
            "download" => download = true,
            "notice" => notice = true,
            "--force" => force = true,
            "--verify" => verify = true,
            other => {
                eprintln!("unknown option: {other}");
                return 2;
            }
        }
    }

    if notice {
        print!("{}", crate::download::notice());
        return 0;
    }
    if download {
        crate::download::download(force, verify)
    } else {
        crate::download::verify_all()
    }
}

/// `myware-scribe --cli probe <audio> <buckets>`: duration + RMS waveform.
fn run_probe(args: &[String]) -> i32 {
    let path = match args.first() {
        Some(path) => Path::new(path),
        None => {
            eprintln!("usage: myware-scribe --cli probe <audio> <buckets>");
            return 2;
        }
    };
    let buckets = args.get(1).and_then(|v| v.parse().ok()).unwrap_or(120);
    match audio::probe(path, buckets) {
        Ok((duration, rms)) => {
            println!("{duration}");
            println!(
                "{}",
                rms.iter()
                    .map(|v| v.to_string())
                    .collect::<Vec<_>>()
                    .join(",")
            );
            0
        }
        Err(message) => {
            eprintln!("error: {message}");
            1
        }
    }
}
