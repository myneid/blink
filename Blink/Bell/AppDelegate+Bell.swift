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
import SwiftUI
import UserNotifications
import StoreKit

// App composition root: the transport knows neither product IDs nor build settings.
@MainActor struct BellAppPurchaseProof: BellPurchaseProofProvider {
  func enrollmentProof() async throws -> String {
    #if DEBUG
    if let token = ProcessInfo.processInfo.environment["BELL_PAID_TOKEN"], !token.isEmpty { return token }
    #endif
    let products: Set<String> = [ProductBlinkPlusID, ProductBlinkShellPlusID,
                                 ProductBlinkBuildBasicID, ProductBlinkPlusBuildBasicID]
    for await entitlement in StoreKit.Transaction.currentEntitlements {
      if case .verified(let transaction) = entitlement, products.contains(transaction.productID),
         transaction.environment == .production, transaction.revocationDate == nil,
         transaction.expirationDate.map({ $0 > Date() }) ?? true {
        return entitlement.jwsRepresentation
      }
    }
    // TestFlight and App Store can distribute the same binary. Use Apple's
    // signed install environment rather than a build flag or receipt filename.
    if let installation = try? await AppTransaction.shared,
       case .verified(let app) = installation, app.environment == .sandbox,
       !app.appTransactionID.isEmpty {
      return installation.jwsRepresentation
    }
    throw LiveBellRelay.Failure.missingEnrollment
  }
}

@MainActor enum BellAppSetup {
  static func makeTower() -> BellTower {
    let info = Bundle.main.infoDictionary ?? [:]
    func setting(_ key: String, fallback: String) -> String {
      guard let value = info[key] as? String, !value.isEmpty, !value.contains("$(") else { return fallback }
      return value
    }
    guard setting("BELL_RELAY_ENABLED", fallback: "YES") != "NO" else {
      return BellTower(relay: UnavailableBellRelay(error: BellSetupError.disabled))
    }
    #if DEBUG
    let defaultEnvironment = "sandbox"
    // Diagnostic launch overrides remain available for Carlos's development Relay.
    let address = UserDefaults.standard.string(forKey: "BellRelayURL") ?? setting("BELL_RELAY_URL", fallback: "https://bell.blink.sh")
    let fallback = UserDefaults.standard.string(forKey: "BellAPNsEnvironment") ?? setting("BELL_APNS_ENVIRONMENT", fallback: defaultEnvironment)
    #else
    let address = setting("BELL_RELAY_URL", fallback: "https://bell.blink.sh")
    let fallback = setting("BELL_APNS_ENVIRONMENT", fallback: "production")
    #endif
    // App Store builds can lack an embedded profile. Keep the distribution
    // fallback in that case, but never override a known signing environment.
    let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
      .flatMap { try? Data(contentsOf: $0) }
    let environment = BellPushEnvironment.resolve(profile: profile, fallback: fallback)
    guard let url = URL(string: address), let topic = Bundle.main.bundleIdentifier else {
      return BellTower(relay: UnavailableBellRelay(error: LiveBellRelay.Failure.configuration))
    }
    let configuration = LiveBellRelay.Configuration(baseURL: url, topic: topic, environment: environment)
    guard configuration.isValid else { return BellTower(relay: UnavailableBellRelay(error: LiveBellRelay.Failure.configuration)) }
    do { return BellTower(relay: try LiveBellRelay(configuration: configuration, proofProvider: BellAppPurchaseProof())) }
    catch { return BellTower(relay: UnavailableBellRelay(error: error)) }
  }
}

enum BellSetupError: LocalizedError {
  case disabled
  var errorDescription: String? { "Bell Relay is disabled in this build." }
}

