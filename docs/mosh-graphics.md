# Kitty graphics over Mosh in Blink

Blink can show inline images while Mosh handles the interactive terminal.
The bridge sends **where to draw** through Mosh and **what to draw** through
a separate SSH connection. It needs no Mosh fork, root privileges, system
service, or new network port. It does need a small program on the remote host.
This is an opt-in feature of this Blink build, not a switch in stock Mosh.

## Try it

Use a saved SSH host that can already run Mosh. In **Blink's local shell**,
replace `myhost` with your alias:

```sh
mosh --install-graphics myhost
```

This checks the helper version, installs it via SFTP if needed, and starts
the session. It does **not** install or replace Mosh. For later sessions use
`mosh --graphics myhost`. If you also want Blink's own Mosh server, request
both explicitly: `mosh --install-static --install-graphics myhost`.

To make it the default, edit the host, open **Mosh**, enable **Kitty graphics
over Mosh**, then enable **Install or update graphics helper via SSH** if
Blink should manage updates. Save and start a new connection. Settings are
local to the device and keyed by host alias. A saved install preference
still applies when using `--graphics`. Disable both options and omit the
flags to return to ordinary Mosh. This leaves the helper installed.

**Remote requirements:** normal SSH command execution, a UTF-8 terminal,
a working Mosh server and PTY support. Automatic installation also requires
SFTP and a writable, executable `~/.local/blink`. The running helper needs
a local Unix socket in `/tmp`. No remote Go or Python installation is needed.
Both SSH logins must reach the same account on the same machine.

### A one-cell test

In the **remote shell**, outside tmux, check the wrapper and run the two
printf commands together. Expect a red cell between the brackets. The test
uses image ID 1193046, so use a fresh terminal, not a running image viewer.

```sh
printf 'bridge=%s color=%s\n' "$BLINK_GRAPHICS" "$COLORTERM"
printf '\033_Ga=T,f=24,s=1,v=1,i=1193046,U=1,c=1,r=1,q=2;/wAA\033\\'
printf '[\033[38;2;18;52;86m\364\216\273\256\314\205\314\205\033[0m]\n'
```

The first line normally reports `bridge=1 color=truecolor`. That confirms
the wrapper environment, not image delivery. The second sends one red RGB
pixel; the third prints the UTF-8 placeholder and two zero-coordinate marks.
Try an application that uses Kitty Unicode placeholders next. An application
that only places images at the cursor is not an equivalent test.

## Why this works

