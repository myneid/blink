import Foundation

func require(_ condition: @autoclosure () -> Bool, _ label: String) {
  precondition(condition(), label)
}
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let vectors = try JSONSerialization.jsonObject(with: data) as! [String: Any]
let vector = (vectors["envelope"] as! [[String: Any]])[0]
func hexData(_ hex: String) -> Data {
  let c = Array(hex)
  return Data(stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...$0+1]), radix: 16)! })
}
func url64(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
var envelope: [String: Any] = [
  "v": 1, "bell_id": vector["bell_id_hex"]!, "id": url64(hexData(vector["message_id_hex"] as! String)),
  "ts": vector["ts"]!, "enc": true, "ct": vector["ct"]!, "state": "ok", "progress": 100
]
let secret = hexData(vector["content_secret_hex"] as! String).base64EncodedString()
let decoded = try BellWireEnvelope.decode(envelope, contentSecret: secret)
require(decoded.preparedTitle == "make · exit 0", "Go/Swift decryption vector")
require(decoded.preparedBody == "11m32s on build-01", "decrypted body")
require(decoded.status?.progress == 100, "status")
require(BellMockPush.decode(["bell": envelope]) == nil, "missing key fails closed")
require(BellMockPush.decode(["bell": envelope], contentSecret: Data(repeating: 0, count: 32).base64EncodedString()) == nil, "wrong key fails closed")
var changed = envelope
changed["ts"] = (vector["ts"] as! Int64) + 1
require(BellMockPush.decode(["bell": changed], contentSecret: secret) == nil, "AAD timestamp authentication")
changed = envelope; changed["bell_id"] = String(repeating: "0", count: 32)
require(BellMockPush.decode(["bell": changed], contentSecret: secret) == nil, "AAD destination authentication")
changed = envelope; changed["v"] = 2
require(BellMockPush.decode(["bell": changed], contentSecret: secret) == nil, "unknown version")
changed = envelope; changed["progress"] = 101
require(BellMockPush.decode(["bell": changed], contentSecret: secret) == nil, "invalid progress")
envelope["enc"] = false; envelope.removeValue(forKey: "ct"); envelope["title"] = "plaintext"
require(BellMockPush.decode(["bell": envelope])?.preparedTitle == "plaintext", "plaintext wire")
envelope.removeValue(forKey: "state"); envelope.removeValue(forKey: "progress")
require(BellMockPush.decode(["bell": envelope])?.status == nil, "Ring-only has no state effect")
print("10 Relay codec checks passed (including Go/Swift encrypted golden vector)")

// Go bellproto.Seal: zero test key, nonce 03 followed by 11 zero bytes.
let formID = url64(Data([2] + Array(repeating: 0, count: 15)))
let formBell = "01000000000000000000000000000000"
let formSecret = Data(repeating: 0, count: 32).base64EncodedString()
var formEnvelope: [String: Any] = [
  "v": 1, "bell_id": formBell, "id": formID, "ts": Int64(12345), "enc": true,
  "ask": ["kind": "form", "ask_id": formID],
  "ct": "AwAAAAAAAAAAAAAArt3ZAKuMtq2a1r8sVzLd7MZcAnFhJzzcWzvhU26HK2GZlG7_v30MnJuypcWy-5nL9HqHdw0NXsnnIbC7Q5ef2Nisu8Qlo1XWGiP2BJ3LbFROU5_pThRMIBHGu3znZVnV9prrNBJgg2eAG_n5NRgBBiiZEXX6__q7S8WKZ4HN9ACo71Ym13u6c_7r3uSn5RVI6CQexWOpuOtOnwm4kGT1jacvASZyvEMGQLfs2MlsIf33-84HM8KRfahNInC-68jyiGSUUe0scL8qtgXQ70LQ"
]
let formPush = try BellWireEnvelope.decode(formEnvelope, contentSecret: formSecret)
require(formPush.form?.questions.first?.multiSelect == true, "multi choice")
require(formPush.form?.questions.last?.other == true, "custom text")
formEnvelope["ask"] = ["kind": "confirm", "ask_id": formID]
require(BellMockPush.decode(["bell": formEnvelope], contentSecret: formSecret) == nil, "no downgrade")
let reply = try BellAskForm.seal([["Red", "Blue"], ["Zoë"]], secret: formSecret,
                                bellID: BellWireEnvelope.uuid(formBell)!, askID: formID)
require(reply.hasPrefix("v2.") && !reply.contains("Blue"), "encrypted reply")
if CommandLine.arguments.contains("--vector") { print(reply) }
print("4 encrypted form checks passed")

func choices(_ labels: [String], multi: Bool = false) -> BellAskForm {
  .init(questions: [.init(question: "Which?", options: labels.map { .init(label: $0, description: nil) },
                          multiSelect: multi, other: true)])
}
let pick = choices(["Red", "Blue", "Green", "Zoë"]).quickChoices!
require(pick.body == "1. Red\n2. Blue\n3. Green\n4. Zoë", "numbered preview")
require(pick.answer(category: pick.category, action: "BELL_PICK_4") == [["Zoë"]], "fourth choice")
require(pick.answer(category: pick.category, action: "BELL_PICK_1") == [["Red"]], "first choice")
require(pick.answer(category: "BELL_CHOICES_2", action: "BELL_PICK_1") == nil, "category mismatch")
require(pick.answer(category: pick.category, action: "BELL_PICK_5") == nil, "out of bounds")
require(pick.answer(category: pick.category, action: "BELL_ANSWER") == nil, "open app does not submit")
require(choices(["A", "B"], multi: true).quickChoices == nil, "multiple selections")
require(choices(["A", "B", "C", "D", "E"]).quickChoices == nil, "large menu")
require(choices([]).quickChoices == nil, "text only")
require(choices(["A\n2. B"]).quickChoices == nil, "ambiguous label")
require(formPush.form!.quickChoices == nil, "compound form")
print("11 quick choice checks passed")

let language = choices(["PHP", "Swift", "Go", "Rust"]).quickChoices!
require(language.buttons.map { $0.label } == ["PHP", "Swift", "Go", "Rust"], "actual option titles")
require(language.buttons.allSatisfy { language.answer(category: language.category, action: $0.id) == [[$0.label]] }, "button sends displayed answer")
require(pick.buttons.last?.label == "Zoë" && pick.buttons.last?.id == language.buttons.last?.id, "same category keeps separate labels")
print("3 notification label checks passed")

// Packaging is part of the notification contract: iOS won't load an
// extension registered under an unknown extension point, even if signed.
let plistURL = URL(fileURLWithPath: CommandLine.arguments[1])
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  .appendingPathComponent("BlinkNotificationContent/Info.plist")
let manifest = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as! [String: Any]
let ext = manifest["NSExtension"] as! [String: Any]
require(ext["NSExtensionPointIdentifier"] as? String == "com.apple.usernotifications.content-extension", "notification content extension point")
let attrs = ext["NSExtensionAttributes"] as! [String: Any]
require(attrs["UNNotificationExtensionCategory"] as? [String] == BellAskForm.QuickChoices.counts.map(BellAskForm.QuickChoices.category), "registered choice categories")
print("2 notification registration checks passed")
