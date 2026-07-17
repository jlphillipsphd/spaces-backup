# spaces-backup

Encrypted personal backups to DigitalOcean Spaces, wrapping [Restic](https://restic.net/).
Each backup set ("repo") has its own subpath under a shared Spaces bucket and its
own Restic password, encrypted at rest with your GPG key.

## How it works

- **Restic** does the heavy lifting: content-addressed deduplication, incremental
  snapshots, client-side AES-256 encryption, and retention.
- Restic's own encryption is password-based. Your password is a random
  `openssl rand -base64 32` string, encrypted with **your GPG key** and stored
  as `config/passwords/<repo>.pass.gpg`. `backup.sh` decrypts it on demand via
  `RESTIC_PASSWORD_COMMAND`, so the password only lives in memory during a
  Restic invocation.
- Multiple repos share one Spaces bucket, each under its own subpath
  (`s3://bucket/photos/`, `s3://bucket/docs/`, ...). Each repo has its own
  paths, exclusions, and retention policy.

## Prerequisites

- `restic` (>= 0.14)
- `gpg` with at least one secret key in your keyring
- `openssl`
- A DigitalOcean Space and an access key/secret pair that can read + write it

## First-time setup

```bash
./backup.sh install
```

This creates:

```
config/
├── credentials.env       # Spaces creds + GPG recipient (mode 600)
├── repos/                # one <repo>.conf per backup set
└── passwords/            # one <repo>.pass.gpg per backup set (mode 700 dir)
```

Edit `config/credentials.env`:

```sh
SPACES_ACCESS_KEY_ID="..."
SPACES_SECRET_ACCESS_KEY="..."
SPACES_ENDPOINT="nyc3.digitaloceanspaces.com"
SPACES_BUCKET="your-backup-bucket"
GPG_RECIPIENT="you@example.com"   # key must exist in your gpg keyring
```

## Adding a repo

```bash
./backup.sh init photos
```

This:

1. Generates a random Restic password with `openssl rand -base64 32`.
2. Encrypts it to `GPG_RECIPIENT` and writes it to `config/passwords/photos.pass.gpg`.
3. Writes a template `config/repos/photos.conf`.
4. Runs `restic init` against `s3://<bucket>/photos/`.

Now edit `config/repos/photos.conf` to set what gets backed up and how long
snapshots are kept:

```sh
REPO_SUBPATH="photos"
BACKUP_PATHS=(
    "$HOME/Pictures"
)
BACKUP_EXCLUDES=(
    "*.tmp"
    ".cache"
)
KEEP_LAST="10"
KEEP_HOURLY=""
KEEP_DAILY="14"
KEEP_WEEKLY="8"
KEEP_MONTHLY="12"

COMPRESSION="auto"    # off | auto | max — see Compression below
```

## Compression

Restic supports three compression modes, controlled by `RESTIC_COMPRESSION`:

| Mode   | Algorithm      | Notes                                    |
|--------|----------------|------------------------------------------|
| `off`  | none           | Fastest, largest storage                 |
| `auto` | zstd level 3   | Restic's default, good speed/size balance |
| `max`  | zstd level 11  | Slower on backup, tightest storage       |

The per-repo `COMPRESSION` in `<repo>.conf` sets this. `auto` is the default —
good speed/size trade-off for a mixed workload. Bump to `max` for text-heavy
repos (code, documents, configs) if you don't mind the slower backups. Drop to
`off` for repos dominated by already-compressed data (photos, video, archives)
where recompression just burns CPU without shrinking anything.

**Only affects new writes.** Changing `COMPRESSION` in a `.conf` doesn't
recompress data that's already in the Space. To repack existing packs into
the new mode, run this once against the repo (from the project directory):

```bash
# Load creds/repo env the same way the script does, then run restic directly:
set -a && source config/credentials.env && set +a
export AWS_ACCESS_KEY_ID="$SPACES_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$SPACES_SECRET_ACCESS_KEY"
export AWS_DEFAULT_REGION="us-east-1"
export RESTIC_REPOSITORY="s3:https://$SPACES_ENDPOINT/$SPACES_BUCKET/testing"
export RESTIC_PASSWORD_COMMAND="gpg --decrypt --quiet --batch config/passwords/testing.pass.gpg"
export RESTIC_COMPRESSION="max"

restic prune --repack-uncompressed
```

Substitute your repo name for `testing`. This can take a while for large
repos — restic reads every pack, recompresses, and rewrites.

## Daily usage

```bash
./backup.sh backup photos       # one repo
./backup.sh backup all          # every configured repo
./backup.sh snapshots photos    # list snapshots
./backup.sh list-repos          # list configured repos
./backup.sh prune photos        # apply retention to one repo
./backup.sh prune all           # apply retention to every repo
./backup.sh check photos        # verify repo integrity
./backup.sh check all           # verify every repo
```

### Previewing retention policies

`forget` passes trailing args through to `restic forget`, so you can preview
what a policy *would* keep without touching the repo:

```bash
# What would --keep-daily 1 keep? (safe: --dry-run)
./backup.sh forget photos --keep-daily 1 --dry-run

# Same but for weekly:
./backup.sh forget photos --keep-weekly 1 --dry-run
```

Without `--dry-run`, `restic forget` **removes snapshots** (their pack data
stays until you run `prune`), so always include `--dry-run` unless you know
what you're doing.

## Restoring

`--target` is **required** to prevent accidental overwrites.

```bash
# Preview into a scratch directory (safe):
./backup.sh restore photos latest --target /tmp/restore-preview

# Restore a specific subpath only:
./backup.sh restore photos latest \
    --target /tmp/restore-preview \
    --include /home/you/Pictures/2024

# Restore in-place to original absolute paths (overwrites!):
./backup.sh restore photos latest --target /
```

Snapshot IDs come from `./backup.sh snapshots <repo>`. Use `latest` for the
most recent snapshot for the current host.

## Scheduling with cron

Example: nightly backup at 02:00, weekly prune on Sundays at 03:00, monthly check on the 1st.

```cron
0 2 * * *   /path/to/spaces-backup/backup.sh backup all >> /var/log/spaces-backup.log 2>&1
0 3 * * 0   /path/to/spaces-backup/backup.sh prune  all >> /var/log/spaces-backup.log 2>&1
0 4 1 * *   /path/to/spaces-backup/backup.sh check  all >> /var/log/spaces-backup.log 2>&1
```

Two things to watch under cron:

- **GPG agent.** If your GPG key has a passphrase, cron won't have an agent
  running to prompt you. Either use a passphrase-less backup key, or ensure
  `gpg-agent` is running and cached (e.g. via a login systemd user session).
- **PATH.** cron's PATH is minimal. If `restic`, `gpg`, or `openssl` live in
  a non-standard location, set `PATH=...` at the top of your crontab.

## Per-repo config

Configuration is split between two kinds of values, treated differently:

**Access keys — runtime only, one central place.** `SPACES_ACCESS_KEY_ID`
and `SPACES_SECRET_ACCESS_KEY` live only in `credentials.env` and are
consulted at runtime for every operation. Rotating them is a single-file
change that immediately applies to every repo.

**Identity values — frozen at creation.** `SPACES_ENDPOINT`, `SPACES_BUCKET`,
`GPG_RECIPIENT`, and `RESTIC_BIN` get resolved when a repo is created (via
`init` or `copy`) and written directly into that repo's `.conf`. Changing
the defaults in `credentials.env` later does NOT affect existing repos —
they keep pointing at whatever bucket/endpoint/key they were created with.
This prevents surprise breakage when defaults drift, at the cost of a
per-repo edit if you ever want to move an existing repo.

**Per-creation overrides:** pass `-c <file>` (or `--credentials <file>`) to
`init` or `copy` to source additional values on top of `credentials.env` for
that single operation. The file uses the same shell-variable format as
`credentials.env`; only the four identity values (plus access keys, if
present) are consulted. Whatever the four resolve to gets frozen into the
new repo's `.conf`.

```bash
# Create a repo encrypted to a work-only GPG key, in a different bucket:
cat > /tmp/work-repo.env <<'EOF'
GPG_RECIPIENT="work-key@company.example.com"
SPACES_BUCKET="work-backups"
EOF
./backup.sh init -c /tmp/work-repo.env work-docs
rm /tmp/work-repo.env
```

Order-independent — `init myrepo -c file` and `init -c file myrepo` both work.

**Editing a repo after creation:** everything except access keys lives in
the `.conf`, so a change is `${EDITOR} config/repos/myrepo.conf` and it's
done. No relayering, no surprises.

**Rotating access keys:** edit `credentials.env`. Every repo immediately
uses the new key on its next operation. Nothing to touch in any `.conf`.

### What if I want to also freeze access keys per repo?

You can hand-add `SPACES_ACCESS_KEY_ID` / `SPACES_SECRET_ACCESS_KEY` to a
`.conf` and they'll be picked up by `load_repo` — the runtime layering
supports it. But this is an escape hatch for unusual cases (bucket-scoped
keys, isolating one repo from a compromised default key). The intended
default is one set of access keys shared across all repos.

### Existing repos (before this change)

Repos created before freeze-at-creation was added have sparse `.conf` files
that don't include the identity values — those pick up defaults from
`credentials.env` at runtime as they always did. You can migrate one to the
new self-contained model by editing its `.conf` and adding the four values
explicitly. No forced migration; both styles coexist.

## Remote backups (SSH push)

You can back up files that live on an SSH-accessible host without installing
this script (or leaving any credentials) on that host. Only the `backup`
subcommand talks to the remote — everything else (`snapshots`, `restore`,
`check`, `prune`, `forget`, `copy`, `migrate`) runs locally against Spaces
regardless of where the repo's source data lives.

### Threat model — what this protects, what it doesn't

**Protects against:**
- Persistent credentials or GPG keys on the remote's disk. Nothing sensitive
  is left behind between backups.
- Future compromise of the remote leaking the current password — an attacker
  would only get access during a live backup, not by reading files afterwards.

**Does NOT protect against a hostile root on the remote *during* the backup:**
- They can attach a debugger to the running `restic` process and extract the
  password from memory.
- They can substitute a fake `restic` binary in `PATH`.
- They can already read all the files being backed up — those live on their
  machine.

Use this when you don't want persistent credentials on a shared or
semi-trusted host, but you accept that a compromised host can be dangerous
during any given backup run. If root on the remote is actively malicious,
don't run backups there at all.

### Enable remote mode on a repo

Add one line to `config/repos/<repo>.conf`:

```sh
REMOTE_HOST="user@webserver.example.com"
```

`BACKUP_PATHS` and `BACKUP_EXCLUDES` in the same `.conf` now refer to paths on
the *remote* host. Everything else in the config stays the same (retention,
compression, subpath).

Host-specific SSH options (non-standard port, custom identity file, jump
host, etc.) go in `~/.ssh/config`, not in this project's config. The script
just uses `ssh $REMOTE_HOST` and relies on your SSH config to do the right
thing. For example:

```
# ~/.ssh/config
Host webserver
    HostName webserver.internal.example.com
    Port 2222
    User backupuser
    IdentityFile ~/.ssh/backup_key
```

Then `REMOTE_HOST="webserver"` in the repo's `.conf` is enough.

### What happens during `./backup.sh backup <repo>`

1. `rsync -a $RESTIC_BIN <remote>:~/.cache/spaces-backup/restic` — copies the
   *pinned* restic binary to the remote. Incremental, so it only re-transfers
   when your local binary changes. This gives you version-consistency across
   every host from a single update on the coordinator.
2. GPG-decrypts the repo password locally (you'll be prompted for your GPG
   passphrase if it's not already cached in `gpg-agent`).
3. Builds a small bash script (all values `printf %q`-quoted) that `export`s
   Spaces credentials + `RESTIC_PASSWORD`, then invokes the remote restic
   binary with the paths and excludes from the `.conf`.
4. Pipes that script into `ssh -T <remote> bash -s`. The password and creds
   live only inside the remote bash process's memory. When the SSH session
   ends, they're gone.

**Requirements on the remote:** an `rsync` binary, an `ssh` daemon (obviously),
write access to the SSH user's home directory. No root needed. No package
manager access needed. Same architecture as the coordinator (since we're
copying the exact binary — `RESTIC_BIN` must be an amd64 restic if your
remotes are amd64).

### Automation tradeoffs

Ephemeral credentials and hands-off scheduling pull in opposite directions.
Pick per remote:

- **Attended.** Manually run `./backup.sh backup <repo>` when you want a
  backup. You enter your GPG passphrase; the backup runs. Most secure, least
  hands-off.
- **Coordinator cron.** Your laptop (or a home server you trust) runs cron.
  It has your GPG key and your Spaces credentials. `gpg-agent` caches your
  passphrase (either unlocked at login, or loaded from a stored passphrase
  file at boot). Cron runs `./backup.sh backup all` nightly, which SSHes into
  each remote in turn. Remote hosts see no persistent secrets. Requires the
  coordinator to be awake at cron time.
- **Trusted coordinator, per-remote-untrusted.** If you have one machine you
  fully control (a home server), put everything there. Untrusted remotes stay
  clean. This is usually the best fit if you have such a machine.

`./backup.sh backup all` iterates through every configured repo — local and
remote — using whatever `backup` mode each `.conf` specifies. That's usually
what you want for a nightly cron entry.

### Cleaning up a decommissioned remote

The only trace this script leaves on a remote is `~/.cache/spaces-backup/`
(containing the restic binary). To remove it fully:

```bash
ssh <remote> 'rm -rf ~/.cache/spaces-backup/'
```

Then `./backup.sh archive <repo>` locally to move the config/password aside.
Remote data in Spaces stays until you delete the bucket subpath manually
(see the archive section for that recipe).

## Archiving a repo

When you're done with a repo (e.g. a scratch copy used for an upgrade test),
you can move its local config and password out of the way — reversibly —
without touching the remote data:

```bash
./backup.sh archive testing-upgrade-scratch
```

This moves both files into `config/archive/testing-upgrade-scratch-<UTC-timestamp>/`
along with an `archive.info` manifest recording the timestamp, original repo
name, and the Spaces path where the restic data still lives. To reverse it,
just `mv` the `.conf` and `.pass.gpg` back into `config/repos/` and
`config/passwords/`.

**The archive command deliberately does not delete the remote data.** The whole
point is reversibility — if the archive command wiped Spaces subpaths, a
misspelled repo name could quietly destroy real backups. The script prints the
exact `mc` / `aws s3 rm` commands you'd need to remove remote data manually,
so it's a two-step decision: archive first, delete remote data later (or
never).

To fully clean up an archived repo:

```bash
# 1. Confirm nothing needs the local archive dir anymore, then:
rm -rf config/archive/testing-upgrade-scratch-2026-07-16T153000Z/

# 2. Delete the remote data (irreversible!) — pick one:
mc rm --recursive --force <alias>/<bucket>/testing-upgrade-scratch
# or
aws s3 rm --recursive s3://<bucket>/testing-upgrade-scratch \
    --endpoint-url https://<region>.digitaloceanspaces.com
```

## Version pinning

Restic's on-disk repository format is versioned. Repo format v2 (introduced in
restic 0.14) supports compression; earlier versions used v1. **Newer restic
versions can always read older repos**, but a repo migrated to a future format
(via `restic migrate ...`) can no longer be read by older versions. In restic's
whole history there's been exactly one format bump (v1 → v2), and it's
opt-in — restic never migrates silently.

