# Rhumbline

Rhumbline connects local clients to the installed Claude Code CLI.
Use `POST /v1/messages` for Anthropic clients such as Emacs gptel. The
client supplies history and runs its own tools. Use `POST /turn` for a
Claude Code session with CLI-managed tools and history.

## Install as a service

Rhumbline runs in the background under your account and starts automatically
when you log in. It supports Linux with systemd (x86-64 or ARM64) and
macOS (launchd, Apple Silicon or Intel). Intel macOS requires a release
with an `x86_64-darwin` archive (absent in v0.1.1).

1. Install [Claude Code](https://claude.com/product/claude-code). Run `claude`
   in a terminal, sign in, then exit Claude Code.
2. Run this command as your regular user, without `sudo`.

   ```sh
   curl -fsSL https://github.com/kamysh/rhumbline/releases/latest/download/install.sh | sh
   ```

   The [installer](install.sh) verifies the download against the release
   checksum, installs `~/.local/bin/rhumbline` and starts the service.
   You can close the terminal. Run the command again to update.

3. Check the connection without sending a prompt to Claude.

   ```sh
   curl --unix-socket "$HOME/.local/run/rhumbline/agent.sock" http://localhost/v1/cache/stats
   ```

   You should see JSON with cache statistics. By default only your account
   can connect, and Rhumbline opens no TCP port.

Claude starts in your home folder by default. To use a project folder,
run `export RHUMBLINE_WORKDIR="$HOME/path/to/project"` before installing
or updating. This sets the working directory for every client.

### Install with Home Manager

If you manage your account with Nix, skip the shell installer. Add
`rhumbline.url = "github:kamysh/rhumbline";` to your flake inputs and
include `rhumbline` in the arguments to `outputs`. Add these entries to
your Home Manager `modules` list (or `home-manager.sharedModules` on nix-darwin).

```nix
rhumbline.homeModules.default
({ pkgs, ... }: {
  services.rhumbline = {
    enable = true;
    claudePackage = pkgs.claude-code;
    # workingDirectory = "/absolute/path/to/project";
    # settings.max_workers = 4;
  };
})
```

Home Manager and `nix build` use the precompiled release pinned in
[`release.json`](release.json). Nix verifies the archive hash for your platform.
Run `nix flake update rhumbline` in the consuming flake to pick up a new pin.
If the archive is missing, evaluation fails. To build from source explicitly,
set `services.rhumbline.package = rhumbline.packages.${pkgs.stdenv.hostPlatform.system}.source;`.

Use a package set that permits Claude Code's unfree license. Apply your
configuration and run the connection check above. Home Manager manages
the service and binary. To uninstall, remove the entries and rebuild.
On macOS the Home Manager agent label is `org.nix-community.home.rhumbline`.

### Manage the service

On Linux, run these commands individually as needed.

```sh
systemctl --user status rhumbline
journalctl --user -u rhumbline -n 50
systemctl --user restart rhumbline
systemctl --user stop rhumbline
```

On macOS, use the corresponding commands below. The last command unloads
the service until your next login. Run the installer again to start it sooner.

```sh
launchctl print "gui/$(id -u)/com.github.kamysh.rhumbline"
tail -n 50 "$HOME/Library/Logs/rhumbline.log"
launchctl kill SIGTERM "gui/$(id -u)/com.github.kamysh.rhumbline"
launchctl bootout "gui/$(id -u)/com.github.kamysh.rhumbline"
```

<details>
<summary>Uninstall Rhumbline and keep your configuration</summary>

Linux

```sh
systemctl --user disable --now rhumbline.service
rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/rhumbline.service" "$HOME/.local/bin/rhumbline"
systemctl --user daemon-reload
```

macOS

```sh
launchctl bootout "gui/$(id -u)/com.github.kamysh.rhumbline"
rm -f "$HOME/Library/LaunchAgents/com.github.kamysh.rhumbline.plist" "$HOME/.local/bin/rhumbline"
```

</details>

## Emacs with gptel

With gptel installed and curl enabled, evaluate this in Emacs and run
`M-x gptel`.

```elisp
(require 'gptel)
(require 'gptel-anthropic)
(require 'org-id)

(defvar-local rhumbline-conversation nil)
(defun rhumbline-headers (info)
  (with-current-buffer (plist-get info :buffer)
    (unless rhumbline-conversation
      (setq rhumbline-conversation (org-id-uuid)))
    (list (cons "Rhumbline-Conversation" rhumbline-conversation))))

(setq gptel-backend
      (gptel-make-anthropic "Rhumbline"
        :protocol "http" :host "localhost"
        :header #'rhumbline-headers
        :curl-args (list "--unix-socket"
                         (expand-file-name "~/.local/run/rhumbline/agent.sock")
                         "--noproxy" "*")
        :key "local" :stream t
        :models '(claude-sonnet-5-6))
      gptel-model 'claude-sonnet-5-6)
```

The socket checks your user ID. Each Emacs buffer gets a UUID on its first
request. The placeholder key satisfies gptel. For loopback HTTP, remove
`:curl-args`, set `:host "127.0.0.1:3456"` and add
`(cons "x-api-key" (getenv "RHUMBLINE_TOKEN"))` to the list returned by
`rhumbline-headers`. Use the same local secret in Emacs and Rhumbline.
Choose a model available to your CLI.

### Conversation dispatch

Each listener keeps up to 16 Claude processes for Messages requests by default. An idle
process can continue a conversation when the history through the last
assistant answer, model, system instructions, tools and token limit match.
The optional `Rhumbline-Conversation` header further restricts reuse to
the same ID. Without it, identical histories and settings can share an idle
worker. The ID is a routing hint and grants no access.

Concurrent requests use different workers, including branches of the
same conversation. When full, the pool evicts the oldest idle worker or
returns HTTP 503 if every worker is busy. A disconnected client cancels
its unfinished turn. Closing a completed HTTP connection leaves the CLI
available for the next turn.

## Configuration

Rhumbline reads `$XDG_CONFIG_HOME/rhumbline/config.toml` at startup,
defaulting to `~/.config/rhumbline/config.toml`. The file is optional.
To choose a different file, run `rhumbline --config FILE`.
An explicit file must exist. Restart Rhumbline to apply changes.

### Claude executable

Rhumbline checks for Claude Code in this order.

1. An absolute path on the command line, after any `--config FILE` and before listener options.
2. The top-level `claude` setting in `config.toml`.
3. The first executable named `claude` on `PATH`.

Running `rhumbline` without arguments uses the configured path if present.
If an explicit path is missing or non-executable, startup fails without
falling back to `PATH`. Place the optional setting before any table headers.

```toml
claude = "/home/alice/.local/bin/claude"
```

### Default configuration

By default Rhumbline listens only on the private Unix socket at
`$HOME/.local/run/rhumbline/agent.sock`. It creates missing directories
with mode `0700`, opens no TCP port and requires no `RHUMBLINE_TOKEN`.
These defaults match the active settings in
[config.example.toml](config.example.toml).

```toml
max_workers = 16

[timeouts]
idle = "1h"
request = "5m"
tool = "1h"
read = "30s"

[unix]
```

- `max_workers` limits each listener's Messages pool to 1–256 processes.
  With all three listeners enabled, the default allows up to 48 workers in total.
  Each listener accepts up to 16 concurrent connections.
- `read` covers the entire incoming request, including the TLS handshake.
- `request` limits CLI stdout inactivity on both endpoints. Each chunk
  restarts the timer. An ongoing stream can run longer than this value.
- `idle` controls how long to keep a completed Messages worker.
  The legacy `RHUMBLINE_IDLE_SECONDS` environment variable overrides it.
- `tool` controls how long to wait for client tool results and defaults to
  the effective idle timeout when omitted. After expiry the next request
  reconstructs context from the supplied history.

Timeouts accept whole seconds or a quoted integer with one suffix
(`s`, `m`, `h`), up to 24 hours. Zero disables reuse for the corresponding
`idle` or `tool` phase. Both `read` and `request` must be positive.
Unknown keys and invalid values prevent startup. The worker lifetime
does not set the upstream prompt cache lifetime.

### Listeners

Include one or more listener tables in `config.toml`. This example starts
all three. Replace the paths with yours and create the socket directory
with mode `0700`. TOML paths are literal, so use absolute paths without
`~` or shell variables.

```toml
[http]
port = 3456

[https]
port = 3457
cert = "/home/alice/.config/rhumbline/cert.pem"
key = "/home/alice/.config/rhumbline/key.pem"

[unix]
path = "/home/alice/.local/run/rhumbline/agent.sock"
```

For manual testing, stop the service first and set `RHUMBLINE_TOKEN` for TCP.

```sh
rhumbline
```

HTTP and HTTPS bind to `127.0.0.1`. Each port is an integer from 0 to
65535. Use 0 for an automatically assigned port. Fixed ports must differ.
Use `[unix]` without a path for the default socket or set `path` to
an absolute path in an existing private directory. If any listener fails
to start, Rhumbline shuts down the others and exits with an error.

HTTP, HTTPS and Unix sockets have independent session registries, Claude
worker pools and cache counters. Even identical conversation IDs and
messages cannot reuse a worker on another listener. All three use the
same Claude login and working directory. Upstream cache behavior remains
under Claude's control.

Without any listener tables Rhumbline uses the default Unix socket.
Adding only `[http]` or `[https]` disables that socket. Include `[unix]`
alongside either table to keep it.
Supplying a port, `--https` or `--socket` on the command line selects just
that listener for the run. Other configuration settings still apply.

## Run with a specific listener

Stop the background service first and add `~/.local/bin` to your `PATH`.
Start Rhumbline from the
directory where Claude should work. The examples below select a single
listener from the command line.

### Unix domain socket

Reserve an absolute path for Rhumbline inside a private directory you own. The socket
has mode `0600`. Rhumbline checks the connecting user's ID, so requests from
your account need no bearer token. This mode opens no TCP port.

```sh
mkdir -p -m 700 "$HOME/.local/run/rhumbline"
socket="$HOME/.local/run/rhumbline/agent.sock"
rhumbline --socket "$socket" &
server=$!
curl --unix-socket "$socket" --no-buffer --fail-with-body \
  http://localhost/turn --data-binary 'Summarize this project.'
kill "$server"
wait "$server"
```

SIGINT and SIGTERM remove the listener's own socket. After a crash or reboot,
start Rhumbline normally. It reclaims a single-link socket owned by your user
with mode `0600` only if a nonblocking connection returns `ECONNREFUSED` and
the device and inode still match. A live listener, an inconclusive probe,
a symlink or a regular file prevents startup.

Rhumbline locks the private directory from the path check through `listen`,
so two starting instances cannot mistake each other for a crashed listener.
The lock is advisory. Keep this path dedicated to Rhumbline. Other software
that ignores the lock could be between `bind` and `listen` or replace the
path during recovery.

### Loopback HTTPS

Use `--https CERT KEY [port]` with a PEM certificate chain and matching
unencrypted PEM private key. Rhumbline loads them at startup and listens on
`127.0.0.1` using TLS 1.2 or newer. The bearer token authenticates clients.
The default port is 3456. Restart the server after renewing the certificate.

For a local test, use OpenSSL 3 to generate a one-day certificate in a
private temporary directory. Pass it to curl as the trust anchor.

```sh
certdir=$(mktemp -d)
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc \
  -days 1 -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 \
  -keyout "$certdir/key.pem" -out "$certdir/cert.pem"
export RHUMBLINE_TOKEN="$(openssl rand -hex 32)"
rhumbline \
  --https "$certdir/cert.pem" "$certdir/key.pem" 3457 &
server=$!
curl --no-buffer --fail-with-body --cacert "$certdir/cert.pem" \
  -H "Authorization: Bearer $RHUMBLINE_TOKEN" \
  https://127.0.0.1:3457/turn --data-binary 'Summarize this project.'
kill "$server"
rm "$certdir/key.pem" "$certdir/cert.pem"
rmdir "$certdir"
```

### Loopback HTTP

A holder of the local bearer token can start agent turns in the server's
working directory. Keep the token private.

```sh
export RHUMBLINE_TOKEN="$(openssl rand -hex 32)"
rhumbline 3456 &
server=$!
```

Send two turns from the same shell. The first response supplies the session
UUID. Pass it back with just the next prompt to continue the conversation.

```sh
headers=$(mktemp)
curl --no-buffer --fail-with-body -D "$headers" http://127.0.0.1:3456/turn \
  -H "Authorization: Bearer $RHUMBLINE_TOKEN" \
  -H 'Content-Type: text/plain' \
  --data-binary 'Summarize the README in this directory.'
session=$(awk '/^Rhumbline-Session:/ {sub(/\r$/, ""); print $2}' "$headers")
rm "$headers"
curl --no-buffer --fail-with-body http://127.0.0.1:3456/turn \
  -H "Authorization: Bearer $RHUMBLINE_TOKEN" \
  -H "Rhumbline-Session: ${session:?Missing session ID}" \
  --data-binary 'Expand on the first point in your summary.'
kill "$server"
```

The listener binds to IPv4 loopback. Pass 0 instead of 3456 to
choose an unused port. The token authenticates local requests and is removed
from the child environment. The CLI uses its existing login and settings.

## Messages protocol

Send an HTTP/1.1 JSON request with a Content-Length up to 4 MiB. On
TCP, supply the local token in `x-api-key` or as a bearer token.

```sh
curl --unix-socket "$socket" -N http://localhost/v1/messages \
  -H 'Content-Type: application/json' \
  -d '{"model":"sonnet","max_tokens":1024,"stream":true,"messages":[{"role":"user","content":"Hello"}]}'
```

- Omit `stream` for a JSON message. Streaming uses server-sent events
  from `message_start` through `message_stop`. A CLI failure before the
  first event returns HTTP 502. CLI inactivity before the response starts
  returns HTTP 504. Once streaming begins, Rhumbline reports either
  failure with an SSE `error` event.
- Supply the full conversation, ending with a user message. Reused workers
  receive only the new prompt or tool results. On a cold start with prior
  history, the CLI receives a JSON transcript in one prompt to avoid extra
  generations. CLI session persistence on disk is disabled.
- Include client tools with `name`, `description` and `input_schema`.
  Rhumbline advertises them over the CLI's bidirectional SDK MCP interface
  and disables built-in CLI tools. For each `tool_use`, return a matching
  `tool_result` in the next user message. The client controls whether calls
  run. Send results without extra text to continue the waiting process.
- This implements a subset of Messages. Text and tool blocks are supported.
  Images, documents, sampling parameters and custom stop sequences are
  unsupported. The CLI controls the effective token limit. Forced tool
  choice is a prompt instruction. System instructions and tool schemas
  are limited to 100,000 bytes each. System instructions appear in the
  CLI arguments. Tool schemas travel over stdin.

## Cache statistics

Use `GET /v1/cache/stats` on the same listener with the same authentication
as Messages. Omit the conversation header for that listener's totals since
startup. The `server` scope covers only the listener you queried.
To inspect one gptel chat, use the value of `rhumbline-conversation` in
that buffer as the header value.

```sh
socket="$HOME/.local/run/rhumbline/agent.sock"
curl -sS --unix-socket "$socket" http://localhost/v1/cache/stats | jq
curl -sS --unix-socket "$socket" http://localhost/v1/cache/stats \
  -H "Rhumbline-Conversation: $conversation_id" | jq
```

Each completed Messages response contributes its final usage once. This
includes tool requests. The counters exclude interrupted streams, CLI
background requests and `/turn`. They measure reported usage at the
bridge and cannot determine subscription charges.

- `total_input_tokens` adds uncached `input_tokens`, `cache_read_input_tokens`
  and `cache_creation_input_tokens`. The token-weighted `cache_hit_ratio`
  divides reads by this total and is null when the total is zero.
- `cache_creation` splits writes into `ephemeral_5m_input_tokens`,
  `ephemeral_1h_input_tokens` and `unknown_ttl_input_tokens`. The buckets
  describe write lifetimes. Claude does not report the time remaining on
  a cached prefix here.
- Counters for the 256 most recently updated conversation IDs survive
  worker eviction in memory. A missing ID returns zero counters. Server
  totals include requests without an ID. Restarting clears all counters.

## Turn protocol

- Send one HTTP/1.1 `POST /turn` per connection with `Content-Length`, up to
  8 KiB of headers and 1–65536 bytes of prompt text. The listener accepts up
  to 16 simultaneous connections.
- Omit `Rhumbline-Session` to start a conversation with `--session-id`.
  Send one UUID to resume with `--resume`. Duplicate or malformed IDs
  return 400. The CLI resolves the ID against its own saved sessions, so
  resumption works across bridge restarts when the CLI retains the history.
  Rhumbline reserves two UUID bits to identify the originating transport.
  A session ID from another listener returns 404.
- Each listener allows one active turn per UUID. A concurrent turn for that
  ID returns 409 until the earlier process exits, including during cancellation.
  Different sessions can run concurrently.
- Rhumbline passes only the new prompt through stdin to
  `claude -p --verbose --output-format stream-json --include-partial-messages`
  with the session option above.
  Parse complete lines across HTTP chunk boundaries. Inspect the CLI's result
  event for the agent outcome.
- A successful CLI exit completes the HTTP stream. A failure before output
  returns 502. Failure during output leaves the chunked response incomplete.
- Disconnecting requests termination of the CLI child. Rhumbline also stops
  a turn if its stdout would exceed 8 MiB. This bounds queued output even
  for slow readers. Clients should set a timeout for stalled turns.

## Development

```sh
nix flake check
nix build .#source
nix develop -c bash tests/bridge.sh ./result/bin/rhumbline
```

### Behavioral specification and conformance

Run `nix flake check` to type-check [Rhumbline.agda](spec/Rhumbline.agda)
and its imports in safe mode, run the Unix integration suite, check startup
and static linkage, and compare the source executable with Agda. To run
the comparisons against the release build separately, use

```sh
nix build .#static --out-link result-static
nix develop -c python3 tests/conformance.py ./result-static/bin/rhumbline spec/Rhumbline.agda
```

[The conformance runner](tests/conformance.py) sends requests to a private
Unix listener with a disposable CLI. It asks Agda to normalize expressions
for the corresponding inputs. It fails on a mismatch, an incomplete set of
answers, or a model that does not check. It uses process identities to
observe worker reuse and checks that the same worker receives a client's
tool result. [The transport suite](tests/bridge.sh) also runs over HTTP
and HTTPS with temporary certificates.

| Implementation | Model and laws | Observable checks |
|---|---|---|
| Settings, executable lookup, server and native settings reader | [Admission](spec/Admission.agda), [Protocol](spec/Protocol.agda), [Turn](spec/Turn.agda) — timeout inheritance, limits, listener selection, shutdown, executable precedence | Config ranges, default paths, startup failures, mixed listeners |
| HTTP client, TLS and Unix transports | [Admission](spec/Admission.agda), [Rhumbline](spec/Rhumbline.agda) — first error, exact lengths, single dispatch, handshake and peer admission, drain and unlink | Raw headers, TLS versions, authentication, private paths and cleanup |
| Legacy turn and sessions | [Turn](spec/Turn.agda), [Runtime](spec/Runtime.agda), [Protocol](spec/Protocol.agda) — byte conservation, overflow, UUID scope, ownership until exit and stale events | Resume, concurrent turns, disconnect, truncated streams and output limits |
| Messages, CLI control, tool relay | [Messages](spec/Messages.agda), [Protocol](spec/Protocol.agda) — accepted histories close every call, schema choice, per-ID delivery and both arrival orders | Missing, duplicate and reordered results, tool choice and a live SDK exchange |
| Worker pool and deadlines | [Runtime](spec/Runtime.agda), [Rhumbline](spec/Rhumbline.agda) — first eligible worker, capacity, lease and timer identity, progress, expiry and retirement | PID reuse, concurrency, 503, 504 and idle expiry |
| Response and cache | [Messages](spec/Messages.agda), [Runtime](spec/Runtime.agda), [Rhumbline](spec/Rhumbline.agda) — indexed blocks, terminal states, abort routing, final usage, listener isolation and 256-entry recency bound | JSON, SSE, malformed sequences, tool fragments, TTL totals and conversation counters |

The model works at the level of decoded protocol events. JSON, TOML,
HTTP tokenization, OpenSSL, OS calls, process scheduling and the external
CLI supply values or failure events. String identities stand for equality
of the corresponding normalized bytes. Counters use mathematical naturals
within the range of the implementation, and cache fractions use exact
numerators and denominators before floating-point conversion. The Agda
proofs quantify over model inputs. Executable comparisons sample the link
to Pony and C and do not establish a source-level refinement proof.

## Standalone builds

Pushing a version tag such as `v0.1.0` runs [GitHub Actions](https://github.com/kamysh/rhumbline/actions/workflows/static.yml)
and publishes all four archives, checksums and the installer to
[GitHub Releases](https://github.com/kamysh/rhumbline/releases).

After publication, the workflow commits the version and archive hashes to
`release.json` on the default branch. Consumers should track that branch
because the release tag predates this commit. Both `.#binary` and `.#default`
use the manifest. The `.#source` and `.#static` builds are independent of it.

Build for the current machine and test the resulting executable:

```sh
nix build .#static -o result-static
nix develop -c bash tests/bridge.sh ./result-static/bin/rhumbline
```

All builds link OpenSSL statically. On x86-64 and ARM64 Linux the
standalone build also links the Pony runtime and glibc
statically. It checks the ELF for a dynamic loader or shared libraries.
On Intel and Apple Silicon macOS it embeds the Pony runtime and checks
that only Apple system libraries and frameworks are dynamically linked.
Intel Macs use Nixpkgs 26.05 for compiler support.

Copy `result-static/bin/rhumbline` to a machine with the same OS and CPU
architecture. Claude Code is a separate executable on the target machine.

## License

[MIT](LICENSE)
