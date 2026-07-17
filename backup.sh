#!/usr/bin/env bash
#
# Encrypted personal backups to DigitalOcean Spaces via Restic.
# Each repo has its own subpath under a shared Spaces bucket and its own
# GPG-encrypted Restic password. See README.md for setup.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${BACKUP_CONFIG_DIR:-$SCRIPT_DIR/config}"

# Path to the restic binary. Default: whatever 'restic' resolves to in PATH.
# Can be overridden via env or in credentials.env — see README on version pinning.
RESTIC_BIN="${RESTIC_BIN:-restic}"

die()  { echo "error: $*" >&2; exit 1; }
info() { echo "$*" >&2; }

usage() {
    cat <<EOF
usage: $(basename "$0") <command> [args...]

Commands:
  install                     Scaffold config/ (credentials template + subdirs)
  init [-c <file>] <repo>     Create a new repo: generate GPG-encrypted Restic
                              password, write config, run restic init.
                              -c/--credentials sources extra vars on top of
                              credentials.env; the four identity values
                              (SPACES_ENDPOINT, SPACES_BUCKET, GPG_RECIPIENT,
                              RESTIC_BIN) are frozen into the new .conf.
  backup <repo|all>           Back up configured paths
  restore <repo> <snapshot|latest> --target <path> [--include <path>]
                              Restore a snapshot. --target is required.
                              Pass --target / to restore to original locations.
  snapshots <repo>            List snapshots in a repo
  prune <repo|all>            Apply retention policy from the repo's .conf
  forget <repo> [args...]     Pass args to 'restic forget' (e.g. for testing
                              policies with --dry-run). Without --dry-run,
                              this removes snapshots from the repo.
  copy [-c <file>] <src> <dest> [args...]
                              Copy snapshots between repos. If dest has no
                              config yet, one is created and the destination
                              is initialized with matching chunker params.
                              -c/--credentials works as for 'init' (only
                              consulted when creating the dest repo).
                              Extra args pass through to 'restic copy'.
  migrate <repo> [name]       Pass through to 'restic migrate'. Without a name,
                              lists available migrations. Applying a migration
                              is ONE-WAY — older restic versions may no longer
                              read the repo. Copy + test first, always.
  check <repo|all>            Verify repo integrity (restic check)
  archive <repo>              Move a repo's local config + password into
                              config/archive/<repo>-<UTC-timestamp>/. Reversible
                              by moving files back; does NOT touch remote data.
  list-repos                  List configured repos
  help                        Show this message

Environment:
  BACKUP_CONFIG_DIR           Override config dir (default: <script-dir>/config)
EOF
}

load_credentials() {
    # credentials.env is optional. It holds shared defaults for values that
    # every repo needs (SPACES_*, GPG_RECIPIENT, RESTIC_BIN). Each repo's .conf
    # can override any of these individually. If credentials.env is absent,
    # every value must be set in the .conf itself.
    local creds="$CONFIG_DIR/credentials.env"
    if [[ -f "$creds" ]]; then
        # shellcheck disable=SC1090
        source "$creds"
    fi
    # Validation and AWS_* export happen in load_repo, once .conf overrides
    # (if any) have been applied.
    : "${RESTIC_BIN:=restic}"
}

# Validate the resolved credentials/settings needed to CREATE a new repo.
# Called by cmd_init and cmd_copy's new-dest branch, where no .conf exists
# yet to override credentials.env values.
require_new_repo_creds() {
    : "${GPG_RECIPIENT:?GPG_RECIPIENT is not set — put it in credentials.env or pre-create the .conf}"
    : "${SPACES_ACCESS_KEY_ID:?SPACES_ACCESS_KEY_ID is not set}"
    : "${SPACES_SECRET_ACCESS_KEY:?SPACES_SECRET_ACCESS_KEY is not set}"
    : "${SPACES_ENDPOINT:?SPACES_ENDPOINT is not set}"
    : "${SPACES_BUCKET:?SPACES_BUCKET is not set}"
    require_bin "$RESTIC_BIN"
}