@MainActor
extension AppDelegate {
  @objc(startBellTower)
  func startBellTower() {
    UNUserNotificationCenter.current().getNotificationCategories { existing in
      let actions = [UNNotificationAction(identifier: "BELL_APPROVE", title: "Approve", options: [.authenticationRequired]),
                     UNNotificationAction(identifier: "BELL_DENY", title: "Deny", options: [.authenticationRequired])]
      let category = UNNotificationCategory(identifier: "BELL_CONFIRM", actions: actions, intentIdentifiers: [])
      let answer = UNNotificationAction(identifier: "BELL_ANSWER", title: "Answer", options: [.foreground, .authenticationRequired])
      let form = UNNotificationCategory(identifier: "BELL_FORM", actions: [answer], intentIdentifiers: [])
      let menus = BellAskForm.QuickChoices.counts.map { count in
        let picks = (0..<count).map { index in
          UNNotificationAction(identifier: BellAskForm.QuickChoices.action(index),
                               title: "Choose \(index + 1)", options: [.authenticationRequired])
        }
        return UNNotificationCategory(identifier: BellAskForm.QuickChoices.category(count),
                                      actions: picks, intentIdentifiers: [])
      }
      var categories = existing.filter { $0.identifier != "BELL_CONFIRM" && $0.identifier != "BELL_FORM" }
      for menu in menus {
        categories = categories.filter { $0.identifier != menu.identifier }
        categories.insert(menu)
      }
      categories.insert(category)
      categories.insert(form)
      UNUserNotificationCenter.current().setNotificationCategories(categories)
    }
    BellTower.shared = BellAppSetup.makeTower()
    BellTower.shared.start()
  }

  @objc(handleBellAction:completionHandler:)
  func handleBellAction(_ response: UNNotificationResponse, completionHandler: @escaping () -> Void) -> Bool {
    let info = response.notification.request.content.userInfo
    let isForm = ((info["bell"] as? [String: Any])?["ask"] as? [String: Any])?["kind"] as? String == "form"
    guard isForm || ["BELL_APPROVE", "BELL_DENY"].contains(response.actionIdentifier) else { return false }
    guard let bellID = BellWireEnvelope.bellID(info), let envelope = info["bell"] as? [String: Any],
          let ask = envelope["ask"] as? [String: Any], let askID = ask["ask_id"] as? String, askID == envelope["id"] as? String,
          envelope["enc"] as? Bool == true,
          let binding = try? BellBindingStore().binding(for: bellID),
          let push = BellMockPush.decode(info, contentSecret: binding.contentSecret),
          let expiry = ask["expires_at"] as? Double, expiry > Date().timeIntervalSince1970 else { completionHandler(); return true }
    if isForm {
      guard let form = push.form, let secret = binding.contentSecret else { completionHandler(); return true }
      if let answers = form.quickChoices?.answer(category: response.notification.request.content.categoryIdentifier,
                                                action: response.actionIdentifier) {
        BellInbox.remember(envelope, bellID: bellID, id: askID)
        Task { @MainActor in
          defer { completionHandler() }
          guard expiry > Date().timeIntervalSince1970,
                let verdict = try? BellAskForm.seal(answers, secret: secret, bellID: bellID, askID: askID) else { return }
          await BellTower.shared.answerAsk(bellID: bellID, askID: askID, verdict: verdict)
        }
        return true
      }
      defer { completionHandler() }
      guard [UNNotificationDefaultActionIdentifier, "BELL_ANSWER"].contains(response.actionIdentifier) else { return true }
      BellInbox.remember(envelope, bellID: bellID, id: askID)
      let sheet = BellAnswerSheet(form: form, title: push.preparedTitle ?? "Blink Bell", expiry: expiry,
                                  bellID: bellID, askID: askID, secret: secret)
      Task { @MainActor in
        // A cold launch may deliver the response before the scene is ready.
        for _ in 0..<50 {
          let scene = (response.targetScene as? UIWindowScene) ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
          if let scene = scene, scene.activationState == .foregroundActive,
             var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
            while let next = top.presentedViewController { top = next }
            if !top.isBeingDismissed && !top.isBeingPresented {
              top.present(UIHostingController(rootView: sheet), animated: true)
              return
            }
          }
          try? await Task.sleep(nanoseconds: 100_000_000)
        }
      }
      return true
    }
    guard ask["kind"] as? String == "confirm", push.form == nil else { completionHandler(); return true }
    Task { @MainActor in
      await BellTower.shared.answerAsk(bellID: bellID, askID: askID, verdict: response.actionIdentifier == "BELL_APPROVE" ? "approve" : "deny")
      completionHandler()
    }
    return true
  }

  // MARK: APNs registration

  @objc(updateBellAPNsToken:)
  func updateBellAPNsToken(_ token: Data) {
    BellTower.shared.updateAPNsToken(token)
  }

  // MARK: Receipt

  @objc(handleBellBackgroundNotification:completionHandler:)
  func handleBellBackgroundNotification(_ userInfo: [AnyHashable: Any],
                                        completionHandler: @escaping (UIBackgroundFetchResult) -> Void) -> Bool {
    guard userInfo["bell"] != nil else { return false }
    guard let aps = userInfo["aps"] as? [String: Any],
          aps["content-available"] as? Int == 1,
          aps["alert"] == nil, aps["sound"] == nil, aps["badge"] == nil else {
      completionHandler(.noData)
      return true
    }
    guard let bellID = BellWireEnvelope.bellID(userInfo) ?? BellMockPush.decode(userInfo)?.bellID else {
      completionHandler(.failed)
      return true
    }
    Task { @MainActor in
      switch await BellTower.shared.refreshState(for: bellID) {
      case .ignored: completionHandler(.noData)
      case .updated: completionHandler(.newData)
      }
    }
    return true
  }

  // Foreground presentation
  // Apply optional Bell status through Tower, then request system presentation.
  @objc(presentBellNotification:)
  func presentBellNotification(_ notification: UNNotification) -> UNNotificationPresentationOptions {
    // Missing or unchanged status must not suppress presentation.
    processBellNotificationStatus(notification)
    return [.sound, .list, .banner, .badge]
  }

  private func processBellNotificationStatus(_ notification: UNNotification) {
    guard notification.request.trigger is UNPushNotificationTrigger,
          let id = BellWireEnvelope.bellID(notification.request.content.userInfo) ?? BellMockPush.decode(notification.request.content.userInfo)?.bellID,
          let binding = try? BellTower.shared.localBinding(for: id),
          binding.acceptsPlaintext || (notification.request.content.userInfo["bell"] as? [String: Any])?["enc"] as? Bool == true,
          let message = Bell.Message(notificationContent: notification.request.content, contentSecret: binding.contentSecret) else { return }
    do {
      try BellTower.shared.receiveNotificationStatus(message)
    } catch {
      Zuse.logger(.machine, "Bell").error("Could not apply Bell notification status")
    }
  }
}

