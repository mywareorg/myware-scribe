# Store listing copy

Paste these into Partner Center > MyWare Scribe > Store listing. The Store renders plain text only: no markdown, no tables, no emoji. Keep the character counts in mind, they are the limits the form enforces.

## Product title

MyWare Scribe

## Short description (under 200 characters)

Turn recordings into transcripts on your own PC, with beta speaker labels on Pro. No account, no uploads, no audio leaving the machine.

## Long description

MyWare Scribe turns interviews, meetings and voice notes into readable, speaker-labelled transcripts without sending anything to a server.

Drop in audio or video and it produces a transcript you can read, search, edit and export. Speech recognition and speaker separation run on your own computer. The models download once on first launch — about 35 MB for the free tier's model — and after that transcription works with the network disconnected. There is no account to create and no usage data to collect.

It is built for the recordings people actually have: interviews, panel discussions, lectures and calls recorded on a phone. A single-speaker recording is transcribed in one pass; a recording with two or more speakers is split into turns first, so the transcript can name who is speaking. Speaker labels are in beta on the Pro tier: they are a starting point for editing, not a promise of accuracy, and a review pass while renaming speakers is part of the normal workflow. Language detection is automatic, or you can pin a language.

What you get:
- A queue that keeps its rows after a run, so you can see what was processed. Each transcript lands in History the moment its file finishes, marked unread until you open it.
- Export from the Publish menu as plain text, SubRip (.srt) or WebVTT (.vtt) subtitles, Markdown, CSV or Word — with timestamps you can show or hide.
- One-document reports: the transcript, a participant section with how long each speaker talked, and optionally a summary of the key points, saved as PDF, Word or plain text.
- Inline line editing, speaker renaming, a custom dictionary for names and jargon, and freeform labels for organising transcripts.
- Playback with word-level highlighting, a waveform that doubles as a seek bar, and a playback speed control.
- Recording from the microphone with a two-second countdown, then transcription of the take.
- Light and dark themes, and a desktop notification when the whole queue is done.

The free version covers the whole pipeline: the Speed model, one speaker, one file per run, unlimited files and audio length, microphone recording, copy, search and the automatic transcript. Pro adds the Balanced and Accuracy models, speaker labels (beta), batch runs, transcript editing, playback, GPU acceleration, labels, Favorites, and every export and report from the Publish menu. Pro is a one-time purchase and the interface is the same in both, so you can see what it adds before you buy. This Store build unlocks Pro with the Buy Pro button on the paywall; the direct-download build from myware.org shows Use a token instead and unlocks with a token bought there — sold in packs of 1, 3 or 5 for $50, $100 or $150, each token carrying one use, so unlocking both Scribe and Voice takes two tokens.

Everything stays on the machine: audio files, transcripts, models and logs. Transcription itself makes no network requests, and nothing about your audio or transcripts is sent anywhere. The network is used for a one-time model download, for activating Pro (the Store purchase here, or a token redemption on the direct-download build), and for an update check that runs only when you choose it from the Help menu — nothing is polled, and no update is ever downloaded or installed automatically. There is no telemetry and nothing is uploaded.

## Feature bullets

- Full-length transcription on your own machine, unlimited files
- Speaker-labelled transcripts, in beta (Pro)
- Pro by a one-time Store purchase, or a myware.org token on the direct-download build
- Export as text, .srt or .vtt subtitles, Markdown, CSV or Word (Pro)
- One-document reports with participants and an optional summary (Pro)
- Batch queue for whole folders; finished rows stay visible (Pro)
- History marks new transcripts unread until you open them
- Inline editing, speaker renaming and a custom dictionary (Pro)
- Word-level karaoke playback and waveform seeking (Pro)
- Microphone recording with a two-second countdown
- Automatic language detection, or pin a language
- Works offline once the models have downloaded (about 35 MB once)
- No account, no sign-in, no telemetry
- Light and dark themes, and a notification when the queue finishes

## Search terms (seven, one per line)

offline transcription
speech to text
speaker diarization
interview transcript
meeting notes
private transcription
audio to text

## System requirements

- OS: Windows 10 version 1809 (build 17763) or later, Windows 11.
- Architecture: x64.
- Memory: 4 GB minimum, 8 GB recommended.
- Disk: about 35 MB for the free tier's model, about 215 MB with the Balanced preset's diarization models, or about 600 MB for Accuracy; the optional summary model adds about 1.1 GB. Plus room for your transcripts and exports.
- Graphics: not required; this release runs inference on the CPU.

## Support and policy

