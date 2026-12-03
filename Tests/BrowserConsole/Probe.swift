// Offline UIKit integration harness: compile with PluginPackage.swift and PluginWebView.swift.
// Only the unrelated database dependency is stubbed; the two WebKit views and plugin assets are real.
import UIKit
import WebKit
@MainActor final class PluginDatabase {
  init(manifest: PluginManifest, webView: WKWebView?) {}
  func close() {}
  func call(_ method: String, _ args: [String:Any]) async throws -> Any { fatalError("unexpected database access") }
}
@main final class Probe: UIResponder, UIApplicationDelegate {
  var window: UIWindow?
  func application(_ application:UIApplication, didFinishLaunchingWithOptions options:[UIApplication.LaunchOptionsKey:Any]?) -> Bool {
    let root = Bundle.main.resourceURL!.appendingPathComponent("Plugins/org.blink.browser")
    let pkg = try! PluginPackage(root:root)
    precondition(pkg.manifest.commands == ["webconsole"])
    let controller = PluginWebController(package:pkg)
    let w = UIWindow(frame:UIScreen.main.bounds); w.rootViewController = controller; self.window = w; w.makeKeyAndVisible()
    Task { @MainActor in
      func wait(_ condition:String) async throws {
        for _ in 0..<100 {
          if (try? await controller.webView.evaluateJavaScript(condition)) as? Bool == true { return }
          try await Task.sleep(nanoseconds:100_000_000)
        }
        throw NSError(domain:"probe: " + condition,code:1)
      }
      let url = ProcessInfo.processInfo.environment["TEST_URL"]!
      let log = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("result")
      do {
        try await wait("typeof window.browserEvent === 'function'")
        controller.webView.callAsyncJavaScript("document.querySelector('#url').value=url;document.querySelector('#nav').requestSubmit();return true",arguments:["url":url],in:nil,in:.page,completionHandler:nil)
        try await wait("document.querySelector('#output').textContent.includes('fixture-ready')")
        _ = try await controller.webView.evaluateJavaScript("document.querySelector('#code').value = 'document.title + \"/\" + typeof window.blink + \"/\" + typeof window.webkit.messageHandlers.browser';document.querySelector('#command').requestSubmit();true")
        try await wait("document.querySelector('#output').textContent.includes('FixtureTitle/undefined/undefined')")
        try "PASS: iPad guest navigation, console.log, document.title, SDK and controls bridge isolation".write(to:log,atomically:true,encoding:.utf8)
      } catch {
        let status = try? await controller.webView.evaluateJavaScript("document.body.innerText")
        try? "FAIL: \(error) \(String(describing:status))".write(to:log,atomically:true,encoding:.utf8)
      }
    }
    return true
  }
}
