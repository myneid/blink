# Blink Mosh graphics — experimental

[Kitty graphics over Mosh: setup, architecture, test and troubleshooting](../../docs/mosh-graphics.md)

Before building Blink run sh Tools/blink-graphics/build.sh with Go 1.22+
on the build Mac. This generates eight offline app resources, not Git binaries.
No Go toolchain, package installer or sudo is required on the remote host.

    mosh --install-graphics alias
    mosh --graphics alias

The first checks the version and installs via SFTP if needed. The second uses
an existing helper. Add --install-static only to install Blink's Mosh server
too. Host editor preferences are local by alias. Failed provisioning falls
back to ordinary Mosh. macOS and FreeBSD amd64/arm64; Linux amd64, arm64,
armv7 and riscv64. Only macOS runtime tested.

The nested PTY sends direct Kitty APC uploads to a session-specific private
Unix socket; Unicode placement cells go to Mosh. A second SSH login (may
prompt again) streams frames to the renderer. Replay is limited to the latest
32 MiB or 16,384 frames. Older or partial images can be lost. No TCP listener.

Use direct Kitty uploads with virtual placements and Unicode placeholders.
Cursor-only graphics, files, shared memory, tmux wrappers, proxy-only hosts,
restore after app termination and prolonged disconnects are not covered.
Capability queries are answered locally; other commands should use quiet mode.
Live use confirmed in Blink 2080; roaming and other platforms still need testing.

    GOPROXY=off go test .
    node renderer.cjs
    go build -o /tmp/blink-graphics-test .
    python3 smoke.py /tmp/blink-graphics-test
