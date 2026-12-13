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
  private let coordinator: PluginWebView.Bridge
  private(set) var webView: WKWebView!
  private var consoleBrowser: ConsoleBrowser?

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
    if let entry = url.url { webView.load(URLRequest(url: entry)) }
    self.webView = webView
    if PluginWebView.isBundled(package, id: "org.blink.browser") {
      // The site on top, the console app below, as in Wink.
      let browser = ConsoleBrowser(controls: webView)
      consoleBrowser = browser
      view = browser.layout
    } else {
      view = webView
    }
  }

  /// Stops the app: its database sessions, tunnels and script bridge.
  func shutdown() {
    webView?.configuration.userContentController.removeScriptMessageHandler(forName: "blink", contentWorld: .page)
    webView?.navigationDelegate = nil
    webView?.stopLoading()
    consoleBrowser?.close(); consoleBrowser = nil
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

  /// Host-only capabilities (Spotify, the console browser) go to the copy that
  /// ships inside Blink, never to an installed app that reuses the ID.
  static func isBundled(_ package: PluginPackage, id: String) -> Bool {
    guard package.manifest.id == id,
          let bundled = Bundle.main.resourceURL?.appendingPathComponent("BundledPlugins/" + id) else { return false }
    return package.root == bundled.resolvingSymlinksInPath().standardizedFileURL
  }

  final class Bridge: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    private let package: PluginPackage
    private let launch: [String: Any]?
    weak var webView: WKWebView?
    @MainActor var database: PluginDatabase?

    var spotifyAllowed: Bool {
      package.manifest.permissions.contains("spotify") && PluginWebView.isBundled(package, id: "org.blink.spotify")
    }

    init(package: PluginPackage, launch: [String: Any]? = nil) {
      self.package = package
      self.launch = launch
    }

    private func isOwnOrigin(_ url: URL?) -> Bool {
      url?.scheme == "blink-plugin" && url?.host == package.manifest.id
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
      if spotifyAllowed, action.sourceFrame.isMainFrame, isOwnOrigin(action.sourceFrame.request.url),
         action.navigationType == .linkActivated, let url = action.request.url,
         url.scheme == "https", url.host == "open.spotify.com", url.user == nil, url.password == nil, url.port == nil {
        UIApplication.shared.open(url)
        decisionHandler(.cancel)
        return
      }
      decisionHandler(action.targetFrame?.isMainFrame == true && isOwnOrigin(action.request.url) ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
      guard message.frameInfo.isMainFrame, isOwnOrigin(message.frameInfo.request.url),
            let request = message.body as? [String: Any], let method = request["method"] as? String else {
        replyHandler(nil, "Invalid request")
        return
      }

      if method.hasPrefix("spotify.") {
        guard spotifyAllowed else { replyHandler(nil, "Spotify requires the bundled app"); return }
        var presenter = webView?.window?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        Task { @MainActor in
          do { replyHandler(try await SpotifyService.shared.call(method, request, presentingFrom: presenter), nil) }
          catch { replyHandler(nil, error.localizedDescription) }
        }
        return
      }

      let manifest = package.manifest
      let hasStorage = manifest.permissions.contains("storage")
      let hasDatabase = manifest.permissions.contains("database")
      if method == "host.info" {
        var info: [String: Any] = ["apiVersion": 1, "host": "blink", "platform": "ios", "pluginID": manifest.id,
                                   "capabilities": ["host.info"] + (spotifyAllowed ? ["spotify"] : []) + (hasDatabase ? ["database"] : []) + (hasStorage ? ["storage.get", "storage.set"] : [])]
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
      spotify: Object.freeze({
        status: () => call('spotify.status'), login: clientID => call('spotify.login', {clientID}), logout: () => call('spotify.logout'),
        request: (verb, path, query, body) => call('spotify.request', {verb, path, query, ...(body === undefined ? {} : {body})}),
        artwork: url => call('spotify.artwork', {url})
      }),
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

// MARK: - Browser Console

// Adapted from Wink's ConsoleBrowser (GPL-3.0): https://github.com/myneid/wink
// The site runs in its own ephemeral web view with its own content controller.
// Only a bounded, text-only log sink is installed there, never the app SDK.
@MainActor final class ConsoleBrowser: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
  let guest: WKWebView
  let layout = UIView()
  private weak var controls: WKWebView?
  private var quotaStart = ProcessInfo.processInfo.systemUptime
  private var quota = 0

  init(controls: WKWebView) {
    self.controls = controls
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.preferences.javaScriptCanOpenWindowsAutomatically = false
    config.allowsInlineMediaPlayback = true
    guest = WKWebView(frame: .zero, configuration: config)
    guest.allowsBackForwardNavigationGestures = true
    super.init()
    controls.configuration.userContentController.add(self, name: "browser")
    let content = guest.configuration.userContentController
    content.add(self, name: "browserOutput")
    content.addUserScript(WKUserScript(source: Self.capture, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    guest.navigationDelegate = self
    layout.backgroundColor = UIColor(red: 0x10 / 255, green: 0x16 / 255, blue: 0x1c / 255, alpha: 1)
    for view in [guest, controls] { view.translatesAutoresizingMaskIntoConstraints = false; layout.addSubview(view) }
    NSLayoutConstraint.activate([
      guest.topAnchor.constraint(equalTo: layout.topAnchor), guest.leadingAnchor.constraint(equalTo: layout.leadingAnchor),
      guest.trailingAnchor.constraint(equalTo: layout.trailingAnchor),
      guest.heightAnchor.constraint(equalTo: layout.heightAnchor, multiplier: 0.57),
      controls.topAnchor.constraint(equalTo: guest.bottomAnchor), controls.bottomAnchor.constraint(equalTo: layout.bottomAnchor),
      controls.leadingAnchor.constraint(equalTo: layout.leadingAnchor), controls.trailingAnchor.constraint(equalTo: layout.trailingAnchor),
    ])
  }

  func close() {
    controls?.configuration.userContentController.removeScriptMessageHandler(forName: "browser")
    guest.configuration.userContentController.removeScriptMessageHandler(forName: "browserOutput")
    guest.navigationDelegate = nil; guest.stopLoading(); controls = nil
  }

  private static func allowed(_ url: URL?) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
          let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
    return true
  }

  private func emit(_ type: String, _ text: String) {
    controls?.callAsyncJavaScript("window.browserEvent?.({type:kind,text:message})",
      arguments: ["kind": type, "message": String(text.prefix(4000))], in: nil, in: .page, completionHandler: nil)
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.frameInfo.isMainFrame else { return }
    if message.webView === guest, message.name == "browserOutput" {
      let now = ProcessInfo.processInfo.systemUptime
      if now - quotaStart >= 1 { quotaStart = now; quota = 0 }
      guard quota < 100, let body = message.body as? [String: String], let text = body["text"] else { return }
      quota += 1; emit(body["type"] == "error" ? "error" : "log", text); return
    }
    guard let controls, message.webView === controls, message.name == "browser",
          message.frameInfo.request.url?.scheme == "blink-plugin",
          message.frameInfo.request.url?.host == "org.blink.browser",
          let body = message.body as? [String: String], let action = body["action"] else { return }
    let value = body["value"] ?? ""
    switch action {
    case "go":
      let input = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !input.isEmpty, let url = URL(string: input.contains("://") ? input : "https://" + input),
            Self.allowed(url) else { emit("error", "Enter an HTTP or HTTPS address."); return }
      guest.load(URLRequest(url: url))
    case "back": guest.goBack()
    case "forward": guest.goForward()
    case "reload": guest.reload()
    case "eval":
      guard Self.allowed(guest.url) else { emit("error", "Open a page before running JavaScript."); return }
      guest.evaluateJavaScript(value) { [weak self] result, error in
        if let error { self?.emit("error", error.localizedDescription); return }
        self?.emit("result", result.map { String(describing: $0) } ?? "undefined")
      }
    default: break
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
    decisionHandler(Self.allowed(action.request.url) && action.targetFrame != nil ? .allow : .cancel)
  }
  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { emit("navigation", webView.url?.absoluteString ?? "") }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    if (error as NSError).code != NSURLErrorCancelled { emit("error", error.localizedDescription) }
  }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    if (error as NSError).code != NSURLErrorCancelled { emit("error", error.localizedDescription) }
  }

  private static let capture = #"""
  (() => {
    const sink = window.webkit.messageHandlers.browserOutput;
    const display = v => { try { return typeof v === 'string' ? v : (JSON.stringify(v) ?? String(v)); } catch { return String(v); } };
    const send = (type,text) => { try { sink.postMessage({type,text:text.slice(0,4000)}); } catch {} };
    for (const level of ['log','info','warn','error','debug']) {
      const original = console[level].bind(console);
      console[level] = (...args) => { original(...args); send(level==='error'?'error':'log',level+': '+args.slice(0,16).map(display).join(' ')); };
    }
    addEventListener('error', e => send('error',String(e.message || 'Page error')));
    addEventListener('unhandledrejection', e => send('error','Unhandled rejection: '+display(e.reason)));
  })();
  """#
}
