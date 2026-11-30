# Privacy

MyWare Scribe processes recordings on the machine where it runs. This
document describes exactly what the application stores and what it sends over
the network.

## What is processed locally

- Audio decoding, diarization and transcription run on this device.
- Audio files are read from the paths you select. They are never uploaded.
- Transcripts are written to the output location you choose (by default, beside
  the source audio).
- The speaker timeline, waveform and per-file statistics are derived locally.

## What is stored

- **Models** — downloaded once into the model directory
  (`%LOCALAPPDATA%\myware-scribe\models` on Windows,
  `~/.cache/myware-scribe/models` on Linux/macOS). The 1.1 GB summary model
  is fetched only when someone asks for a summary in a report.
- **Diarization cache** — optional local cache keyed by audio content and
  diarization settings.
- **Settings and queue** — window layout, presets, save location, queue state and
  transcript paths, stored under the platform configuration directory.
- **Outputs** — the transcript you generate, its `.json` sidecar holding speaker
  ids, line bounds and confidences, any export (plain text, SubRip, WebVTT,
  Markdown, CSV or Word) and any report (PDF, Word or plain text) you save, plus
  the `.myware-scribe.bak` backup written when a transcript is edited. While a
  run is in progress its lines are parked in a hidden
  `.<audio>.myware-scribe.partial` file beside the audio; it is removed when
  the file finishes.
- **Custom vocabulary** — the terms and replacements you enter, stored as
  `vocabulary.json` beside the settings. It holds only what you typed.
- **Summaries** are generated on this machine from the transcript text. The
  text is not uploaded, and the model that writes it is the same kind of local
  file as the transcription models.
- **Microphone recordings** — only when you press Record. Capture happens on
  the machine and the WAV is written where your transcripts go; nothing is sent
  anywhere.
- **Entitlement** — a Pro purchase or token redemption writes the licence
  record to `license.json` beside the settings (the store's verified state, or
  the signed document a token returns). It holds no audio, no transcript and no
  file metadata.

- **Logs** — the last five runs write a local log (`%LOCALAPPDATA%\myware-scribe\logs`
  on Windows) recording app events: the version, which model was used, whether the
  GPU or CPU backend was chosen, counts of files processed, and error messages.
  Crashes add a report with a stack trace. Logs never contain audio, transcript
  text or file paths beyond the counts, and are never sent anywhere; deleting them
  is safe.

Nothing is stored in a remote account. A Pro purchase is recorded by the store
against the buyer's store account; that record is a purchase, not a transcript.

## Network use

MyWare Scribe reaches the network in these cases: obtaining models, activating
Pro (redeeming a token at myware.org on a direct-download build, or — in a
Store build that has been bought or is being restored — asking the store
whether the Pro add-on is owned), and an update check that runs only when you
choose it from the Help menu. There is no polling, and no application update
is ever downloaded or installed automatically.

### Model download

- Model files are fetched from the pinned upstream mirrors, or from a mirror you
  configure with `MYWARE_SCRIBE_MODEL_MIRROR`.
- Downloads resume from a local `.part` file and are verified by SHA-256.
- No audio, transcript, filename, path, usage event or identifier is sent with
  those requests.

### Token redemption (direct-download builds)

- Only a token you paste at the paywall's **Use a token** triggers this; the
  sideload MSIX and portable archives activate Pro this way. Tokens are bought
  at myware.org in packs of 1, 3 or 5, and each token carries one use, so
  unlocking both Scribe and Voice takes two tokens.
- The app makes one POST to `https://myware.org/api/redeem` carrying the token,
  the email you used at checkout and the application id (`scribe`) — the
  purchase identifiers myware.org issued. It never carries audio, transcripts,
  filenames, file paths or usage data.
- The reply is a licence document signed with Ed25519. The app verifies the
  signature offline against a public key compiled into the build, writes the
  document to `license.json`, and never asks again — activation is the only
  network step, and a redeemed token needs no re-verification.

### Store licensing

- Only a Pro purchase or restore in a Store-installed build triggers this. The
  free tier never contacts a store: with the models already installed, a free
  installation generates no network traffic unless you start the update check
  yourself.
- The request is made by the store client — the Microsoft Store on Windows — not
  by MyWare Scribe. That client supplies the account, device and purchase
  records it already holds, under the platform operator's privacy statement.
- It carries the application and add-on identifiers. It never carries audio,
  transcripts, filenames, file paths, diarization output, timing data or any
  identifier of MyWare Scribe's own; the application creates none.
- The answer is cached on disk, so Pro keeps working offline. The cached answer is
  re-checked after 30 days, or when the store reports that entitlements changed.

### Update check

- Runs only when you choose **Check for updates** in the Help menu. There is no
  timer, no startup call, no idle check and no prompt.
- The app makes one GET to `https://myware.org/api/releases` with a 20-second
  timeout, compares the published version with its own and shows the answer.
  The request has no body, and the application adds no identifier of its own.
- If a newer version exists, the app opens `https://myware.org/download` in
  your browser. Downloading and installing an update stays your act.

Transcription itself makes no network requests. After models are installed,
transcription has no network dependency, and nothing about audio, transcripts
or file paths is ever sent.

## Telemetry and accounts

There is no telemetry, no analytics, no crash reporting, no advertising SDK and
no MyWare Scribe account. The application does not assign a device or user
identifier and does not record which features you use.

Pro buyers are signed in to their platform store account, which is how the store
knows the purchase exists. MyWare Scribe receives only the resulting
entitlement answer, described above.

## Retention and deletion

Data remains until you delete it. You can:

- Delete transcript files and their `.myware-scribe.bak` backups where you
  saved them.
- Clear partial model downloads and remove model files from the model folder.
- Remove the configuration directory to reset settings and the queue.
- Uninstall the application; model and cache directories are not shared with
  other software.

## Security notes

MyWare Scribe does not encrypt files at rest beyond the protection provided by
your operating system account and disk. For protected health information, use
full-disk encryption, OS account controls and your organization's retention
policy.

## Compliance

The design follows the data-minimisation idea behind HIPAA: processing stays on
the device, audio is never uploaded, there is no account holding a transcript,
and nothing is collected for analytics. That makes MyWare Scribe HIPAA
inspired. It does not make it HIPAA compliant.

MyWare Scribe is not a certified or accredited product, has not been audited
or assessed by a third party, and this document is not a Business Associate
Agreement. HIPAA obligations apply to covered entities and their business
associates; assess MyWare Scribe as part of your own security and compliance
program.
