# Bell form verification

Run `bash Tools/BellWireTests/run.sh` and `bash Tools/BellTransportTests/run.sh`.
The form fixture is encrypted by Go bellproto. The wire binary accepts
`--vector` after relay-vectors.json to emit a new CryptoKit response to
check in the ring tests. All keys in these fixtures are synthetic.

For device testing, install a matching Blink build on both devices and
use a test relay with form support. Bind both devices to the same test
bell, with loud notifications and Ask enabled.

1. Send `ring ask --question 'Choose' --option A --option B`. Verify the
   notification hides the question and the Answer action opens Blink.
2. On the second device open Bell → Pending Questions. Answer A on the
   first device. Expect [["A"]] on stdout, and the second open sheet to
   notice closure within a polling interval. Check simultaneous submissions
   separately: only the first accepted encrypted reply wins.
3. Try --multi, --allow-other, a non-ASCII answer, multiple questions via
   --json, and an expired prompt. Reopen a dismissed sheet from the inbox.
   The inbox needs a delivered or previously opened notification on that
   device; it cannot recover payloads missed by APNs.
4. Check cold launch, locked phone, foreground banner and iPad split view.
   Confirm a standard Approve/Deny Ask still works.
5. Test Claude in detached tmux, then reattach before answering. The normal
   prompt should return. Verify a live answer resumes the matching tool.
