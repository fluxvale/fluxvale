# fluxvale — the FluxVale CLI

Install apps from the FluxVale catalog, manage your instances, backups,
access, and wallet from the command line. A single self-contained
binary — no language runtime to install.

FluxVale is a managed platform for open-source apps: browse the catalog,
install, and an instance is running on its own HTTPS subdomain. The CLI
does what the web app does — for when you'd rather type.

## Install

One line, no root, no package manager, checksum-verified:

```sh
curl -fsSL https://github.com/fluxvale/fluxvale/releases/latest/download/install.sh | sh
```

Installs into `~/.local/share/fluxvale/versions/<version>` behind a
`current` symlink and puts a `fluxvale` shim in `~/.local/bin`. Re-running
the line upgrades in place and removes other installed versions. Pin a
release with `FLUXVALE_VERSION=<version>`.

Prefer to unpack by hand? Download the archive for your machine from
[GitHub Releases](https://github.com/fluxvale/fluxvale/releases), verify
it, and put `fluxvale` on your PATH (Linux):

```
grep <your-archive> SHA256SUMS | sha256sum -c -
```

On macOS: `grep <your-archive> SHA256SUMS | shasum -a 256 -c -`.

On Windows, download `windows-x86_64.zip` and compare by eye:

```
certutil -hashfile <your-archive> SHA256
```

Archives: `linux-amd64`, `linux-aarch64`, `macos-aarch64` (Apple
silicon), `windows-x86_64`. `.tar.gz` on unix, `.zip` on Windows.

## Sign in

```
fluxvale auth login     # prints a code, opens the approval page
                        # compare the code, click Approve
                        # the token lands in your OS keychain — done
```

The sign-in token never appears on screen; `fluxvale auth logout` removes it. A minted CI token is the exception by design: `fluxvale auth token` prints it once to stdout.

## Commands

| Command | What it does |
|---|---|
| `fluxvale auth login` | Sign in — the device flow (approve in the browser) |
| `fluxvale auth logout` | Remove the stored token |
| `fluxvale auth status` | Show who you're signed in as, and where the token lives |
| `fluxvale auth exec -- <command>` | Run a command with the stored token in its environment (`FLUXVALE_PAT`) |
| `fluxvale auth token --scopes <list> --ttl <duration>` | Mint a scoped, short-lived token for CI (printed once) |
| `fluxvale mcp login` | Sign in for MCP access with the device flow (approve in the browser) |
| `fluxvale mcp logout` | Remove the stored MCP credentials |
| `fluxvale mcp status` | Show MCP credential status and where it is stored |
| `fluxvale mcp serve` | Bridge an MCP client's stdio to the remote MCP server |
| `fluxvale whoami` | Show the signed-in user |
| `fluxvale apps list` / `apps show <slug>` | Browse the app catalog |
| `fluxvale instances list` | List your instances |
| `fluxvale instances status [id]` | One instance's status, or a verbose list |
| `fluxvale instances deploy --app <slug> [--env KEY=VALUE]` | Install an app — a new running instance, optionally with env vars |
| `fluxvale instances configure <id> [--env KEY=VALUE] [--remove KEY]` | Merge env vars on a live instance (values are write-only) |
| `fluxvale instances stop/start <id>` | Pause and resume an instance |
| `fluxvale instances restart <id>` | Roll a running app in place, a few seconds of unavailability, nothing charged |
| `fluxvale instances destroy <id> --confirm` | Delete an instance and ALL its data |
| `fluxvale backups configure <id> --endpoint … --bucket … --access-key-id …` | Point an instance's backups at your S3 |
| `fluxvale backups run <id>` | Run a backup now |
| `fluxvale backups status <id>` | Track the latest backup run |
| `fluxvale backups restore <id> --from <run> --confirm` | Restore the volume from a backup run (overwrites it) |
| `fluxvale access status/attach/detach/resume` | Private access to your instances over the gateway (`access create` is panel-first) |
| `fluxvale terraform import --org <slug> [--out <dir>]` | Write a Terraform import scaffold for an org's live resources |
| `fluxvale wallet balance` | Your prepaid wallet balance (org auto-resolved) |
| `fluxvale wallet runway` | How long your balance lasts at current spend |
| `fluxvale wallet ledger` | Your wallet ledger |
| `fluxvale topup` | Open the top-up page (`--open` launches the browser) |

Global flags: `--config <path>` (default
`<config dir>/fluxvale/config.toml` — put `base_url` there to point at
another environment), `--output json` for scripts.

## Use with an MCP client

Sign in once with `fluxvale mcp login`, then point the client at the bridge:

```json
{
  "mcpServers": {
    "fluxvale": { "command": "fluxvale", "args": ["mcp", "serve"] }
  }
}
```

The bridge speaks stdio on the client's side and the streamable HTTP transport on the other. It adds the stored access token to every request and refreshes the token itself, so the client never holds a credential. Only `fluxvale mcp login` stores credentials for it. The token from `fluxvale auth login` is not used.

## Building from source

A Rust toolchain pinned in `rust-toolchain.toml` — `rustup` reads it and
installs the exact version. Then the gates CI runs:

```
cd apps/cli
cargo build --release
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
cargo xtask openapi --check
# cargo-deny is a separate binary — ci.yml installs the pinned
# cargo-deny@0.20.2
cargo deny check licenses advisories
```
