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

import Foundation
import CryptoKit

// Decode the Relay envelope from APNs userInfo. Currently mocked. Replace with the Relay codec before accepting real traffic.
struct BellMockPush: Decodable {
  var stateVersion: Int64? = nil
  var preparedTitle: String? = nil
  var preparedBody: String? = nil
  /// Set only for encrypted messages whose meta names a host.
  var reconnect: BellReconnect? = nil
  var form: BellAskForm? = nil
  let mock: Bool
  let bellID: UUID
  let messageID: UUID?
  let status: Status?

  struct Status: Decodable {
    let title: String?
    let body: String?
    let state: String?
    let progress: Int?
  }

  private enum CodingKeys: String, CodingKey {
    case mock, status
    case bellID = "bell_id"
    case messageID = "message_id"
  }

  static func decode(_ userInfo: [AnyHashable: Any], contentSecret: String? = nil) -> BellMockPush? {
    if let envelope = userInfo["bell"] as? [String: Any], envelope["v"] != nil {
      return try? BellWireEnvelope.decode(envelope, contentSecret: contentSecret)
    }
    guard let envelope = userInfo["bell"] as? [String: Any],
          let data = try? JSONSerialization.data(withJSONObject: envelope),
          let push = try? JSONDecoder().decode(Self.self, from: data), push.mock else { return nil }
    if let status = push.status {
      guard push.messageID != nil,
            status.progress.map({ (0...100).contains($0) }) ?? true,
            status.state.map({ ["idle", "busy", "ok", "warn", "error", "attention"].contains($0) }) ?? true else {
        return nil
      }
    }
    return push
  }
}


// Production Relay v1 codec. Mock JSON never participates in this branch.
// Keep byte encodings aligned with bellproto and its shared golden vectors.
enum BellWireEnvelope {
  static func bytes(_ text: String) -> Data? {
    let raw = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: raw + String(repeating: "=", count: (4 - raw.count % 4) % 4))
  }

  static func uuid(_ hex: String) -> UUID? {
    guard hex.count == 32, hex.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
    let c = Array(hex)
    let value = [String(c[0..<8]), String(c[8..<12]), String(c[12..<16]), String(c[16..<20]), String(c[20..<32])].joined(separator: "-")
    return UUID(uuidString: value)
  }

  static func bellID(_ userInfo: [AnyHashable: Any]) -> UUID? {
    guard let e = userInfo["bell"] as? [String: Any], let id = e["bell_id"] as? String else { return nil }
    return uuid(id)
  }

  enum Invalid: Error { case envelope }

  static func decode(_ e: [String: Any], contentSecret: String?) throws -> BellMockPush {
    guard e["v"] as? Int == 1, e["mock"] == nil,
          let hex = e["bell_id"] as? String, let bellID = uuid(hex),
          let id = e["id"] as? String, let idBytes = bytes(id), idBytes.count == 16,
          let messageID = uuid(idBytes.map { String(format: "%02x", $0) }.joined()),
          let ts = e["ts"] as? Int64, ts > 0 else { throw Invalid.envelope }
    let state = e["state"] as? String
    let progress = e["progress"] as? Int
    guard state.map({ ["idle", "busy", "ok", "warn", "error", "attention"].contains($0) }) ?? true,
          progress.map({ (0...100).contains($0) }) ?? true else { throw Invalid.envelope }
    var readable = e
    if e["enc"] as? Bool == true {
      guard let secret = contentSecret, let key = bytes(secret), key.count == 32,
            let ct = e["ct"] as? String, let sealed = bytes(ct) else { throw Invalid.envelope }
      var aad = Data("blinkbell/v1".utf8)
      var bellBytes = bellID.uuid
      withUnsafeBytes(of: &bellBytes) { aad.append(contentsOf: $0) }
      aad.append(idBytes)
      var timestamp = ts.bigEndian
      withUnsafeBytes(of: &timestamp) { aad.append(contentsOf: $0) }
      let clear = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed), using: SymmetricKey(data: key), authenticating: aad)
      guard let fields = try JSONSerialization.jsonObject(with: clear) as? [String: Any] else { throw Invalid.envelope }
      readable = fields
    }
    let title = readable["title"] as? String ?? readable["ask_prompt"] as? String
    let body = readable["body"] as? String
    let status: BellMockPush.Status? = state != nil || progress != nil
      ? .init(title: title, body: body, state: state, progress: progress) : nil
    var result = BellMockPush(mock: false, bellID: bellID, messageID: messageID, status: status)
    result.stateVersion = e["state_version"] as? Int64
    result.preparedTitle = title
    result.preparedBody = body
    if e["enc"] as? Bool == true { result.reconnect = BellReconnect(meta: readable["meta"]) }
    if let raw = readable["form"], e["enc"] as? Bool == true {
      guard let ask = e["ask"] as? [String: Any], ask["kind"] as? String == "form",
            ask["ask_id"] as? String == e["id"] as? String else { throw Invalid.envelope }
      let form = try JSONDecoder().decode(BellAskForm.self, from: JSONSerialization.data(withJSONObject: raw))
      guard form.valid else { throw Invalid.envelope }
      result.form = form
      result.reconnect = nil
    }
    return result
  }
}

