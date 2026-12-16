# Kitty graphics in Blink

[Kitty graphics over Mosh: setup, architecture, test and troubleshooting](mosh-graphics.md)

Ports Wink commit `34ac039aeb73f5e9871d118a8644a825c6e757de`
(`myneid/wink`, GPL-3.0) to Carlos's `bell-client-v8`, separately from Bell Relay.

## Scope

Direct/streamed PNG, RGB and RGBA uploads; chunking; queries/replies; stored
images; placements/cropping/scaling/deletion; relative placements; Unicode
placeholder virtual placements (including tmux-style RGB image IDs); scrollback,
native scrolling, alternate screens and resize; CSI 14/16/18 size reports.

Use `kitten icat --transfer-mode=stream example.gif` in a direct terminal. The sender decodes the GIF into Kitty frames; sending raw GIF bytes or a single converted PNG does not animate. For Mosh, use a sender with Unicode placeholders. Playback supports frame uploads and edits (`a=f`), timing, seeking and loops (`a=a`), and composition (`a=c`). Each frame uses a full RGBA bitmap, sharing the 320 MiB image budget, with at most 4096 frames per image. This is not a video decoder.

Local-file, temporary-file and shared-memory transfers
are deliberately unavailable: terminal output cannot read/delete files in Blink's
sandbox. Use inline transfers over SSH. Compressed data requires the browser's
`DecompressionStream` support.

## Blink adaptation

The adapter reads Blink's React row models, not DOM row nodes, retaining row
identity for anchors and source foreground colors for placeholders. Drawing
uses native-scroller viewport geometry. The minified hterm bundle is unchanged.
Only APC and relevant size-query dispatch entries are intercepted; all other
sequences retain their existing handlers. Decodes preserve subsequent output
order, including native base64 writes. Native theme background readback remains
intact. Both scripts are registered as Xcode resources.

## Manual device checks

Build Blink normally. On the machine connected to Blink (local or SSH), run:

```sh
python3 Tools/KittyGraphics/blink-icat --cols 20 image.png
```

PNG needs only Python 3; conversion from other formats uses macOS `sips`.
The helper streams bytes instead of asking the terminal to open a path.
For tmux, set these before running the same helper inside a pane:

```tmux
set -g allow-passthrough on
set -as terminal-features ',xterm*:RGB'
```

Check text after images, scrolling away/back, alternate-screen applications,
pane/font resizing and clearing. Placeholder cells should stay aligned and not
show fallback glyphs.

## Automated checks

With Puppeteer installed separately (not an application dependency):

```sh
NODE_PATH=/path/to/node_modules CHROME_PATH=/path/to/chrome \
  node Tools/KittyGraphics/test.cjs
```

The local-only suite loads Blink's actual hterm bundle plus actual app
`term.html`/`term.js` startup. It verifies canvas pixels, async ordering, native
bridges, theme readback, scrolling, alternate screens, placeholders, resize,
PNG chunks, acknowledgments and deletion. Optional:
`KITTY_SCREENSHOT=/tmp/blink-kitty.png` saves the app-rendering preview.

Physical iPhone/iPad and live SSH/tmux checks remain manual: Chromium is not
proof of WKWebView/device behavior. No signed iOS build or device installation
was performed for this resource-only change.

## View, copy, save, or share an image

Long-press a Kitty image, or tap **Images** in the upper right and choose
a thumbnail. **View Image** opens a full-screen viewer with pinch zoom.
**Copy Image** copies PNG data. **Save to Photos** requests permission to
add photos; **Save to Files** opens the system export picker. **Share…**
opens the system share sheet. Use **Close** to dismiss the gallery.

The gallery lists visible image IDs in this terminal, not scrollback or
a saved history. It updates in place until you tap **Close**, even if a redraw
briefly removes every image. Mosh placeholder strips
belonging to one image appear as a single item. The export uses the whole
received bitmap, including parts cropped out of the terminal. Check the
preview before sharing. A transmitted thumbnail cannot recover the original
file, filename or metadata. ANSI color blocks are not images.

Exporting to Files stages a protected temporary PNG for the system picker.
No additional remote request is made by the renderer. The destination you
choose may upload the image. PNG transfers above 96 million base64 characters
are declined.
