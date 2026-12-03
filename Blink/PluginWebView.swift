import SwiftUI
import WebKit

private final class PluginAssets: NSObject, WKURLSchemeHandler {
  let package: PluginPackage
  init(package: PluginPackage) { self.package = package }

  func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
    do {
      guard let url = task.request.url, url.host == package.manifest.id, task.request.httpMethod == "GET" else {
        throw PluginPackage.Failure.invalid("Invalid resource request")
      }
      let path = String(url.path.dropFirst())
      let file = try package.asset(path)
      let attributes = try file.resourceValues(forKeys: [.fileSizeKey])
      guard (attributes.fileSize ?? Int.max) <= 8 * 1024 * 1024 else { throw PluginPackage.Failure.invalid("Asset exceeds 8 MiB") }
      let data = try Data(contentsOf: file)
      let types = ["html": "text/html", "js": "text/javascript", "css": "text/css", "json": "application/json",
                   "png": "image/png", "jpg": "image/jpeg", "svg": "image/svg+xml", "woff2": "font/woff2"]
      let csp = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'none'; media-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
        "Content-Type": types[file.pathExtension] ?? "application/octet-stream",
        "Content-Security-Policy": csp, "X-Content-Type-Options": "nosniff"
      ])!
      task.didReceive(response); task.didReceive(data); task.didFinish()
    } catch { task.didFailWithError(error) }
  }
  func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

/// A plugin's web view, as a UIKit controller so it can fill a Blink tab.
@MainActor final class PluginWebController: UIViewController {
  let package: PluginPackage
  private var browser: BrowserPane?
  private let coordinator: PluginWebView.Bridge
  private(set) var webView: WKWebView!