struct BellAskForm: Decodable {
  struct Question: Decodable {
    struct Option: Decodable {
      let label: String
      let description: String?
    }
    let question: String
    let options: [Option]
    let multiSelect: Bool
    let other: Bool
  }
  let questions: [Question]
  var valid: Bool {
    (1...4).contains(questions.count) && questions.allSatisfy { q in
      !q.question.isEmpty && q.options.count <= 10 && (!q.options.isEmpty || q.other) &&
      Set(q.options.map(\.label)).count == q.options.count && q.options.allSatisfy { !$0.label.isEmpty }
    }
  }

  // Stable categories avoid registering private labels globally or overwriting
  // another pending question's actions. The notification body provides the key.
  struct QuickChoices {
    static let counts = 1...4
    static func category(_ count: Int) -> String { "BELL_CHOICES_\(count)" }
    static func action(_ index: Int) -> String { "BELL_PICK_\(index + 1)" }

    let question: Question
    var category: String { Self.category(question.options.count) }
    var buttons: [(id: String, label: String)] {
      question.options.enumerated().map { (Self.action($0.offset), $0.element.label) }
    }
    var body: String {
      question.options.enumerated().map { "\($0.offset + 1). \($0.element.label)" }
        .joined(separator: "\n")
    }
    func answer(category: String, action: String) -> [[String]]? {
      guard category == self.category,
            let i = question.options.indices.first(where: { Self.action($0) == action }) else { return nil }
      return [[question.options[i].label]]
    }
  }

  var quickChoices: QuickChoices? {
    guard valid, questions.count == 1, let q = questions.first, !q.multiSelect,
          QuickChoices.counts.contains(q.options.count),
          q.options.allSatisfy({ !$0.label.contains(where: { $0.isNewline }) &&
            !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
    return QuickChoices(question: q)
  }

  enum Invalid: Error { case answer }
  static func seal(_ answers: [[String]], secret: String, bellID: UUID, askID: String) throws -> String {
    let data = try JSONEncoder().encode(answers)
    guard data.count <= 2020, let key = BellWireEnvelope.bytes(secret), key.count == 32 else { throw Invalid.answer }
    let id = bellID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let aad = Data("blinkbell/answer/v2:\(id):\(askID)".utf8)
    let box = try ChaChaPoly.seal(data, using: SymmetricKey(data: key), authenticating: aad)
    return "v2." + box.combined.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }
}


/// Where a tapped ring should take you: a host as Blink knows it and,
/// optionally, a tmux target. `ring` puts both in its encrypted meta, under
/// the same keys Wink uses for OSC 7501 rings ("host", "tmux").
///
/// Read only from encrypted messages: the content secret authenticates
/// them, while cleartext meta can come from anyone holding the token. Both
/// values become words of an ssh command, so they're limited to characters
/// that need no quoting and can't start an option.
struct BellReconnect: Equatable {
  let host: String
  let tmux: String?

  init?(meta: Any?) {
    guard let meta = meta as? [String: Any], let host = meta["host"] as? String,
          Self.isPlainWord(host, extra: "@") else { return nil }
    self.host = host
    if let target = meta["tmux"] as? String, Self.isPlainWord(target, extra: ":") {
      self.tmux = target
    } else {
      self.tmux = nil
    }
  }

  init(host: String, tmux: String?) {
    self.host = host
    self.tmux = tmux
  }

  /// `ssh -t HOST -- tmux attach-session -t TARGET`, or `ssh HOST`.
  var sshCommand: String {
    guard let tmux = tmux else { return "ssh \(host)" }
    return "ssh -t \(host) -- tmux attach-session -t \(tmux)"
  }

  /// A host chosen for the Bell in Blink wins over the one named in the
  /// ring, which is the sender's own hostname and often not a Blink host.
  /// The tmux pane still comes from the ring.
  static func resolve(chosenHost: String?, fromRing: BellReconnect?) -> BellReconnect? {
    guard let host = chosenHost, isPlainWord(host, extra: "@") else { return fromRing }
    return BellReconnect(host: host, tmux: fromRing?.tmux)
  }

  /// Blink host aliases that can be used in the reconnect command, sorted.
  static func connectableHosts(_ aliases: [String]) -> [String] {
    Array(Set(aliases.filter { isPlainWord($0, extra: "@") }))
      .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
  }

  static func isPlainWord(_ s: String, extra: String) -> Bool {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-" + extra)
    return !s.isEmpty && s.utf8.count <= 128 && !s.hasPrefix("-") && !s.hasPrefix(".")
      && s.unicodeScalars.allSatisfy { allowed.contains($0) }
  }
}
