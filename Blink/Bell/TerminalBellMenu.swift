//////////////////////////////////////////////////////////////////////////////////
//
// B L I N K
//
// Copyright (C) 2016-2019 Blink Mobile Shell Project
//
// This file is part of Blink.
//
// Blink is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// Blink is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with Blink. If not, see <http://www.gnu.org/licenses/>.
//
// In addition, Blink is also subject to certain additional terms under
// GNU GPL version 3 section 7.
//
// You should have received a copy of these additional terms immediately
// following the terms and conditions of the GNU General Public License
// which accompanied the Blink Source Code. If not, see
// <http://www.github.com/blinksh/blink>.
//
////////////////////////////////////////////////////////////////////////////////

import UIKit
import Combine
import VisionKit
import Network
import AVFoundation
import CoreImage

private final class BellTokenAlert: UIAlertController {
  var operationObservation: AnyCancellable?
}

extension TermController {
  // Rebuilt by BlinkMenu's uncached provider; reads the persisted local binding.
  @objc func bellMenuElements() -> [UIMenuElement] {
    let manager = savedBellMenu()
    guard bell != nil else { return [manager, joinAction(), createAction()] }

    let binding: Bell.LocalBinding?
    let bindingReadable: Bool
    do {
      binding = try bellBinding
      bindingReadable = true
    } catch {
      binding = nil
      bindingReadable = false
      Zuse.logger(.machine, "Bell").error("Could not read Bell binding: \(error.localizedDescription)")
    }
    let copy = UIAction(title: "Copy Token", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
      guard let token = self?.bell?.senderValue else { return }
      UIPasteboard.general.string = token
    }
    let levels: [(String, Bell.ReceiveLevel?)] = [("Off", nil), ("Silent", .silent), ("Loud", .loud)]
    let receiveTitle = !bindingReadable ? "Receive (unavailable)" : binding == nil ? "Receive (unbound)" : "Receive"
    let receive = UIMenu(title: receiveTitle, options: .singleSelection,
                        children: levels.map { title, level in
      let selected = bindingReadable && (binding == nil ? level == nil : binding?.level != nil && binding?.level == level)
      return UIAction(title: title, state: selected ? .on : .off) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self = self else { return }
          do {
            if let level = level { try self.bindBell(level: level) }
            else { try self.unbindBell() }
            if level == .loud {
              let granted = try await BellTower.shared.requestNotificationPermission()
              if !granted {
                self.showBellAlert(title: "Bell Alerts Unavailable",
                                   message: "Enable notifications for Blink in Settings. Bell state will still update.")
              }
            }
          } catch { self.showBellError(error) }
        }
      }
    })

    var elements: [UIMenuElement] = [copy, receive]
    if let setup = bell?.ringSetup {
      // ring needs the Bell ID to encrypt, and these Bells only accept encrypted rings.
      elements.insert(UIAction(title: "Copy ring Setup", image: UIImage(systemName: "terminal")) { _ in
        UIPasteboard.general.string = setup
      }, at: 1)
    }
    if let bell = bell {
      elements.append(UIAction(title: "Pending Questions", image: UIImage(systemName: "questionmark.bubble")) { [weak self] _ in
        self?.present(BellInbox.controller(for: bell.id), animated: true)
      })
      elements.insert(bellConnectMenu(bell), at: elements.firstIndex { $0 === receive }.map { $0 + 1 } ?? elements.count)
      if (try? BellTower.shared.pairingRelay().canShare(bell)) == true {
        elements.append(UIAction(title: "Share Bell", image: UIImage(systemName: "qrcode.viewfinder")) { [weak self] _ in
          self?.startPairing(bell)
        })
      }
      elements.append(UIAction(title: "Relay Status", image: UIImage(systemName: "network")) { [weak self] _ in
        self?.showBellToken(bell.senderValue, alertsAvailable: true)
      })
    }
    if let state = bellState {
      let summary = [state.title, state.state?.rawValue, state.progress.map { "\($0)%" }]
        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
      elements.append(UIAction(title: summary.isEmpty ? "State received" : summary,
                               attributes: .disabled) { _ in })
    }
    return [manager] + elements
  }

  private func joinAction() -> UIAction {
    UIAction(title: "Join Existing Bell", image: UIImage(systemName: "qrcode")) { [weak self] _ in
      self?.startPairing(nil)
    }
  }

  private func createAction() -> UIAction {
    UIAction(title: "Create Bell", image: UIImage(systemName: "bell.badge")) { [weak self] _ in
      self?.editBellName(nil)
    }
  }

  private func editBellName(_ record: LiveBellRelay.Record?) {
    let alert = UIAlertController(title: record == nil ? "Create Bell" : "Rename on This Device",
      message: "Choose a name (up to 128 UTF-8 bytes).", preferredStyle: .alert)
    alert.addTextField { field in
      field.text = record?.label
      field.placeholder = "Work"
    }
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    alert.addAction(UIAlertAction(title: record == nil ? "Create" : "Save", style: .default) { [weak self, weak alert] _ in
      guard let self, let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
      Task { @MainActor in
        guard !name.isEmpty, name.utf8.count <= 128 else {
          self.showBellAlert(title: "Invalid name", message: "Enter a short, non-empty name.")
          return
        }
        do {
          if let record {
            try BellTower.shared.pairingRelay().rename(record.bell.id, to: name)
          } else {
            let created = try self.createBell(name: name, replacing: true)
            let granted = try await BellTower.shared.requestNotificationPermission()
            self.showBellToken(created.senderValue, alertsAvailable: granted)
          }
        } catch { self.showBellError(error) }
      }
    })
    present(alert, animated: true)
  }

  private func savedBellMenu() -> UIMenu {
    var items: [UIMenuElement] = []
    if let relay = try? BellTower.shared.pairingRelay() {
      for record in relay.savedBells {
        let selected = record.ownerID == meta.key
        let use = UIAction(title: selected ? "Detach from This Tab" : "Use in This Tab") { [weak self] _ in
          guard let self else { return }
          do { try BellTower.shared.assign(selected ? nil : record.bell, to: self.meta.key) }
          catch { self.showBellError(error) }
        }
        let rename = UIAction(title: "Rename on This Device") { [weak self] _ in self?.editBellName(record) }
        let isDefault = record.isDefault == true
        let prefer = UIAction(title: isDefault ? "Clear Default" : "Set as Default") { [weak self] _ in
          do { try relay.setDefault(isDefault ? nil : record.bell.id) }
          catch { self?.showBellError(error) }
        }
        let remove = UIAction(title: record.joined == true ? "Leave Bell…" : "Delete for Everyone…",
                              attributes: .destructive) { [weak self] _ in self?.confirmRemoval(record) }
        let suffix = (isDefault ? " · Default" : "") + (record.joined == true ? " · Joined" : "")
        items.append(UIMenu(title: record.label + suffix,
          image: UIImage(systemName: selected ? "checkmark.circle.fill" : "bell"),
          children: [use, rename, prefer, remove]))
      }
    }
    if bell != nil { items.append(contentsOf: [joinAction(), createAction()]) }
    if items.isEmpty { items.append(UIAction(title: "No Saved Bells", attributes: .disabled) { _ in }) }
    return UIMenu(title: "Bell Manager", image: UIImage(systemName: "bell.badge"), children: items)
  }

  private func confirmRemoval(_ record: LiveBellRelay.Record) {
    let joined = record.joined == true
    let action = joined ? "Leave Bell" : "Delete for Everyone"
    let alert = UIAlertController(title: action + ": " + record.label + "?",
      message: joined ? "Only this device will stop receiving this bell." :
        "This permanently stops this bell on every paired device. Existing ring commands will stop working. To keep receiving, detach the tab instead.",
      preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    alert.addAction(UIAlertAction(title: action, style: .destructive) { [weak self] _ in
      do {
        let relay = try BellTower.shared.pairingRelay()
        guard relay.savedBells.contains(where: { $0.bell == record.bell && $0.joined == record.joined }) else { return }
        try BellTower.shared.retireBell(record.bell.id, bellKey: record.bell.bellKey)
      } catch { self?.showBellError(error) }
    })
    present(alert, animated: true)
  }

  // Tapping a ring opens an SSH session: to the Blink host chosen here, or to
  // the host the ring names (the sender's hostname), then its tmux pane.
  private func bellConnectMenu(_ bell: Bell) -> UIMenu {
    let chosen = (try? BellTower.shared.connectHost(for: bell.id)) ?? nil
    var hosts = BellReconnect.connectableHosts((BKHosts.all() ?? []).compactMap { ($0 as? BKHosts)?.host })
    if let chosen = chosen, !hosts.contains(chosen) { hosts.insert(chosen, at: 0) }
    let set: (String?) -> Void = { [weak self] host in
      do { try BellTower.shared.setConnectHost(host, for: bell.id) }
      catch { self?.showBellError(error) }
    }
    var choices: [UIMenuElement] = [
      UIAction(title: "Host Named in Ring", state: chosen == nil ? .on : .off) { _ in set(nil) }
    ]
    choices += hosts.map { host in UIAction(title: host, state: host == chosen ? .on : .off) { _ in set(host) } }
    if hosts.isEmpty {
      choices.append(UIAction(title: "Add hosts in Settings ▸ Hosts", attributes: .disabled) { _ in })
    }
    return UIMenu(title: chosen.map { "Connect To: \($0)" } ?? "Connect To",
                  image: UIImage(systemName: "arrow.up.right.square"), options: .singleSelection, children: choices)
  }

  private func showBellToken(_ token: String, alertsAvailable: Bool) {
    let permission = alertsAvailable ? "" : "\n\nAlerts are disabled. Enable notifications for Blink in Settings."
    let alert = BellTokenAlert(title: "Bell Token",
      message: "Relay registration may still be pending. The token works once the Relay accepts the Bell.\n\n\(token)\(permission)", preferredStyle: .alert)
    if let bell = bell {
      alert.operationObservation = BellTower.shared.operationStatus(for: bell.id).sink { [weak alert] status in
        alert?.message = "\(status.description)\n\n\(token)\(permission)"
      }
    }
    alert.addAction(UIAlertAction(title: "Copy", style: .default) { _ in UIPasteboard.general.string = token })
    alert.addAction(UIAlertAction(title: "Done", style: .cancel))
    guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
    present(alert, animated: true)
  }

  private func showBellError(_ error: Error) {
    showBellAlert(title: "Bell", message: error.localizedDescription)
  }

  private func showBellAlert(title: String, message: String) {
    guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default))
    present(alert, animated: true)
  }
}

