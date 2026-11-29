#!/usr/bin/env bash
# Build the portable Linux release: dist/scribe-linux-x86_64.tar.gz.
#
# Usage:
#   scripts/build-linux.sh [options]
#
#   --version VERSION             Version recorded in VERSION (default: the
#                                 version in gui/Cargo.toml).
#   --out-dir DIR                 Output directory (default: dist).
#   --skip-build                  Do not run cargo; package existing binaries.
#   --bin-dir DIR                 Read myware-scribe and myware-summarize from
#                                 DIR (default: target/release).
#   --licence-pubkey HEX          Bake HEX in as
#                                 MYWARE_SCRIBE_LICENCE_PUBKEY. Defaults to
#                                 that environment variable.
#   --allow-missing-licence-key   Build on the committed default licence key
#                                 (core/src/license.rs LICENCE_PUBKEY_DEFAULT)
#                                 instead of refusing. For a local smoke test
#                                 only; a release should name the key it bakes.
#   -h, --help                    Print this text.
#
# The tarball holds both binaries, the notices and models.lock.json. It holds
# no models: they are downloaded on first run from the mirrors pinned in
# models.lock.json, which keeps the artefact small. The publish name is fixed:
# dist/scribe-linux-x86_64.tar.gz, with dist/scribe-linux-x86_64.tar.gz.sha256
# beside it.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out_dir="dist"
version=""
skip_build=0
bin_dir=""
licence_key="${MYWARE_SCRIBE_LICENCE_PUBKEY:-}"
allow_missing_key=0
# The key `core/src/license.rs` falls back to. Named here only so the messages
# can print it; the constant in the binary is the authority.
licence_default_key="11a1ac6317afb8a5fbb53d47933a24b7dac94138b9b76b662ddfd479d6040cb6"

die() { echo "error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --version)
            [ $# -ge 2 ] || die "--version needs a value"
            version="$2"
            shift 2
            ;;
        --out-dir)
            [ $# -ge 2 ] || die "--out-dir needs a value"
            out_dir="$2"
            shift 2
            ;;
        --skip-build) skip_build=1; shift ;;
        --bin-dir)
            [ $# -ge 2 ] || die "--bin-dir needs a value"
            bin_dir="$2"
            shift 2
            ;;
        --licence-pubkey)
            [ $# -ge 2 ] || die "--licence-pubkey needs a value"
            licence_key="$2"
            shift 2
            ;;
        --allow-missing-licence-key) allow_missing_key=1; shift ;;
        -h|--help) sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done

if [ -z "$version" ]; then
    version="$(sed -n 's/^version = "\(.*\)"/\1/p' "$root/gui/Cargo.toml" | head -1)"
fi
[ -n "$version" ] || die "cannot read the version from gui/Cargo.toml; pass --version"