private struct BellAnswerSheet: View {
  let form: BellAskForm
  let title: String
  let expiry: TimeInterval
  let bellID: UUID
  let askID: String
  let secret: String
  @Environment(\.dismiss) private var dismiss
  @State private var selections: [Int: Set<Int>] = [:]
  @State private var custom: [Int: String] = [:]
  @State private var sending = false
  @State private var result: String?
  @State private var tooLong = false

  private var answers: [[String]] {
    form.questions.indices.map { i in
      let text = (custom[i] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty { return [text] }
      return (selections[i] ?? []).sorted().map { form.questions[i].options[$0].label }
    }
  }

  var body: some View {
    NavigationView {
      Form {
        ForEach(form.questions.indices, id: \.self) { i in
          let question = form.questions[i]
          Section {
            Text(question.question).font(.headline)
            ForEach(question.options.indices, id: \.self) { j in
              let option = question.options[j]
              Button {
                custom[i] = ""
                var choice = selections[i] ?? []
                if choice.contains(j) { choice.remove(j) }
                else if question.multiSelect { choice.insert(j) }
                else { choice = [j] }
                selections[i] = choice
              } label: {
                HStack {
                  Image(systemName: selections[i]?.contains(j) == true ? "checkmark.circle.fill" : "circle")
                  VStack(alignment: .leading) {
                    Text(option.label)
                    if let detail = option.description { Text(detail).font(.caption).foregroundColor(.secondary) }
                  }
                }
              }
            }
            if question.other {
              TextField("Custom answer", text: Binding(get: { custom[i] ?? "" }, set: { value in
                custom[i] = value
                if !value.isEmpty { selections[i] = [] }
              }))
            }
          } header: {
            Text(question.multiSelect ? "Select one or more" : "Choose one")
          }.disabled(sending || result != nil)
        }
        if let message = result {
          Text(message)
        } else {
          if tooLong { Text("Answer too long. Shorten the text and try again.").foregroundColor(.red) }
          Button(sending ? "Sending…" : "Submit answer") { submit() }
            .disabled(sending || answers.contains(where: { $0.isEmpty }))
        }
      }
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { Button(result == nil ? "Cancel" : "Done") { dismiss() }.disabled(sending) }
    }
    .navigationViewStyle(.stack)
    .interactiveDismissDisabled(sending)
    .task {
      while !Task.isCancelled && result == nil {
        if !sending {
          if expiry <= Date().timeIntervalSince1970 { result = "This question expired."; return }
          if let ids = try? await BellTower.shared.pairingRelay().pendingForms(bellID),
             !ids.contains(askID), !sending, result == nil {
            result = "Already answered or closed."
            return
          }
        }
        do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
      }
    }
  }

  private func submit() {
    guard !sending else { return }
    guard expiry > Date().timeIntervalSince1970 else { result = "This question expired."; return }
    sending = true
    Task { @MainActor in
      defer { sending = false }
      do {
        let verdict = try BellAskForm.seal(answers, secret: secret, bellID: bellID, askID: askID)
        switch await BellTower.shared.answerAsk(bellID: bellID, askID: askID, verdict: verdict) {
        case "accepted": result = "Answer received by the relay."
        case "expired": result = "This question expired."
        case "resolved_elsewhere": result = "Already answered on another device."
        default: result = "Delivery not confirmed. Check the original session."
        }
      } catch { tooLong = true }
    }
  }
}

/// The relay knows only pending IDs. Cache ciphertext, never decoded question text.
@MainActor struct BellInbox: View {
  let bellID: UUID
  struct Entry: Identifiable {
    let id: String
    let title: String
    let form: BellAskForm
    let expiry: Double
    let secret: String
  }
  @State private var entries: [Entry] = []
  @State private var selected: Entry?
  @State private var status = "Checking questions…"
  @Environment(\.dismiss) private var dismiss