extension TermController {
  private func startPairing(_ owner: Bell?) {
    guard #available(iOS 16.0, *), owner != nil || DataScannerViewController.isSupported else {
      showBellAlert(title: "Bell", message: "Pairing requires a device with Live Text scanning on iOS 16 or newer.")
      return
    }
    do {
      let relay = try BellTower.shared.pairingRelay()
      let sheet = BellPairingSheet()
      sheet.owner = owner
      sheet.scope = try relay.pairingScope()
      sheet.join = { [weak self] incoming in
        guard let self = self, self.viewIfLoaded?.window != nil else { throw BellError.missingPayload }
        try self.joinBell(incoming)
      }
      present(UINavigationController(rootViewController: sheet), animated: true)
    } catch { showBellError(error) }
  }
}

@available(iOS 16.0, *)
private final class BellPairingSheet: UIViewController, DataScannerViewControllerDelegate {
  var owner: Bell?
  var scope = ""
  var join: ((Bell) throws -> Void)?
  private var pairing: BellPairing?
  private var listener: NWListener?
  private var connection: NWConnection?
  private var timeout: DispatchWorkItem?
  private var started = false
  private let label = UILabel()
  private let image = UIImageView()
  private let button = UIButton(configuration: .filled())
  private var observation: AnyCancellable?
  private var scanning = false

