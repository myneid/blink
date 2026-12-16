import AppKit
import WebKit

// swiftc Tools/ImageActionChecks/main.swift -o /tmp/check-images && /tmp/check-images Resources/kitty.js
final class Hook: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  var exports = 0
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let body = message.body as? [String: Any], body["op"] as? String == "imageMenu",
          let data = body["data"] as? [String: String], let png = data["png"],
          let bytes = Data(base64Encoded: png), let bitmap = NSBitmapImageRep(data: bytes),
          bitmap.pixelsWide == 64, bitmap.pixelsHigh == 32 else { fatalError("Invalid export") }
    exports += 1
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    webView.callAsyncJavaScript("""
      const g = Object.create(BlinkGraphics.prototype);
      g.images = new Map();
      const layer = () => {
        const el = document.createElement('div');
        el.style.cssText = 'position:fixed;inset:0';
        document.body.append(el);
        return el;
      };
      g.below = layer();
      g.above = layer();
      g.installImageActions(document);
      const bitmap = await createImageBitmap(new ImageData(64, 32));
      g.images.set(1, {id:1, seq:1, width:64, height:32, bitmap});
      for (let i = 0; i < 2; i++) {
        const el = document.createElement('canvas');
        el.kittyID = el.kittySeq = 1;
        el.style.cssText = 'position:absolute;left:10px;width:20px;height:5px;top:'+(10+i*5)+'px';
        g.above.append(el);
      }
      if (g.imageGesture(80,80,true) || !g.imageGesture(14,16,true)) throw Error('hit test');
      g.refreshGallery();
      g.imageButton.click();
      const tiles = document.querySelectorAll('button img');
      if (tiles.length !== 1) throw Error('gallery dedup');
      tiles[0].click();
      g.refreshGallery();
      if (!tiles[0].isConnected) throw Error('unchanged gallery rebuilt');
      g.images.get(1).seq = 2;
      tiles[0].click();
      if (g.visibleImages().size !== 0) throw Error('stale ID');
      const checkOpen = count => {
        if (g.imageButton.hidden || !g.imageButton.textContent.includes('Close') ||
            document.querySelectorAll('button img').length !== count) throw Error('gallery lost');
      };
      g.refreshGallery();
      checkOpen(0);
      for (const el of g.above.children) el.kittySeq = 2;
      g.refreshGallery();
      checkOpen(1);
      g.images.get(1).seq = 3;
      for (const el of g.above.children) el.kittySeq = 3;
      g.refreshGallery();
      checkOpen(1);
      tiles[0].click();
      document.querySelector('button img').click();
      g.imageButton.click();
      if (document.querySelector('button img') || g.imageButton.hidden) throw Error('close');
      g.imageButton.click();
      checkOpen(1);
      g.images.clear();
      g.refreshGallery();
      checkOpen(0);
      g.imageButton.click();
      if (!g.imageButton.hidden) throw Error('empty close');
      await new Promise(resolve => setTimeout(resolve, 100));
      return true;
      """, arguments: [:], in: nil, in: .page) { result in
        guard case .success(let ok as Bool) = result, ok, self.exports == 3 else {
          print("FAIL", result, self.exports); exit(1)
        }
        print("PASS: image hold, text miss, deduplication, full-size PNG, stale ID rejection, redraw, empty recovery, close and reopen")
        exit(0)
      }
  }
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let config = WKWebViewConfiguration()
let hook = Hook()
config.userContentController.add(hook, name: "interOp")
let script = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
config.userContentController.addUserScript(WKUserScript(source: "window.hterm = {TextAttributes:{}};\n" + script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
let web = WKWebView(frame: NSRect(x: 0,y: 0,width: 500,height: 300), configuration: config)
web.navigationDelegate = hook
web.loadHTMLString("<html><body></body></html>", baseURL: nil)
DispatchQueue.main.asyncAfter(deadline: .now()+10) { exit(2) }
app.run()