  /// `launch` is reported by host.info(): how the app was opened (command, args).
  init(package: PluginPackage, launch: [String: Any]? = nil) {
    self.package = package
    coordinator = PluginWebView.Bridge(package: package, launch: launch)
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.setURLSchemeHandler(PluginAssets(package: package), forURLScheme: "blink-plugin")
    let content = config.userContentController
    content.addScriptMessageHandler(coordinator, contentWorld: .page, name: "blink")
    content.addUserScript(WKUserScript(source: PluginWebView.sdk, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = coordinator
    webView.isOpaque = false
    coordinator.webView = webView
    var url = URLComponents()
    url.scheme = "blink-plugin"
    url.host = package.manifest.id
    url.path = "/" + package.manifest.entry
    self.webView = webView
    if BrowserPane.accepts(package) {
      let pane = BrowserPane(controls:webView)
      browser = pane
      let container = UIView()
      for item in [pane.guest, webView] { item.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(item) }
      let guide = container.safeAreaLayoutGuide
      NSLayoutConstraint.activate([
        pane.guest.topAnchor.constraint(equalTo:guide.topAnchor), pane.guest.leadingAnchor.constraint(equalTo:guide.leadingAnchor),
        pane.guest.trailingAnchor.constraint(equalTo:guide.trailingAnchor), webView.topAnchor.constraint(equalTo:pane.guest.bottomAnchor),
        webView.leadingAnchor.constraint(equalTo:guide.leadingAnchor), webView.trailingAnchor.constraint(equalTo:guide.trailingAnchor),
        webView.bottomAnchor.constraint(equalTo:guide.bottomAnchor), webView.heightAnchor.constraint(equalTo:guide.heightAnchor,multiplier:0.40)
      ])
      view = container
    } else { view = webView }
    if let entry = url.url { webView.load(URLRequest(url: entry)) }
  }

  /// Stops the app: its database sessions, tunnels and script bridge.
  func shutdown() {
    browser?.stop(); browser = nil
    webView?.configuration.userContentController.removeScriptMessageHandler(forName: "blink", contentWorld: .page)
    webView?.navigationDelegate = nil
    webView?.stopLoading()
    coordinator.database?.close()
  }

  deinit {
    let coordinator = coordinator
    Task { @MainActor in coordinator.database?.close() }
  }
}

struct PluginWebView: UIViewControllerRepresentable {
  let package: PluginPackage

  func makeUIViewController(context: Context) -> PluginWebController { PluginWebController(package: package) }
  func updateUIViewController(_ controller: PluginWebController, context: Context) {}
  static func dismantleUIViewController(_ controller: PluginWebController, coordinator: ()) { controller.shutdown() }

  final class Bridge: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    private let package: PluginPackage
    private let launch: [String: Any]?
    weak var webView: WKWebView?
    @MainActor var database: PluginDatabase?

    init(package: PluginPackage, launch: [String: Any]? = nil) {
      self.package = package
      self.launch = launch
    }

    private func isOwnOrigin(_ url: URL?) -> Bool {
      url?.scheme == "blink-plugin" && url?.host == package.manifest.id
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
      decisionHandler(action.targetFrame?.isMainFrame == true && isOwnOrigin(action.request.url) ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
      guard message.frameInfo.isMainFrame, isOwnOrigin(message.frameInfo.request.url),
            let request = message.body as? [String: Any], let method = request["method"] as? String else {
        replyHandler(nil, "Invalid request")
        return
      }

      let manifest = package.manifest
      let hasStorage = manifest.permissions.contains("storage")
      let hasDatabase = manifest.permissions.contains("database")
      if method == "host.info" {
        var info: [String: Any] = ["apiVersion": 1, "host": "blink", "platform": "ios", "pluginID": manifest.id,
                                   "capabilities": ["host.info"] + (hasDatabase ? ["database"] : []) + (hasStorage ? ["storage.get", "storage.set"] : [])]
        if let launch { info["launch"] = launch }
        replyHandler(info, nil)
        return
      }

      if method.hasPrefix("database.") {
        guard hasDatabase else { replyHandler(nil, "App has not declared the database permission"); return }
        Task { @MainActor in
          if self.database == nil { self.database = PluginDatabase(manifest: manifest, webView: self.webView) }
          do { replyHandler(try await self.database!.call(method, request), nil) }
          catch { replyHandler(nil, error.localizedDescription) }
        }
        return
      }

      guard hasStorage, let key = request["key"] as? String, !key.isEmpty, key.utf8.count <= 256 else {
        replyHandler(nil, "Permission denied or invalid key")
        return
      }
      let namespace = "plugin.v1." + manifest.id
      var values = UserDefaults.standard.dictionary(forKey: namespace) as? [String: String] ?? [:]
      switch method {
      case "storage.get":
        replyHandler(values[key] ?? NSNull(), nil)
      case "storage.set":
        guard let value = request["value"] as? String else { replyHandler(nil, "Value must be a string"); return }
        values[key] = value
        guard let data = try? JSONSerialization.data(withJSONObject: values), data.count <= 65536 else {
          replyHandler(nil, "Storage quota exceeded (64 KiB)")
          return
        }
        UserDefaults.standard.set(values, forKey: namespace)
        replyHandler(true, nil)
      default:
        replyHandler(nil, "Unsupported method")
      }
    }
  }

  static let sdk = """
  (() => {
    const call = (method, args = {}) => window.webkit.messageHandlers.blink.postMessage({method, ...args});
    Object.defineProperty(window, 'blink', {value: Object.freeze({
      apiVersion: 1,
      host: Object.freeze({info: () => call('host.info')}),
      database: Object.freeze({connect: () => call('database.connect'),
        connections: () => call('database.connections'), sshHosts: () => call('database.sshHosts'),
        edit: id => call('database.edit', id ? {id} : {}), importURL: () => call('database.importURL'),
        duplicate: id => call('database.duplicate', {id}), remove: id => call('database.remove', {id}),
        copyURL: id => call('database.copyURL', {id}), open: id => call('database.open', {id}),
        status: () => call('database.status'), disconnect: () => call('database.disconnect'),
        query: (sql, options = {}) => call('database.query', {...options, sql}),
        execute: statements => call('database.execute', {statements}),
        cancel: () => call('database.cancel')}),
      storage: Object.freeze({get: key => call('storage.get', {key}), set: (key, value) => call('storage.set', {key, value})})
    }), writable: false, configurable: false});
  })();
  """
}

// Guest content is never loaded in the control WebView. The guest receives
// only a bounded log sink; no terminal, plugin SDK or host command handler.
@MainActor private final class BrowserPane: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
  static let id = "org.blink.browser"
  static func accepts(_ package: PluginPackage) -> Bool {
    let bundled = Bundle.main.resourceURL?.appendingPathComponent("Plugins/" + id).resolvingSymlinksInPath().standardizedFileURL
    return package.manifest.id == id && package.root == bundled
  }

  let guest: WKWebView
  weak var controls: WKWebView?
  private var emitted = 0
  private var since = Date()
  init(controls: WKWebView) {
    self.controls = controls
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.addUserScript(WKUserScript(source: """
      (() => {
        const emit = (level, args) => {
          const parts = args.slice(0,16).map(x => {
            try { return (typeof x === 'string' ? x : JSON.stringify(x) ?? String(x)).slice(0,2048); }
            catch (_) { return '[unserializable]'; }
          });
          window.webkit.messageHandlers.guestLog.postMessage((level + ': ' + parts.join(' ')).slice(0,4096));
        };
        for (const level of ['log','info','debug','warn','error']) {
          const original = console[level].bind(console);
          console[level] = (...args) => { original(...args); emit(level,args); };
        }
        addEventListener('error', e => emit('error',[e.message]));
        addEventListener('unhandledrejection', e => emit('error',[String(e.reason)]));
      })();
      """, injectionTime:.atDocumentStart, forMainFrameOnly:true))
    guest = WKWebView(frame:.zero, configuration:config)
    super.init()
    guest.navigationDelegate = self
    // Weak proxy prevents WKUserContentController from retaining the pane forever.
    guest.configuration.userContentController.add(WeakBrowserHandler(self), name:"guestLog")
    controls.configuration.userContentController.add(WeakBrowserHandler(self), name:"browser")
  }

  func stop() {
    guest.stopLoading()
    guest.configuration.userContentController.removeScriptMessageHandler(forName:"guestLog")
    controls?.configuration.userContentController.removeScriptMessageHandler(forName:"browser")
    guest.navigationDelegate = nil
  }
  private func send(_ type: String, _ text: String) {
    controls?.callAsyncJavaScript("window.browserEvent?.({type:t,text:s})",
      arguments:["t":type,"s":String(text.prefix(8192))], in:nil, in:.page, completionHandler:nil)
  }
  static func allowed(_ url: URL?) -> Bool {
    guard let u = url, ["http","https"].contains(u.scheme?.lowercased() ?? ""), u.user == nil,
          u.password == nil, !(u.host ?? "").isEmpty else { return false }
    return true
  }
  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    decisionHandler(action.targetFrame != nil && Self.allowed(action.request.url) ? .allow : .cancel)
  }
  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    send("navigation", webView.url?.absoluteString ?? "")
  }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    if (error as NSError).code != NSURLErrorCancelled { send("error",error.localizedDescription) }
  }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    send("error",error.localizedDescription)
  }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.frameInfo.isMainFrame else { return }
    if message.webView === guest, message.name == "guestLog", let text = message.body as? String {
      if Date().timeIntervalSince(since) > 1 { since = Date(); emitted = 0 }
      guard emitted < 100 else { return }; emitted += 1
      send("log",String(text.prefix(4096))); return
    }
    guard message.webView === controls, message.name == "browser",
          message.frameInfo.request.url?.scheme == "blink-plugin",
          message.frameInfo.request.url?.host == Self.id,
          let req = message.body as? [String:Any], let action = req["action"] as? String else { return }
    let value = req["value"] as? String ?? ""
    guard value.utf8.count <= 16384 else { send("error","Input too long"); return }
    switch action {
    case "go":
      guard let url = URL(string:value), Self.allowed(url) else { send("error","Enter an HTTP or HTTPS URL without credentials"); return }
      guest.load(URLRequest(url:url))
    case "back": if guest.canGoBack { guest.goBack() }
    case "forward": if guest.canGoForward { guest.goForward() }
    case "reload": guest.reload()
    case "eval":
      guard Self.allowed(guest.url) else { send("error","Open a web page first"); return }
      guest.evaluateJavaScript(value) { [weak self] result, error in
        if let error { self?.send("error",error.localizedDescription) }
        else { self?.send("result",result.map { String(describing:$0) } ?? "undefined") }
      }
    default: send("error","Unknown command")
    }
  }
}

@MainActor private final class WeakBrowserHandler: NSObject, WKScriptMessageHandler {
  weak var target: BrowserPane?
  init(_ target: BrowserPane) { self.target = target }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    target?.userContentController(controller,didReceive:message)
  }
}