  override func viewDidLoad() {
    super.viewDidLoad()
    title = owner == nil ? "Join Existing Bell" : "Share Bell"
    navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
      self?.stop()
      self?.dismiss(animated: true)
    })
    view.backgroundColor = .systemBackground
    label.numberOfLines = 0
    label.textAlignment = .center
    image.contentMode = .scaleAspectFit
    image.layer.magnificationFilter = .nearest
    image.layer.minificationFilter = .nearest
    for item in [label, image, button] as [UIView] {
      item.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(item)
    }
    // Give the QR an explicit square instead of using its tiny intrinsic size.
    let guide = view.safeAreaLayoutGuide
    let fill = image.widthAnchor.constraint(equalTo: guide.widthAnchor, constant: -32)
    fill.priority = .defaultHigh
    image.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    image.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    label.setContentCompressionResistancePriority(.required, for: .vertical)
    NSLayoutConstraint.activate([
      label.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
      label.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
      label.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      image.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      image.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 16),
      image.heightAnchor.constraint(equalTo: image.widthAnchor),
      image.widthAnchor.constraint(lessThanOrEqualTo: guide.widthAnchor, constant: -32), fill,
      image.bottomAnchor.constraint(lessThanOrEqualTo: guide.bottomAnchor, constant: -12),
      button.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      button.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 20)
    ])
    button.setTitle(owner == nil ? "Scan again" : "New code", for: .normal)
    button.isHidden = true
    button.addAction(UIAction { [weak self] _ in self?.begin() }, for: .touchUpInside)
    NotificationCenter.default.addObserver(self, selector: #selector(backgrounded),
      name: UIApplication.didEnterBackgroundNotification, object: nil)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if !started { started = true; begin() }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || navigationController?.isBeingDismissed == true { stop() }
  }

  @objc private func backgrounded() {
    if pairing != nil { retry("Pairing stopped. Start again with both devices nearby.") }
  }

  private func begin() {
    button.isHidden = true
    if owner == nil {
      label.text = "Scan the code on your other device."
      Task { @MainActor [weak self] in await self?.scan() }
    } else {
      share()
    }
  }

  private func stop() {
    timeout?.cancel()
    timeout = nil
    connection?.cancel()
    connection = nil
    listener?.cancel()
    listener = nil
    pairing = nil
    image.image = nil
  }

  private func retry(_ message: String) {
    stop()
    label.text = message
    button.isHidden = false
  }

  private func expire(after seconds: Int) {
    timeout?.cancel()
    let task = DispatchWorkItem { [weak self] in
      self?.retry("Pairing timed out. Allow Local Network access on both devices and try again.")
    }
    timeout = task
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: task)
  }

  private var parameters: NWParameters {
    let parameters = NWParameters.tcp
    parameters.includePeerToPeer = true
    return parameters
  }

  private func share() {
    do {
      guard let owner = owner, try BellTower.shared.pairingRelay().canShare(owner) else {
        throw BellPairing.Problem.unavailable
      }
      let invitation = BellPairing()
      pairing = invitation
      let server = try NWListener(using: parameters)
      listener = server
      server.service = NWListener.Service(name: invitation.serviceName, type: BellPairing.serviceType)
      label.text = "Preparing nearby pairing…"
      server.stateUpdateHandler = { [weak self, weak server] state in
        guard let self = self, let server = server, self.listener === server else { return }
        switch state {
        case .ready:
          self.label.text = "Scan with Join Existing Bell on your trusted device. This grants full Bell control. Code expires in 2 minutes."
          self.display(invitation.code)
          self.expire(after: 120)
        case .failed: self.retry("Cannot share. Check Local Network access for Blink.")
        default: break
        }
      }
      server.newConnectionHandler = { [weak self, weak server] peer in
        guard let self = self, let server = server, self.listener === server,
              self.connection == nil else { peer.cancel(); return }
        self.connection = peer
        peer.start(queue: .main)
        self.receive(64, from: peer) { [weak self, weak peer] request in
          guard let self = self, let peer = peer else { return }
          do {
            guard try BellTower.shared.pairingRelay().canShare(owner) else { throw BellPairing.Problem.unavailable }
            let reply = try invitation.seal(owner, request: request, scope: self.scope)
            self.listener?.cancel()
            self.listener = nil
            self.image.image = nil
            self.label.text = "Sending encrypted Bell…"
            let frame = Data([UInt8(reply.count >> 8), UInt8(truncatingIfNeeded: reply.count)]) + reply
            peer.send(content: frame, completion: .contentProcessed { [weak self, weak peer] error in
              guard let self = self, let peer = peer, self.connection === peer else { return }
              if error != nil { self.retry("Transfer interrupted."); return }
              self.stop()
              self.label.text = "Bell sent. Check Relay Status on the joining device."
            })
          } catch { self.retry(BellPairing.Problem.invalid.localizedDescription) }
        }
      }
      server.start(queue: .main)
      expire(after: 30)
    } catch { retry(error.localizedDescription) }
  }

  private func receive(_ size: Int, from peer: NWConnection, then handle: @escaping @MainActor (Data) -> Void) {
    peer.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self, weak peer] data, _, _, error in
      guard let self = self, let peer = peer, self.connection === peer else { return }
      guard error == nil, let data = data, data.count == size else {
        self.retry("Pairing interrupted. Check that both devices use the same relay and try again.")
        return
      }
      Task { @MainActor [weak self, weak peer] in
        guard let self = self, let peer = peer, self.connection === peer else { return }
        handle(data)
      }
    }
  }

  private func connect(_ value: String) {
    do {
      let receiver = try BellPairing(scanning: value)
      pairing = receiver
      let endpoint = NWEndpoint.service(name: receiver.serviceName, type: BellPairing.serviceType,
                                        domain: "local.", interface: nil)
      let peer = NWConnection(to: endpoint, using: parameters)
      connection = peer
      label.text = "Connecting to the sharing device…"
      expire(after: 30)
      peer.start(queue: .main)
      peer.send(content: receiver.request(scope: scope), completion: .contentProcessed { [weak self, weak peer] error in
        guard let self = self, let peer = peer, self.connection === peer else { return }
        if error != nil { self.retry("Cannot reach the sharing device."); return }
        self.receive(2, from: peer) { [weak self, weak peer] header in
          guard let self = self, let peer = peer else { return }
          let length = header.reduce(0) { $0 * 256 + Int($1) }
          guard (61...2048).contains(length) else { self.retry("Invalid pairing reply."); return }
          self.receive(length, from: peer) { [weak self] data in
            guard let self = self else { return }
            self.stop()
            do {
              let incoming = try receiver.open(data, scope: self.scope)
              guard let join = self.join else { throw BellError.missingPayload }
              try join(incoming)
              self.observation = BellTower.shared.operationStatus(for: incoming.id).sink { [weak self] status in
                self?.label.text = status.description
              }
              Task { @MainActor [weak self] in
                if (try? await BellTower.shared.requestNotificationPermission()) != true {
                  self?.observation = nil
                  self?.label.text = "Enable Blink notifications in Settings, then check Bell → Relay Status."
                }
              }
            } catch { self.retry(error.localizedDescription) }
          }
        }
      })
    } catch { retry(BellPairing.Problem.invalid.localizedDescription) }
  }

  private func display(_ value: String) {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return }
    filter.setValue(Data(value.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let qr = filter.outputImage else { return }
    let bounds = qr.extent.insetBy(dx: -4, dy: -4)
    let padded = qr.composited(over: CIImage(color: .white).cropped(to: bounds))
    let rendered = padded.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
    guard let cg = CIContext().createCGImage(rendered, from: rendered.extent) else {
      retry("Could not draw the pairing code.")
      return
    }
    image.image = UIImage(cgImage: cg)
  }

  private func scan() async {
    guard !scanning else { return }
    scanning = true
    guard await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable,
          view.window != nil else {
      label.text = "Camera unavailable. Check Blink’s camera permission in Settings."
      scanning = false
      button.isHidden = false
      return
    }
    let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
    scanner.delegate = self
    let nav = UINavigationController(rootViewController: scanner)
    nav.isModalInPresentation = true
    scanner.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self, weak scanner] _ in
      scanner?.stopScanning()
      scanner?.dismiss(animated: true)
      self?.scanning = false
      self?.button.isHidden = false
    })
    present(nav, animated: true) { [weak self, weak scanner] in
      do { try scanner?.startScanning() } catch {
        scanner?.dismiss(animated: true)
        self?.retry("Camera failed to start. Try again.")
        self?.scanning = false
      }
    }
  }

  func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                   allItems: [RecognizedItem]) {
    guard scanning else { return }
    for case .barcode(let barcode) in addedItems {
      guard let value = barcode.payloadStringValue else { continue }
      scanning = false
      dataScanner.stopScanning()
      dataScanner.dismiss(animated: true) { [weak self] in self?.connect(value) }
      return
    }
  }

}