load_repo() {
    local repo="$1"
    local conf="$CONFIG_DIR/repos/$repo.conf"
    local pass_file="$CONFIG_DIR/passwords/$repo.pass.gpg"

    [[ -f "$conf" ]]      || die "no config for repo '$repo' at $conf"
    [[ -f "$pass_file" ]] || die "no password file for repo '$repo' at $pass_file"

    BACKUP_PATHS=()
    BACKUP_EXCLUDES=()
    KEEP_LAST=""
    KEEP_HOURLY=""
    KEEP_DAILY=""
    KEEP_WEEKLY=""
    KEEP_MONTHLY=""
    REPO_SUBPATH="$repo"
    COMPRESSION=""
    REMOTE_HOST=""

    # shellcheck disable=SC1090
    source "$conf"

    # Re-apply defaults in case the .conf set something to empty.
    : "${RESTIC_BIN:=restic}"
    require_bin "$RESTIC_BIN"

    # Validate now — everything credentials.env said may have been overridden
    # by this repo's .conf. This runs on every repo op.
    : "${SPACES_ACCESS_KEY_ID:?SPACES_ACCESS_KEY_ID is not set (credentials.env or repo .conf)}"
    : "${SPACES_SECRET_ACCESS_KEY:?SPACES_SECRET_ACCESS_KEY is not set (credentials.env or repo .conf)}"
    : "${SPACES_ENDPOINT:?SPACES_ENDPOINT is not set (credentials.env or repo .conf)}"
    : "${SPACES_BUCKET:?SPACES_BUCKET is not set (credentials.env or repo .conf)}"

    export AWS_ACCESS_KEY_ID="$SPACES_ACCESS_KEY_ID"
    export AWS_SECRET_ACCESS_KEY="$SPACES_SECRET_ACCESS_KEY"
    # Spaces routes by endpoint URL and doesn't validate the region, but
    # SigV4 signing needs *some* region string. us-east-1 is the S3 default
    # and what every S3-compatible client uses against Spaces.
    export AWS_DEFAULT_REGION="us-east-1"

    export RESTIC_REPOSITORY="s3:https://$SPACES_ENDPOINT/$SPACES_BUCKET/$REPO_SUBPATH"
    export RESTIC_PASSWORD_COMMAND="gpg --decrypt --quiet --batch $pass_file"
    if [[ -n "$COMPRESSION" ]]; then
        export RESTIC_COMPRESSION="$COMPRESSION"
    fi
}

list_repo_names() {
    local d="$CONFIG_DIR/repos"
    [[ -d "$d" ]] || return 0
    find "$d" -maxdepth 1 -type f -name '*.conf' -printf '%f\n' \
        | sed 's/\.conf$//' | sort
}