# gui/Cargo.toml depends on ../../myware-ui by path, as the Windows build does.
# A checkout has no sibling, so say that up front instead of letting cargo
# fail with a manifest error.
if [ "$skip_build" -eq 0 ]; then
    [ -d "$root/../myware-ui/crates/myware-ui" ] || \
        die "myware-ui is not checked out beside this repo (expected $root/../myware-ui); clone it, or pass --skip-build with --bin-dir"
    command -v cargo >/dev/null 2>&1 || die "cargo was not found"

    if [ -n "$licence_key" ] && [ -z "${licence_key//[[:space:]]/}" ]; then
        # Set-but-blank is a mistake, not a request for the default: baking it
        # would produce a binary that verifies nothing. core/src/license.rs
        # refuses the same value with a const panic.
        die "MYWARE_SCRIBE_LICENCE_PUBKEY is set but blank; unset it to use the committed default, or pass the hex public key"
    fi
    if [ -n "$licence_key" ]; then
        # Exactly 64 hex characters, nothing else. A trailing newline in a CI
        # variable would otherwise bake a key that is not a 32-byte point and
        # fail only when a buyer tries to redeem.
        case "$licence_key" in
            *[!0-9a-fA-F]*)
                die "MYWARE_SCRIBE_LICENCE_PUBKEY is not hex; it starts with ${licence_key:0:8}…"
                ;;
        esac
        if [ "${#licence_key}" -ne 64 ]; then
            die "MYWARE_SCRIBE_LICENCE_PUBKEY is ${#licence_key} characters, not 64 (a 32-byte Ed25519 public key); it starts with ${licence_key:0:8}…"
        fi
    fi
    if [ -z "$licence_key" ]; then
        # core/src/license.rs falls back to the committed
        # LICENCE_PUBKEY_DEFAULT, so this build can still verify a key. Refuse
        # anyway: a release should name the key it bakes, so a rotation is
        # never silently shipped with the old one.
        if [ "$allow_missing_key" -eq 0 ]; then
            die "MYWARE_SCRIBE_LICENCE_PUBKEY is not set, so this build would bake the committed default key (${licence_default_key:0:8}…); set the variable or pass --licence-pubkey, or pass --allow-missing-licence-key to accept the committed default"
        fi
        echo "Baking the committed default licence public key (${licence_default_key:0:8}…); MYWARE_SCRIBE_LICENCE_PUBKEY is not set"
    else
        # core/src/license.rs reads this with option_env!, so it must be set
        # before rustc compiles the crate. Cargo tracks it and rebuilds.
        export MYWARE_SCRIBE_LICENCE_PUBKEY="$licence_key"
        echo "Baking MYWARE_SCRIBE_LICENCE_PUBKEY from the environment (${licence_key:0:8}…)"
    fi

    # Both binaries: the GUI and the briefing worker it spawns from beside
    # itself. myware-summarize is not a default workspace member.
    ( cd "$root" && cargo build --release --locked -p myware-scribe-gui -p myware-summarize )

    # The messages above say which key was asked for; this proves which key is
    # in the binary. A cargo run that ignored the variable, or a target built
    # keyless earlier, would otherwise ship a Pro gate that cannot verify.
    baked_key="${licence_key:-$licence_default_key}"
    grep -qaF -- "$baked_key" "$root/target/release/myware-scribe" || \
        die "the built myware-scribe does not contain the licence public key ${baked_key:0:8}…; it was not baked into the binary (run cargo clean and rebuild)"
    echo "Verified the licence public key ${baked_key:0:8}… in target/release/myware-scribe"
fi

[ -n "$bin_dir" ] || bin_dir="$root/target/release"
for binary in myware-scribe myware-summarize; do
    [ -x "$bin_dir/$binary" ] || \
        die "missing executable $bin_dir/$binary (build first, or pass --bin-dir)"
done

case "$out_dir" in
    /*) dest="$out_dir" ;;
    *) dest="$root/$out_dir" ;;
esac
mkdir -p "$dest"

publish_name="scribe-linux-x86_64.tar.gz"
stage_name="scribe-linux-x86_64"
stage="$dest/$stage_name"

rm -rf "$stage"
mkdir -p "$stage"
install -m 0755 "$bin_dir/myware-scribe" "$stage/myware-scribe"
install -m 0755 "$bin_dir/myware-summarize" "$stage/myware-summarize"
printf '%s\n' "$version" > "$stage/VERSION"

for file in README.md PRIVACY.md LICENSE LICENSES.md models.lock.json; do
    [ -f "$root/$file" ] || die "missing $file"
    cp "$root/$file" "$stage/$file"
done

# The GPU calibration benchmark transcribes this clip and looks for it beside
# the executable, so a portable build carries it as the Windows zip does.
if [ -f "$root/audio/sample-short.mp3" ]; then
    cp "$root/audio/sample-short.mp3" "$stage/sample-short.mp3"
fi

archive="$dest/$publish_name"
partial="$archive.partial.$$"
rm -f "$archive" "$archive.sha256" "$partial"
tar -czf "$partial" -C "$dest" "$stage_name"
mv "$partial" "$archive"

listing="$(tar -tzf "$archive")"
# The model set is ~1.95 GB and deliberately external; a release that silently
# grew a models/ directory would not be the artefact download.astro describes.
if printf '%s\n' "$listing" | grep -q "^$stage_name/models/"; then
    die "$publish_name contains a models/ directory; release archives must not bundle the model set"
fi
for required in \
    myware-scribe \
    myware-summarize \
    VERSION \
    LICENSE \
    models.lock.json
do
    printf '%s\n' "$listing" | grep -Fqx "$stage_name/$required" || \
        die "$publish_name is missing $stage_name/$required"
done

# Publish checksum: <name>.sha256 beside the artefact, in sha256sum's format.
( cd "$dest" && sha256sum "$publish_name" > "$publish_name.sha256" )
( cd "$dest" && sha256sum -c "$publish_name.sha256" >/dev/null )

echo "version:  $version"
echo "stage:    $stage"
echo "artefact: $archive"
echo "checksum: $archive.sha256"
cat "$archive.sha256"
