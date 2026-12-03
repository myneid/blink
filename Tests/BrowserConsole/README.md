This offline smoke test runs Blink's actual PluginWebController and the bundled
browser UI in an iPad simulator. Start a simulator and pass its UDID:

    SIMULATOR_UDID=<booted-ipad-udid> Tests/BrowserConsole/run.sh

The harness serves one fixture on the Mac loopback interface, navigates using
the control UI, captures its console.log, evaluates document.title and checks
that the guest cannot see either the Blink SDK or browser command handler.
The unrelated database bridge is stubbed; the test is not a build of the
complete terminal app, a physical-device test, or a stock Blink compatibility test.