# Iterate every configured repo, invoking $action with each repo name.
# Per-repo failures are captured (not fatal to the loop) and reported at the
# end. Returns 0 iff every repo returned 0; otherwise returns 1 with a summary.
# Usage: run_all_repos <action-function> <display-label>
run_all_repos() {
    local action="$1"
    local label="$2"

    local repos=()
    mapfile -t repos < <(list_repo_names)
    [[ ${#repos[@]} -gt 0 ]] || die "no repos configured in $CONFIG_DIR/repos/"

    local repo rc failed=()
    for repo in "${repos[@]}"; do
        rc=0
        "$action" "$repo" || rc=$?
        [[ $rc -ne 0 ]] && failed+=("$repo (exit $rc)")
    done

    if [[ ${#failed[@]} -gt 0 ]]; then
        info ""
        info "$label all: ${#failed[@]} of ${#repos[@]} repo(s) returned non-zero:"
        local f
        for f in "${failed[@]}"; do
            info "  - $f"
        done
        return 1
    fi
    return 0
}

require_bin() {
    command -v "$1" >/dev/null 2>&1 || die "'$1' not found in PATH"
}

# If a -c/--credentials override file was provided, source it on top of
# credentials.env. Values in the override file win. The override file uses
# the same shell-variable format as credentials.env — any subset of vars is
# allowed. Access keys, if present, are used for the current operation but
# are not propagated to any repo's .conf.
apply_credentials_override() {
    local file="$1"
    [[ -n "$file" ]] || return 0
    [[ -f "$file" ]] || die "credentials override file not found: $file"
    # shellcheck disable=SC1090
    source "$file"
    : "${RESTIC_BIN:=restic}"
}

# Write a new repo's .conf file, freezing the four "identity" values
# (GPG_RECIPIENT, RESTIC_BIN, SPACES_ENDPOINT, SPACES_BUCKET) into it.
# Spaces access keys are NOT written — they live only in credentials.env.
write_repo_conf() {
    local conf="$1"
    local repo="$2"
    cat > "$conf" <<EOF
# Config for repo '$repo'.
# Repo-specific settings frozen at creation time. Edit values here to change
# how this repo behaves. Spaces access keys are NOT stored here — they live
# only in credentials.env so that rotating them is a single-file change.

# --- Encryption ---
# GPG key used to encrypt this repo's restic password. Changing this after
# creation does not re-encrypt the existing password — that requires manual
# gpg re-encryption of the .pass.gpg file, or 'copy' to a new repo.
GPG_RECIPIENT="$GPG_RECIPIENT"

# Path to the restic binary used for operations on this repo. Pin a specific
# version here if you don't want system upgrades changing which restic runs.
RESTIC_BIN="$RESTIC_BIN"

# --- Storage location ---
SPACES_ENDPOINT="$SPACES_ENDPOINT"
SPACES_BUCKET="$SPACES_BUCKET"
REPO_SUBPATH="$repo"

# --- Paths ---
# Paths to back up. Use absolute paths (or \$HOME).
# Example: BACKUP_PATHS=("\$HOME/Documents" "\$HOME/Pictures")
BACKUP_PATHS=(
)

# Exclusion patterns passed as restic --exclude.
# Example: BACKUP_EXCLUDES=("*.tmp" "*/node_modules/*" ".cache")
BACKUP_EXCLUDES=(
)

# --- Retention ---
# Leave blank ("") to omit that flag from restic forget.
KEEP_LAST="10"
KEEP_HOURLY=""
KEEP_DAILY="14"
KEEP_WEEKLY="8"
KEEP_MONTHLY="12"

# --- Behavior ---
# Compression mode. One of: off | auto | max
#   off  — no compression (fastest, largest)
#   auto — zstd level 3, good speed/size balance
#   max  — zstd level 11 (slower on backup, tighter storage)
# Only affects new writes. Existing packs stay in their original compression
# until you run 'restic prune --repack-uncompressed' against the repo.
COMPRESSION="auto"

# --- Remote mode (optional) ---
# If REMOTE_HOST is set, 'backup' will run restic on that SSH target instead
# of locally. BACKUP_PATHS and BACKUP_EXCLUDES then refer to paths on the
# remote host. The pinned local restic binary is rsync'd to the remote's
# ~/.cache/spaces-backup/restic (incremental — only re-transfers on change).
# Password and Spaces credentials are sent via SSH stdin and live only in
# the remote bash process's memory. Use ~/.ssh/config for host-specific
# port/user/identity options.
REMOTE_HOST=""
EOF
    chmod 600 "$conf"
}

# Generate a random restic password, GPG-encrypt it to $GPG_RECIPIENT, and
# write it to the given path with mode 600. Removes the output file on failure
# to keep repeated calls idempotent.
generate_repo_password() {
    local pass_file="$1"
    # --trust-model always: don't require the recipient key to be marked
    # trusted in the local gpg trustdb (see README).
    if ! openssl rand -base64 32 \
        | gpg --quiet --batch --yes --encrypt \
              --trust-model always \
              --recipient "$GPG_RECIPIENT" \
              --output "$pass_file"; then
        rm -f "$pass_file"
        die "gpg encryption failed — check that '$GPG_RECIPIENT' is a key in your keyring (gpg -k)"
    fi
    chmod 600 "$pass_file"
}

cmd_install() {
    require_bin gpg
    require_bin openssl

    mkdir -p "$CONFIG_DIR/repos" "$CONFIG_DIR/passwords" "$CONFIG_DIR/archive"
    chmod 700 "$CONFIG_DIR/passwords" "$CONFIG_DIR/archive"

    local creds="$CONFIG_DIR/credentials.env"
    if [[ -f "$creds" ]]; then
        info "credentials.env already exists — leaving it alone"
    else
        cat > "$creds" <<'EOF'
# spaces-backup credentials + defaults.
# Add this file to .gitignore if you version this project — it contains secrets.

# ============================================================================
# Access keys — used at runtime for every repo.
# ============================================================================
# These are NOT copied into per-repo .conf files. Rotating them here updates
# every repo simultaneously.
SPACES_ACCESS_KEY_ID="your-key-here"
SPACES_SECRET_ACCESS_KEY="your-secret-here"

# ============================================================================
# Defaults for new repos.
# ============================================================================
# Used by 'init' and 'copy' when creating a repo. Whatever's resolved at
# creation time gets frozen into the new repo's .conf. Changing values below
# afterwards does NOT affect existing repos — that's intentional, to prevent
# "action at a distance" when defaults drift.
#
# Override any of these at creation time via '-c/--credentials <file>' —
# same format as this file, values in that file win.

SPACES_ENDPOINT="nyc3.digitaloceanspaces.com"
SPACES_BUCKET="your-backup-bucket"

# GPG recipient used to encrypt each repo's Restic password. Can be an email,
# key ID, or fingerprint — must be a key present in your local gpg keyring.
GPG_RECIPIENT="you@example.com"

# Optional: pin a specific restic binary to protect against surprise upgrades.
# If unset, the resolved value is "restic" (from PATH). See README's
# "Version pinning" section for details.
# RESTIC_BIN="/absolute/path/to/spaces-backup/bin/restic-0.16.4"
EOF
        chmod 600 "$creds"
        info "wrote $creds"
    fi

    info ""
    info "install complete."
    info "next steps:"
    info "  1. edit $creds with your Spaces credentials + GPG recipient"
    info "  2. $(basename "$0") init <repo-name>"
}

cmd_init() {
    local repo="" creds_override=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -c|--credentials)
                [[ $# -ge 2 ]] || die "-c/--credentials requires a file argument"
                creds_override="$2"; shift 2 ;;
            -*) die "unknown option: $1" ;;
            *)
                [[ -z "$repo" ]] || die "unexpected extra argument: $1"
                repo="$1"; shift ;;
        esac
    done
    [[ -n "$repo" ]] || die "usage: $(basename "$0") init [-c <credentials-file>] <repo-name>"

    require_bin gpg
    require_bin openssl
    load_credentials
    apply_credentials_override "$creds_override"
    require_new_repo_creds

    local conf="$CONFIG_DIR/repos/$repo.conf"
    local pass_file="$CONFIG_DIR/passwords/$repo.pass.gpg"

    [[ -e "$conf" ]]      && die "repo '$repo' already has a config at $conf"
    [[ -e "$pass_file" ]] && die "password file for '$repo' already exists at $pass_file"

    info "generating restic password and encrypting to '$GPG_RECIPIENT'..."
    generate_repo_password "$pass_file"
    info "wrote $pass_file"

    write_repo_conf "$conf" "$repo"
    info "wrote $conf"

    load_repo "$repo"
    info "initializing restic repository at:"
    info "  $RESTIC_REPOSITORY"
    if ! "$RESTIC_BIN" init; then
        info ""
        info "restic init failed — rolling back local config and password."
        rm -f "$conf" "$pass_file"
        die "the Spaces subpath '$REPO_SUBPATH' may already contain a repository (e.g. from a previously archived repo). Check the bucket, or pick a different repo name."
    fi

    info ""
    info "repo '$repo' ready."
    info "edit $conf to set BACKUP_PATHS, then run:"
    info "  $(basename "$0") backup $repo"
}

run_backup_one() {
    local repo="$1"
    info "=== backup: $repo ==="
    load_repo "$repo"

    if [[ ${#BACKUP_PATHS[@]} -eq 0 ]]; then
        info "  BACKUP_PATHS is empty in ${CONFIG_DIR}/repos/${repo}.conf — skipping"
        return 0
    fi

    if [[ -n "$REMOTE_HOST" ]]; then
        run_backup_remote "$repo"
        return
    fi

    local exclude_args=()
    local e
    for e in "${BACKUP_EXCLUDES[@]}"; do
        exclude_args+=(--exclude "$e")
    done

    "$RESTIC_BIN" backup "${exclude_args[@]}" "${BACKUP_PATHS[@]}"
}

# Runs `restic backup` on a remote host via SSH. The pinned $RESTIC_BIN is
# rsync'd to the remote's ~/.cache/spaces-backup/restic (incremental — only
# re-transfers when the local binary changes). The restic password and Spaces
# credentials are transmitted via SSH stdin as part of a bash script, exist
# only in the remote bash process's memory, and are freed when the session
# ends. Nothing is written to the remote's disk except the restic binary
# itself (which is a public Go binary — not sensitive).
run_backup_remote() {
    local repo="$1"
    require_bin ssh
    require_bin rsync

    info "  remote mode: pushing to $REMOTE_HOST"

    local remote_restic_dir=".cache/spaces-backup"
    local remote_restic_path="$remote_restic_dir/restic"

    info "  ensuring ~/$remote_restic_dir exists on $REMOTE_HOST..."
    ssh -T "$REMOTE_HOST" "mkdir -p '$remote_restic_dir' && chmod 700 '$remote_restic_dir'"

    # Resolve $RESTIC_BIN to an absolute file path. rsync treats a bare
    # command name like "restic" as a filename in cwd, not a PATH lookup —
    # so we ask the shell for the resolved location up front.
    local restic_source
    restic_source=$(command -v -- "$RESTIC_BIN") \
        || die "cannot resolve RESTIC_BIN ($RESTIC_BIN) to a local file — set it to an absolute path in credentials.env or this repo's .conf"
    info "  syncing restic binary ($restic_source) to $REMOTE_HOST:~/$remote_restic_path..."
    rsync -aL "$restic_source" "$REMOTE_HOST:$remote_restic_path"

    info "  decrypting restic password locally..."
    local restic_pass
    restic_pass=$(gpg --decrypt --quiet "$CONFIG_DIR/passwords/$repo.pass.gpg") \
        || die "gpg decryption failed for repo '$repo'"

    # Build the remote script with everything properly shell-quoted via %q.
    # Everything below runs inside the remote bash -s process — env vars live
    # in memory only and vanish when the session ends.
    local remote_script
    remote_script=$(
        printf 'set -euo pipefail\n'
        printf 'export AWS_ACCESS_KEY_ID=%q\n'     "$AWS_ACCESS_KEY_ID"
        printf 'export AWS_SECRET_ACCESS_KEY=%q\n' "$AWS_SECRET_ACCESS_KEY"
        printf 'export AWS_DEFAULT_REGION=%q\n'    "$AWS_DEFAULT_REGION"
        printf 'export RESTIC_REPOSITORY=%q\n'     "$RESTIC_REPOSITORY"
        printf 'export RESTIC_PASSWORD=%q\n'       "$restic_pass"
        if [[ -n "$COMPRESSION" ]]; then
            printf 'export RESTIC_COMPRESSION=%q\n' "$COMPRESSION"
        fi
        printf '~/%s backup' "$remote_restic_path"
        local e p
        for e in "${BACKUP_EXCLUDES[@]}"; do
            printf ' --exclude %q' "$e"
        done
        for p in "${BACKUP_PATHS[@]}"; do
            printf ' %q' "$p"
        done
        printf '\n'
    )

    info "  running remote backup..."
    ssh -T "$REMOTE_HOST" bash -s <<< "$remote_script"
}

cmd_backup() {
    local target="${1:-}"
    [[ -n "$target" ]] || die "usage: $(basename "$0") backup <repo|all>"
    require_bin gpg
    load_credentials

    if [[ "$target" == "all" ]]; then
        run_all_repos run_backup_one backup
    else
        run_backup_one "$target"
    fi
}

cmd_restore() {
    local repo="${1:-}"
    local snapshot="${2:-}"
    [[ -n "$repo" && -n "$snapshot" ]] || \
        die "usage: $(basename "$0") restore <repo> <snapshot|latest> --target <path> [--include <path>]"
    shift 2

    local target=""
    local include=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --target)
                [[ $# -ge 2 ]] || die "--target requires a value"
                target="$2"; shift 2 ;;
            --include)
                [[ $# -ge 2 ]] || die "--include requires a value"
                include="$2"; shift 2 ;;
            *) die "unknown argument: $1" ;;
        esac
    done
    [[ -n "$target" ]] || die "--target <path> is required (pass '/' to restore to original locations)"

    require_bin gpg
    load_credentials
    load_repo "$repo"

    local args=(restore "$snapshot" --target "$target")
    [[ -n "$include" ]] && args+=(--include "$include")

    info "restoring snapshot '$snapshot' from repo '$repo' to '$target'..."
    "$RESTIC_BIN" "${args[@]}"
}

cmd_snapshots() {
    local repo="${1:-}"
    [[ -n "$repo" ]] || die "usage: $(basename "$0") snapshots <repo>"
    require_bin gpg
    load_credentials
    load_repo "$repo"
    "$RESTIC_BIN" snapshots
}

run_prune_one() {
    local repo="$1"
    info "=== prune: $repo ==="
    load_repo "$repo"

    local args=(forget --prune)
    [[ -n "${KEEP_LAST:-}"    ]] && args+=(--keep-last    "$KEEP_LAST")
    [[ -n "${KEEP_HOURLY:-}"  ]] && args+=(--keep-hourly  "$KEEP_HOURLY")
    [[ -n "${KEEP_DAILY:-}"   ]] && args+=(--keep-daily   "$KEEP_DAILY")
    [[ -n "${KEEP_WEEKLY:-}"  ]] && args+=(--keep-weekly  "$KEEP_WEEKLY")
    [[ -n "${KEEP_MONTHLY:-}" ]] && args+=(--keep-monthly "$KEEP_MONTHLY")

    if [[ ${#args[@]} -eq 2 ]]; then
        info "  no KEEP_* set in config — skipping"
        return 0
    fi

    "$RESTIC_BIN" "${args[@]}"
}

cmd_prune() {
    local target="${1:-}"
    [[ -n "$target" ]] || die "usage: $(basename "$0") prune <repo|all>"
    require_bin gpg
    load_credentials

    if [[ "$target" == "all" ]]; then
        run_all_repos run_prune_one prune
    else
        run_prune_one "$target"
    fi
}

cmd_forget() {
    local repo="${1:-}"
    if [[ -z "$repo" ]]; then
        info "usage: $(basename "$0") forget <repo> [restic-forget args...]"
        info ""
        info "Passes trailing args to 'restic forget'. Useful for previewing"
        info "retention with --dry-run or ad-hoc --keep-* values without touching"
        info "the config."
        info ""
        info "WARNING: without --dry-run, this removes snapshots from the repo"
        info "(their pack data stays until you run 'prune')."
        exit 1
    fi
    shift
    require_bin gpg
    load_credentials
    load_repo "$repo"
    "$RESTIC_BIN" forget "$@"
}

cmd_copy() {
    local src_repo="" dest_repo="" creds_override="" positional_count=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -c|--credentials)
                [[ $# -ge 2 ]] || die "-c/--credentials requires a file argument"
                creds_override="$2"; shift 2 ;;
            --) shift; break ;;
            -*) break ;;  # unknown flag = start of restic-copy passthrough
            *)
                case "$positional_count" in
                    0) src_repo="$1"; positional_count=1; shift ;;
                    1) dest_repo="$1"; positional_count=2; shift ;;
                    *) break ;;  # extra positional = start of restic-copy passthrough
                esac ;;
        esac
    done

    if [[ -z "$src_repo" || -z "$dest_repo" ]]; then
        info "usage: $(basename "$0") copy [-c <credentials-file>] <src-repo> <dest-repo> [restic-copy args...]"
        info ""
        info "Copies snapshots from src-repo to dest-repo. If dest-repo has no"
        info "config yet, one is created (fresh GPG-encrypted password + minimal"
        info ".conf) and the destination is initialized on Spaces with the same"
        info "chunker parameters as the source (required for cross-repo dedup)."
        info ""
        info "-c/--credentials <file>: source additional values on top of"
        info "credentials.env when creating the destination repo. Same format"
        info "as credentials.env; the four identity values (SPACES_ENDPOINT,"
        info "SPACES_BUCKET, GPG_RECIPIENT, RESTIC_BIN) get frozen into the new"
        info "dest .conf. Access keys are used for the operation but never"
        info "propagated. Ignored if dest-repo already has a .conf."
        info ""
        info "Extra args pass through to 'restic copy' — use them to select"
        info "specific snapshot IDs or add flags like --tag."
        exit 1
    fi

    require_bin gpg
    require_bin openssl
    load_credentials

    local src_conf="$CONFIG_DIR/repos/$src_repo.conf"
    local src_pass="$CONFIG_DIR/passwords/$src_repo.pass.gpg"
    [[ -f "$src_conf" ]] || die "no config for source repo '$src_repo' at $src_conf"
    [[ -f "$src_pass" ]] || die "no password file for source repo '$src_repo' at $src_pass"

    # Read the source repo's resolved values in a subshell. Inheriting from
    # the parent means credentials.env defaults flow in; the source pass then
    # applies any per-repo overrides. Newline-separated so we can split.
    local _src_vals
    _src_vals=$(
        REPO_SUBPATH="$src_repo"
        # shellcheck disable=SC1090
        source "$src_conf"
        printf '%s\n%s\n%s\n' "$REPO_SUBPATH" "${SPACES_ENDPOINT:-}" "${SPACES_BUCKET:-}"
    )
    local src_subpath src_endpoint src_bucket
    { IFS= read -r src_subpath; IFS= read -r src_endpoint; IFS= read -r src_bucket; } <<< "$_src_vals"
    [[ -n "$src_endpoint" && -n "$src_bucket" ]] \
        || die "source repo '$src_repo' resolves to empty SPACES_ENDPOINT or SPACES_BUCKET (check credentials.env or the .conf)"
    local src_repo_url="s3:https://$src_endpoint/$src_bucket/$src_subpath"
    local src_pass_cmd="gpg --decrypt --quiet --batch $src_pass"

    local dest_conf="$CONFIG_DIR/repos/$dest_repo.conf"
    local dest_pass="$CONFIG_DIR/passwords/$dest_repo.pass.gpg"

    if [[ ! -f "$dest_conf" ]]; then
        [[ -e "$dest_pass" ]] && die "'$dest_repo' has no config but a password file exists at $dest_pass — refusing to overwrite. Remove it manually if you want to start fresh."

        # Apply -c overrides only for the dest-creation path. Src reading
        # already used the src .conf's own values; overrides shouldn't
        # retroactively change how we read it.
        apply_credentials_override "$creds_override"

        # Creating a new destination repo — need the same credentials that
        # cmd_init needs (GPG_RECIPIENT for password, SPACES_* for the dest URL).
        require_new_repo_creds

        info "'$dest_repo' has no config yet — creating one as a copy target of '$src_repo'"
        info "generating restic password and encrypting to '$GPG_RECIPIENT'..."
        generate_repo_password "$dest_pass"
        info "wrote $dest_pass"

        write_repo_conf "$dest_conf" "$dest_repo"
        info "wrote $dest_conf"

        local dest_repo_url="s3:https://$SPACES_ENDPOINT/$SPACES_BUCKET/$dest_repo"
        local dest_pass_cmd="gpg --decrypt --quiet --batch $dest_pass"

        info "initializing '$dest_repo' on Spaces with chunker params from '$src_repo'..."
        RESTIC_REPOSITORY="$dest_repo_url" \
        RESTIC_PASSWORD_COMMAND="$dest_pass_cmd" \
        RESTIC_FROM_REPOSITORY="$src_repo_url" \
        RESTIC_FROM_PASSWORD_COMMAND="$src_pass_cmd" \
            "$RESTIC_BIN" init --copy-chunker-params
    fi

    # Set up env: dest is primary, src is "from"
    load_repo "$dest_repo"
    export RESTIC_FROM_REPOSITORY="$src_repo_url"
    export RESTIC_FROM_PASSWORD_COMMAND="$src_pass_cmd"

    info "copying snapshots from '$src_repo' to '$dest_repo'..."
    "$RESTIC_BIN" copy "$@"
}

cmd_migrate() {
    local repo="${1:-}"
    if [[ -z "$repo" ]]; then
        info "usage: $(basename "$0") migrate <repo> [migration-name]"
        info ""
        info "Without a migration-name, lists migrations available for the repo."
        info "With one, applies it."
        info ""
        info "WARNING: applying a migration is ONE-WAY. Older restic versions"
        info "may no longer be able to read the repo afterwards. Always 'copy'"
        info "the repo to a scratch subpath and verify the new restic version"
        info "on the copy BEFORE migrating your primary."
        exit 1
    fi
    shift
    require_bin gpg
    load_credentials
    load_repo "$repo"
    "$RESTIC_BIN" migrate "$@"
}

run_check_one() {
    local repo="$1"
    info "=== check: $repo ==="
    load_repo "$repo"
    "$RESTIC_BIN" check
}

cmd_check() {
    local target="${1:-}"
    [[ -n "$target" ]] || die "usage: $(basename "$0") check <repo|all>"
    require_bin gpg
    load_credentials

    if [[ "$target" == "all" ]]; then
        run_all_repos run_check_one check
    else
        run_check_one "$target"
    fi
}

cmd_archive() {
    local repo="${1:-}"
    if [[ -z "$repo" ]]; then
        info "usage: $(basename "$0") archive <repo>"
        info ""
        info "Move a repo's local config and password file into"
        info "config/archive/<repo>-<UTC-timestamp>/ so they're out of the way"
        info "but still recoverable. Writes an archive.info manifest recording"
        info "when/what/where."
        info ""
        info "Does NOT touch the actual restic data in Spaces — that stays until"
        info "you delete the bucket subpath manually."
        exit 1
    fi

    local conf="$CONFIG_DIR/repos/$repo.conf"
    local pass="$CONFIG_DIR/passwords/$repo.pass.gpg"

    if [[ ! -f "$conf" && ! -f "$pass" ]]; then
        die "nothing to archive: no config or password file found for '$repo'"
    fi

    # Try to pick up Spaces info for the manifest, but don't require credentials
    # to be valid — user might be archiving because things are broken.
    # Layer: credentials.env first, then the repo's .conf (may override).
    local spaces_endpoint="(not set)"
    local spaces_bucket="(not set)"
    local subpath="$repo"
    if [[ -f "$CONFIG_DIR/credentials.env" ]]; then
        # shellcheck disable=SC1090,SC1091
        source "$CONFIG_DIR/credentials.env" 2>/dev/null || true
    fi
    if [[ -f "$conf" ]]; then
        REPO_SUBPATH="$repo"
        # shellcheck disable=SC1090
        source "$conf" 2>/dev/null || true
        subpath="$REPO_SUBPATH"
    fi
    [[ -n "${SPACES_ENDPOINT:-}" ]] && spaces_endpoint="$SPACES_ENDPOINT"
    [[ -n "${SPACES_BUCKET:-}"   ]] && spaces_bucket="$SPACES_BUCKET"

    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H%M%SZ")
    local archive_dir="$CONFIG_DIR/archive/${repo}-${timestamp}"

    [[ -e "$archive_dir" ]] && die "archive dir already exists: $archive_dir"

    mkdir -p "$archive_dir"
    chmod 700 "$archive_dir"

    local moved=0
    if [[ -f "$conf" ]]; then
        mv "$conf" "$archive_dir/"
        info "moved: $conf → $archive_dir/$(basename "$conf")"
        moved=$((moved + 1))
    fi
    if [[ -f "$pass" ]]; then
        mv "$pass" "$archive_dir/"
        info "moved: $pass → $archive_dir/$(basename "$pass")"
        moved=$((moved + 1))
    fi

    cat > "$archive_dir/archive.info" <<EOF
# spaces-backup archive manifest
archived_at:      $timestamp
original_repo:    $repo
spaces_endpoint:  $spaces_endpoint
spaces_bucket:    $spaces_bucket
spaces_subpath:   $subpath
restic_repo_url:  s3:https://$spaces_endpoint/$spaces_bucket/$subpath
EOF
    chmod 600 "$archive_dir/archive.info"

    info ""
    info "archived $moved file(s) for repo '$repo' → $archive_dir"
    info ""
    info "The restic data on Spaces still exists at:"
    info "  s3://$spaces_bucket/$subpath"
    info ""
    info "To also remove the remote data (irreversible), use one of:"
    info "  - the DigitalOcean web UI"
    info "  - 'mc rm --recursive --force <alias>/$spaces_bucket/$subpath'"
    info "  - 'aws s3 rm --recursive s3://$spaces_bucket/$subpath \\"
    info "        --endpoint-url https://$spaces_endpoint'"
    info ""
    info "The archive dir can be safely removed once you're sure nothing else needs it."
}

cmd_list_repos() {
    local names=()
    mapfile -t names < <(list_repo_names)
    if [[ ${#names[@]} -eq 0 ]]; then
        info "no repos configured (config dir: $CONFIG_DIR)"
        return 0
    fi
    printf '%s\n' "${names[@]}"
}

# --- Dispatch ---

[[ $# -gt 0 ]] || { usage; exit 1; }

cmd="$1"
shift

case "$cmd" in
    install)        cmd_install "$@" ;;
    init)           cmd_init "$@" ;;
    backup)         cmd_backup "$@" ;;
    restore)        cmd_restore "$@" ;;
    snapshots)      cmd_snapshots "$@" ;;
    prune)          cmd_prune "$@" ;;
    forget)         cmd_forget "$@" ;;
    copy)           cmd_copy "$@" ;;
    migrate)        cmd_migrate "$@" ;;
    check)          cmd_check "$@" ;;
    archive)        cmd_archive "$@" ;;
    list-repos)     cmd_list_repos "$@" ;;
    help|-h|--help) usage ;;
    *)              usage; die "unknown command: $cmd" ;;
esac
