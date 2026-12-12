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
import AVFoundation
import CoreImage

private final class BellTokenAlert: UIAlertController {
  var operationObservation: AnyCancellable?
}

extension TermController {
  // Rebuilt by BlinkMenu's uncached provider; reads the persisted local binding.
  @objc func bellMenuElements() -> [UIMenuElement] {
    guard bell != nil else {
      let join = UIAction(title: "Join Existing Bell", image: UIImage(systemName: "qrcode")) { [weak self] _ in
        self?.startPairing(nil)
      }
      return [join, UIAction(title: "Create Bell", image: UIImage(systemName: "bell.badge")) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self = self else { return }
          do {
            // Required inputs stay explicit, including the name.
            let name = self.title.flatMap { $0.isEmpty ? nil : $0 } ?? self.meta.key.uuidString
            let bell = try self.createBell(name: name)
            let granted = try await BellTower.shared.requestNotificationPermission()
            self.showBellToken(bell.senderValue, alertsAvailable: granted)
          } catch { self.showBellError(error) }
        }
      }]
    }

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
    return elements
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
    guard #available(iOS 16.0, *), DataScannerViewController.isSupported else {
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
  private let pairing = BellPairing()
  private let label = UILabel()
  private let image = UIImageView()
  private let button = UIButton(configuration: .filled())
  private var observation: AnyCancellable?
  private var scanning = false

  override func viewDidLoad() {
    super.viewDidLoad()
    title = owner == nil ? "Join Existing Bell" : "Share Bell"
    navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
      self?.dismiss(animated: true)
    })
    view.backgroundColor = .systemBackground
    label.numberOfLines = 0
    label.textAlignment = .center
    image.contentMode = .scaleAspectFit
    image.layer.magnificationFilter = .nearest
    image.layer.minificationFilter = .nearest
    let stack = UIStackView(arrangedSubviews: [label, image, button])
    stack.axis = .vertical
    stack.spacing = 14
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: 16),
      stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -16),
      stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 18),
      stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -18)
    ])
    image.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    image.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    image.setContentHuggingPriority(.defaultLow, for: .vertical)
    button.addAction(UIAction { [weak self] _ in
      Task { @MainActor in await self?.scan() }
    }, for: .touchUpInside)
    if owner == nil {
      label.text = "On your other device, choose Bell → Share Bell and scan this code. Compare: " +
        ((try? BellPairing.fingerprint(pairing.request)) ?? "")
      display(pairing.request)
      button.setTitle("Scan encrypted reply", for: .normal)
    } else {
      label.text = "On your own second device, choose Bell → Join Existing Bell. Sharing grants full control of this Bell, including deletion."
      button.setTitle("Scan joining device", for: .normal)
    }
  }

  private func display(_ value: String) {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return }
    filter.setValue(Data(value.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let qr = filter.outputImage else { return }
    let bounds = qr.extent.insetBy(dx: -4, dy: -4)
    let padded = qr.composited(over: CIImage(color: .white).cropped(to: bounds))
    guard let cg = CIContext().createCGImage(padded, from: bounds) else { return }
    image.image = UIImage(cgImage: cg)
  }

  private func scan() async {
    guard !scanning else { return }
    scanning = true
    guard await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable,
          view.window != nil else {
      label.text = "Camera unavailable. Check Blink’s camera permission in Settings."
      scanning = false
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
    })
    present(nav, animated: true) { [weak self, weak scanner] in
      do { try scanner?.startScanning() } catch {
        scanner?.dismiss(animated: true)
        self?.label.text = "Camera failed to start. Try again."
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
      dataScanner.dismiss(animated: true) { [weak self] in self?.confirm(value) }
      return
    }
  }

  private func confirm(_ value: String) {
    do {
      let prompt: String
      let incoming: Bell?
      if owner != nil {
        incoming = nil
        prompt = "Only share if this matches your joining device: " + (try BellPairing.fingerprint(value)) +
          ". This gives it full Bell control."
      } else {
        incoming = try pairing.open(value, scope: scope)
        prompt = "Join this Bell from your trusted device and enable loud notifications?"
      }
      let alert = UIAlertController(title: title, message: prompt, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
      alert.addAction(UIAlertAction(title: owner == nil ? "Join" : "Matches — Share", style: .default) { [weak self] _ in
        guard let self = self else { return }
        do {
          if let incoming = incoming, let join = self.join {
            try join(incoming)
            self.image.image = nil
            self.observation = BellTower.shared.operationStatus(for: incoming.id).sink { [weak self] status in
              self?.label.text = status.description
            }
            Task { @MainActor [weak self] in
              if (try? await BellTower.shared.requestNotificationPermission()) != true {
                self?.observation = nil
                self?.label.text = "Enable Blink notifications in Settings, then check Bell → Relay Status."
              }
            }
          } else if let owner = self.owner {
            guard try BellTower.shared.pairingRelay().canShare(owner) else { throw BellPairing.Problem.unavailable }
            self.display(try BellPairing.seal(owner, request: value, scope: self.scope))
            self.label.text = "On the joining device tap Scan encrypted reply, then scan this code."
          }
          self.button.isHidden = true
        } catch { self.label.text = error.localizedDescription }
      })
      present(alert, animated: true)
    } catch { label.text = BellPairing.Problem.invalid.localizedDescription }
  }
}