SSH normally passes the application's escape sequences to the terminal.
Mosh instead maintains a terminal model on the server and synchronizes screen
state. Its [1.4.0 parser](https://github.com/mobile-shell/mosh/blob/mosh-1.4.0/src/terminal/parserstate.cc#L383-L390)
consumes APC strings, including Kitty's `ESC _ G … ESC \` image commands.
There are no image bytes left for a client-only detector to recover.

Kitty's [Unicode placeholders](https://sw.kovidgoyal.net/kitty/graphics-protocol/#unicode-placeholders)
let an application place an image using ordinary terminal cells. In the
example, the image ID `1193046` is `0x123456`. Foreground RGB `18,52,86`
encodes that same ID. The character `U+10EEEE` and its combining marks
identify a cell and its position within the image, not the actual pixel color.
Mosh can synchronize those characters and attributes even though it drops the
upload. Blink joins the two streams by ID. If a placeholder scrolls out of view,
there is no longer a visible cell there to paint. No pixel coordinates need
to travel across the network.

```text
Remote host                                         Blink
application / shell
        │ nested PTY
blink-graphics run
        ├── text + placeholder cells → mosh-server → Mosh → terminal rows ─┐
        └── Kitty commands → Unix socket → reader → SSH → image store ────┤
                                                                          ↓
                                                        canvas over matching cells
```

### From connection to pixels

1. **Provision.** During SSH bootstrap, Blink runs
   `~/.local/blink/blink-graphics version` and expects `blink-graphics/1`.
   With installation enabled it checks `uname -s` and `uname -m`, selects a
   bundled binary and uploads it under a unique staging name. It sets mode
   700, checks the staged version, renames it into place, then checks again.
   This is a version check, not a cryptographic signature check. A missing or
   incompatible helper without installation permission, or failed provisioning,
   produces an ordinary-Mosh warning rather than blocking the shell.
2. **Start.** Blink supplies `blink-graphics run SESSION` as Mosh's startup
   command, followed by any configured remote command. Otherwise the helper
   starts the user's login shell. It creates a nested pseudo-terminal, forwards
   keyboard input and window-size changes, and sets `BLINK_GRAPHICS=1` and
   `COLORTERM=truecolor`. The latter helps prevent applications from reducing
   an image ID to an unrelated palette color.
3. **Separate.** The helper passes normal output through, extracting direct
   Kitty commands even across PTY read boundaries. It answers recognized
   image-ID capability queries locally. A positive probe does not prove the
   renderer is connected. Image uploads, virtual placements and deletes are
   forwarded as newline-delimited command bodies, not raw shell commands.
4. **Deliver.** Blink starts a second SSH login running
   `blink-graphics read SESSION`. That process connects to the per-session
   Unix socket. This is a **live stream**, not a fetch for each placeholder.
   The graphics reader runs on a separate thread because the Mosh client
   blocks its session thread. A second authentication prompt is possible.
5. **Render.** Blink buffers complete lines and base64-encodes batches for
   the WebView. JavaScript validates the command format, suppresses delayed
   replies with `q=2` and queues decoding in order. It calls the existing
   [Kitty renderer](kitty-graphics.md) directly rather than interpreting
   side-channel data as terminal text. Virtual placements (`U=1`) use the
   current terminal rows and cell metrics, so the image can arrive after the
   text without relying on the current cursor position.

## Limits and failure modes

- **Use direct inline uploads** (`t=d` or omitted), virtual placements and
  Unicode placeholders. Use quiet commands and standard small Kitty chunks
  (for example 4096 base64 characters). Individual frames are bounded at
  about 16 KiB. This is not a limit on a whole chunked image. File paths,
  shared memory and animation are not supported. The bridge does not convert
  cursor-based images into placeholders or unwrap tmux passthrough.
- **Two transports can fail independently.** Mosh can remain interactive
  while new images stop. Graphics-enabled sessions save the route and helper
  token with Mosh state, not passwords or private keys. Start one fresh
  session after upgrading: older snapshots do not include this information.
  Restore reopens the SSH reader, not a new Mosh server. Failed connections
  retry after 2, 4, 8, 16 and then 30 seconds. Authentication failures and
  untrusted host keys stop recovery; use a trusted host and agent or saved
  password. A successful reconnect replays recent commands, not a snapshot
  of every image. The in-memory history holds at most 32 MiB or 16,384 frames;
  eviction can split an upload. A slow reader can be disconnected rather
  than stalling typing. Long outages, app restoration, proxy-only routes and
  pre-existing manual Mosh sessions are not guaranteed to restore graphics.
- **Trust boundary.** Image data passes through the remote account and SSH.
  A session-specific Unix socket is created with a restrictive umask; it is
  not a public image service. The helper normally closes the socket on exit.
  The executable persists. Do not treat session IDs as a security boundary
  against other processes running as the same user.

### Troubleshooting

| Symptom | Check |
| --- | --- |
| Ordinary-Mosh warning | Run `~/.local/blink/blink-graphics version` remotely. Confirm SFTP, home-directory permissions, architecture and that the Blink build contains the helper. Retry `--install-graphics`. |
| Empty brackets or placeholder glyphs | Check the wrapper variables, then the second SSH login. Test without tmux or proxy routing. Confirm both logins land on the same host, not different load-balanced nodes. |
| Test succeeds but the application fails | Check for direct uploads, `U=1`, truecolor IDs and preserved combining marks. Compare the same application over plain SSH. |
| Images stop after switching networks | Check whether typing still works. Redraw the image after SSH recovers; if necessary start a fresh graphics-enabled session. |

## Build and verify

From the repository root, before building Blink in Xcode:

```sh
sh Tools/blink-graphics/build.sh
(cd Tools/blink-graphics && GOPROXY=off go test . && node renderer.cjs)
```

The offline Go build generates eight resources in `Resources/BlinkGraphics`:
macOS and FreeBSD on amd64/arm64, Linux on amd64/arm64/ARMv7/riscv64.
Generated binaries are not committed. Rebuild them after helper changes.
Other platforms require a compatible PTY implementation, a build target and
a matching installer entry. See the [helper tests](../Tools/blink-graphics/README.md)
and [build notes](../BUILD.md).

**Evidence:** macOS loopback testing transferred the bundled helper by SFTP,
received the original frame over SSH and preserved eight of eight placeholder
cells over Mosh 1.4.0. Replaying both captures in Blink's hterm browser harness
produced red pixels in both rows. A live Blink 2080 session was also confirmed
working. Cross-compilation is not runtime verification on Linux or FreeBSD.
For a roaming test, change networks, confirm text still works, then load a
**new** image: a cached image alone cannot prove that SSH reconnected.

### Source map

- [Installer](../Blink/Commands/mosh/MoshBootstrap.swift) and [session lifecycle](../Blink/Commands/mosh/mosh.swift)
- [PTY, parser and replay buffer](../Tools/blink-graphics/main.go)
- [WebView handoff](../Blink/Terminal/TermView.m), [command queue](../Resources/kitty-integration.js) and [placement renderer](../Resources/kitty.js)