- Support contact: the address registered in Partner Center.
- Website: optional, leave blank.
- Privacy policy URL: `https://myware.org/privacy/` (live and public; it covers both the store website and the desktop applications). The GitLab Pages copy at `https://myware-scribe-1f7a72.gitlab.io/` serves the generated `PRIVACY.md` but currently requires GitLab sign-in (Pages access control is on), so it must not be the listing URL unless that is set to "Everyone".
- Copyright: `(c) 2026 Sean Wu`.

## Restricted capability and certification notes

Paste the justification into Partner Center > Properties > Restricted capabilities when the `runFullTrust` capability is flagged.

MyWare Scribe is a packaged Win32 desktop application (Windows.FullTrustApplication). Full trust is needed to read the audio and video files the user picks from any folder, write transcripts, exports and reports beside them or to a folder the user chooses, load its native speech recognition and speaker separation DLLs from the package, and keep the downloaded models in its own local application data. The microphone capability is used only while the user is recording, behind a visible countdown and stop control. Audio is never uploaded; all processing is local.

Certification notes to paste into the submission:

- First launch downloads the free tier's speech recognition model (about 35 MB) with progress shown in the app; Pro presets fetch their larger models when chosen. Transcription works offline afterwards; with no network the app explains that the models are missing. The short sample shipped in the package, sample-short.mp3, gives a quick pass.
- This is a CPU build. Expect roughly real time: a minute of audio takes about a minute on a modern laptop, longer on an older one.
- The microphone capability is exercised by Record: a two-second countdown, then capture, then a Stop control.
- Pro is unlocked by a one-time Store add-on purchase. The free tier keeps working without a purchase. A purchase needs a Store-installed build and a Microsoft account; test with the add-on published and the listing hidden.
- Files are written only to the app's own data folder and to locations the user chooses.

## Screenshot shot list

Captured from the 1.0 build at 2880x1920 (3:2; the Store letterboxes it into the 16:9 frame). The eight files in `packaging/screenshots/` are the listing set, in order of upload:

1. `1.png` — light theme, a finished two-speaker interview in speaker bubbles: the waveform with its speaker legend, the player at 2x, and History with a renamed row and an unread dot.
2. `2.png` — the queue with a file waiting and the Transcription Settings dialog open: preset, speakers and acceleration.
3. `3.png` — the run-complete Summary: audio length, run time and speed, then the per-speaker table, over the queue.
4. `4.png` — dark theme: the same interview in bubbles, with History, its unread dots and the transcript toolbar.
5. `5.png` — dark theme, editing: the bottom line-editor strip with the speaker controls, join/split, undo and redo, and the Done control.
6. `6.png` — Generate Report: timestamps, line merging, participants and the summary switch, with the file type set to PDF.
7. `7.png` — recording: the 2-second countdown ring with Stop while the capture starts.
8. `8.png` — Publish -> Export Transcript with all six formats and their extensions listed over a finished recording.

For any recapture, shoot on the Windows build machine at 100% display scaling with the window maximised and the app installed from the candidate MSIX, keep paths and unrelated files off screen, and do not upscale partial-window captures. The Store needs at least one image and accepts up to ten, each at least 1366x768.

## Before submitting

- [ ] Pass `-Version` so the package reports a four-part version, for example `-Version 1.0.0` renders `1.0.0.0`. Every later submission must be higher.
- [ ] Build without `-Sign`: the Store re-signs. `-Sign` is only for sideloading.
- [ ] Confirm `packaging/identity.json` still matches Partner Center character for character. The locked identity values are package name `SeanWu.MyWareScribe`, publisher `CN=6862352A-51D9-40F2-9242-0F769B2F87AB` and publisher display name `Sean Wu` (`packaging/identity.json` and `identity-numbers.txt` agree); the character-for-character confirmation against Partner Center happens at submission.
- [ ] Create the durable Pro add-on in Partner Center before building: give it the product ID `pro` (the client finds the add-on by that ID, so no Store ID is compiled in), set its price and markets, and submit it with the app.
- [ ] Test the purchase flow once the app and add-on pass certification: keep the listing "not discoverable", install the Store build on the dev machine, then buy, restore, refund and go offline. Make the listing public only after that passes.
- [ ] Complete the IARC questionnaire, the age-rating section and the system requirements block.
- [ ] Upload the `.msix`, then submit for certification.

## Notes on wording

`docs/brand.md` bans absolute offline claims. "Works offline once the models have downloaded" is accurate: the first launch fetches the model files, and transcription itself makes no network requests. Mention the one-time download wherever offline use is described, so the Store listing cannot be read as promising an offline install. Do not use "never phones home", "100% offline" or "HIPAA compliant" anywhere in the listing; the privacy policy says "HIPAA inspired" instead.