  static func controller(for id: UUID) -> UIViewController {
    UIHostingController(rootView: BellInbox(bellID: id))
  }

  static func remember(_ envelope: [String: Any], bellID: UUID, id: String) {
    let key = "BellInbox." + bellID.uuidString
    var cache = UserDefaults.standard.dictionary(forKey: key) ?? [:]
    guard envelope["enc"] as? Bool == true, let data = try? JSONSerialization.data(withJSONObject: envelope) else { return }
    cache[id] = data
    UserDefaults.standard.set(cache, forKey: key)
  }

  func refresh() async {
    do {
      let ids = try await BellTower.shared.pairingRelay().pendingForms(bellID)
      let notifications = await UNUserNotificationCenter.current().deliveredNotifications()
      let key = "BellInbox." + bellID.uuidString
      var cache = UserDefaults.standard.dictionary(forKey: key) ?? [:]
      for notification in notifications {
        let info = notification.request.content.userInfo
        if BellWireEnvelope.bellID(info) == bellID, let envelope = info["bell"] as? [String: Any],
           let id = envelope["id"] as? String, ids.contains(id), envelope["enc"] as? Bool == true {
          cache[id] = try JSONSerialization.data(withJSONObject: envelope)
        }
      }
      cache = cache.filter { ids.contains($0.key) }
      UserDefaults.standard.set(cache, forKey: key)
      guard let secret = try BellBindingStore().binding(for: bellID)?.contentSecret else {
        status = "No encryption key for this bell."; return
      }
      entries = cache.compactMap { id, value -> Entry? in
        guard let data = value as? Data, let e = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let push = try? BellWireEnvelope.decode(e, contentSecret: secret), push.bellID == bellID,
              e["id"] as? String == id, let form = push.form,
              let expiry = (e["ask"] as? [String: Any])?["expires_at"] as? Double, expiry > Date().timeIntervalSince1970 else { return nil }
        return Entry(id: id, title: push.preparedTitle ?? "Blink Bell", form: form, expiry: expiry, secret: secret)
      }.sorted { $0.expiry < $1.expiry }
      status = ids.isEmpty ? "No pending questions." : "No pending notifications available on this device."
    } catch { status = "Could not refresh. Pull down to retry." }
  }

  var body: some View {
    NavigationView {
      List {
        if entries.isEmpty { Text(status) }
        ForEach(entries) { entry in
          Button { selected = entry } label: {
            VStack(alignment: .leading) {
              Text(entry.title).font(.caption)
              Text(entry.form.questions.first?.question ?? "Question")
            }
          }
        }
      }
      .navigationTitle("Pending Questions")
      .toolbar { Button("Done") { dismiss() } }
      .refreshable { await refresh() }
      .task { await refresh() }
      .sheet(item: $selected, onDismiss: { Task { await refresh() } }) { entry in
        BellAnswerSheet(form: entry.form, title: entry.title, expiry: entry.expiry,
                        bellID: bellID, askID: entry.id, secret: entry.secret)
      }
    }.navigationViewStyle(.stack)
  }
}