Still, the safest posture for personal backups is: **don't let system package
updates silently swap out the restic binary you've been trusting for years**.
Since restic ships as a single static Go binary, pinning is trivial.

### Setup

1. Download the specific restic version you want from
   [github.com/restic/restic/releases](https://github.com/restic/restic/releases)
   (e.g. `restic_0.16.4_linux_amd64.bz2`).
2. Unpack it into the project:
   ```bash
   mkdir -p bin
   bunzip2 -c ~/Downloads/restic_0.16.4_linux_amd64.bz2 > bin/restic-0.16.4
   chmod +x bin/restic-0.16.4
   ```
3. Point `RESTIC_BIN` at it in `config/credentials.env`:
   ```sh
   RESTIC_BIN="/absolute/path/to/spaces-backup/bin/restic-0.16.4"
   ```
   (Use an absolute path — `credentials.env` is sourced from arbitrary working
   directories under cron.)

`backup.sh` will now use exactly that binary for every restic call, regardless
of what `apt`/`brew`/etc. does to the system `restic`.

### Upgrading safely

When a new restic release comes out and you want to move to it:

1. Download the new version alongside the old (`bin/restic-0.17.0`).
2. **Test it on a copy of one repo first** — never point a new restic at your
   only copy of a repo you can't reconstruct. Use the `copy` subcommand to
   clone a repo into a scratch subpath:
   ```bash
   # Still using the old restic pin: clone testing → testing-upgrade-scratch.
   # 'copy' auto-creates the dest config, generates its password, and inits
   # the destination with matching chunker parameters.
   ./backup.sh copy testing testing-upgrade-scratch
   ```
3. Point `RESTIC_BIN` at the new binary *temporarily* and exercise it against
   the scratch copy:
   ```bash
   RESTIC_BIN=./bin/restic-0.17.0 ./backup.sh check testing-upgrade-scratch
   RESTIC_BIN=./bin/restic-0.17.0 ./backup.sh restore testing-upgrade-scratch latest --target /tmp/upgrade-test
   ```
4. If both succeed, flip `RESTIC_BIN` in `credentials.env` to the new version
   permanently. Remove the scratch config/password/subpath when you're done.
5. **Only if the new release announces a repo format change** (rare — restic
   has done this once, v1 → v2 for compression), consider running the
   migration. Check what's available first:
   ```bash
   ./backup.sh migrate testing
   # Then, only after testing on the copy:
   ./backup.sh migrate testing upgrade_repo_v2   # example — substitute the real name
   ```
   Applying a migration is **one-way**: older restic versions may no longer be
   able to read the repo afterwards. This is why steps 1-4 exist — you should
   have proven the new restic works against a scratch copy before touching your
   primary repo. And if you're pinning `RESTIC_BIN`, you may not need to
   migrate at all — the whole point of pinning is that you control when you
   move to a newer format.
4. **Never run `restic migrate`** unless you understand the consequences. This
   script never calls it — you'd have to do it by hand.

### Which restic version am I actually using?

```bash
grep -E '^RESTIC_BIN=' config/credentials.env    # your pinned setting (or absent)
"${RESTIC_BIN:-restic}" version                  # ask the binary itself
```

## Gotchas

- **GPG key trust.** The script encrypts passwords with `--trust-model always`
  so it works on fresh systems where your own key still shows `[ unknown]`
  trust in `gpg -k`. If you'd rather have GPG enforce trust checks normally,
  mark your key as ultimately trusted once:
  ```
  gpg --edit-key <your-key-id>
  > trust
  > 5      # ultimate
  > y
  > quit
  ```
  Then you can safely remove `--trust-model always` from `backup.sh` if you want.
- **Do not set S3 lifecycle rules on the bucket path used by a Restic repo.**
  Restic's pack files reference each other; bucket-level expiration can corrupt
  the repository. Use Restic's own retention (`KEEP_*` in the repo `.conf`,
  applied by `./backup.sh prune`) instead.
- **Back up your GPG key.** Losing it means losing access to every Restic
  password, and thus every backup. Export it (`gpg --export-secret-keys`) and
  store the export somewhere safe and separate — not in this repo.
- **The Restic passwords are also worth backing up separately** if you don't
  fully trust GPG-only recovery. `restic key add` lets you attach an extra
  password to a repo without losing the original.
- **Restic snapshots are tagged by hostname by default.** If you back up the
  same repo from multiple machines, `restic snapshots --host <name>` filters
  the view. `--host` can also be passed to `restic backup` to override.
- **Config file access.** `credentials.env`, `repos/*.conf`, and
  `passwords/*.pass.gpg` are all chmod 600 by the script. The `passwords/`
  directory is chmod 700. Don't commit the `config/` directory to a public
  repo — add it to `.gitignore` if you version this project.

## Layout reference

```
spaces-backup/
├── backup.sh
├── README.md
└── config/
    ├── credentials.env
    ├── repos/
    │   ├── photos.conf
    │   └── docs.conf
    └── passwords/
        ├── photos.pass.gpg
        └── docs.pass.gpg
```
