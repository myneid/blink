import Combine
import CryptoKit
import Foundation

final class FixtureProtocol: URLProtocol {
  static let lock = NSLock()
  static var paths: [String] = []
  static var enrollmentStatus = 200
  static var enrollmentToken: String?
  static var failBind = false
  static var failVerdict = false
  static var verdictResult = "approve"
  static var verdictStatus = "accepted"
  static var failedBindingID: String?
  static var state: [String: Any]?
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.lock.lock()
    let path = request.url!.path
    Self.paths.append(request.httpMethod! + " " + path)
    var status = 200
    var body: [String: Any] = [:]
    if path == "/devices" {
      status = Self.enrollmentStatus
      let data = request.httpBody ?? request.httpBodyStream.map { stream -> Data in
        stream.open(); defer { stream.close() }
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(contentsOf: buffer.prefix(count)) }
        return data
      } ?? Data()
      Self.enrollmentToken = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["paid_token"] as? String
      body = ["device_id": "00000000-0000-0000-0000-000000000001", "mint_key": "fixture-mint"] }
    if path.hasSuffix("/bindings/self") && (Self.failBind || Self.failedBindingID.map { path.contains($0) } == true) { status = 503 }
    if path.hasSuffix("/asks") { body = ["pending": ["active"]] }
    if path.hasSuffix("/verdict") {
      if Self.failVerdict { status = 503 }
      else { body = ["status": Self.verdictStatus, "verdict": Self.verdictResult] }
    }
    if path == "/state" { body = ["states": Self.state.map { [$0] } ?? [], "errors": []] }
    Self.lock.unlock()
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

var checks = 0
func require(_ condition: @autoclosure () -> Bool, _ label: String) { precondition(condition(), label); checks += 1 }
func hexData(_ hex: String) -> Data {
  let c = Array(hex)
  return Data(stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...$0+1]), radix: 16)! })
}
@MainActor final class FixturePurchaseProof: BellPurchaseProofProvider {
  var value = "dev:test"
  var calls = 0
  func enrollmentProof() async throws -> String { calls += 1; return value }
}

@main struct Tests {
  @MainActor static func main() async throws {
    func profile(_ value: String) throws -> Data {
      let xml = try PropertyListSerialization.data(fromPropertyList: ["Entitlements": ["aps-environment": value]],
                                                     format: .xml, options: 0)
      return Data([0x30, 0x80, 0xff]) + xml + Data([0xff, 0x00])
    }
    let development = try profile("development")
    let distribution = try profile("production")
    require(BellPushEnvironment.resolve(profile: development, fallback: "production") == "sandbox", "development signing wins without DEBUG")
    require(BellPushEnvironment.resolve(profile: distribution, fallback: "sandbox") == "production", "production signing wins over stale override")
    require(BellPushEnvironment.resolve(profile: nil, fallback: "production") == "production", "store build without profile")
    require(BellPushEnvironment.resolve(profile: Data("<plist".utf8), fallback: "sandbox") == "sandbox", "truncated profile")
    if let path = ProcessInfo.processInfo.environment["BELL_TEST_PROFILE"] {
      let real = try Data(contentsOf: URL(fileURLWithPath: path))
      require(BellPushEnvironment.resolve(profile: real, fallback: "production") == "sandbox", "local development provisioning profile")
    }
    require(LiveBellRelay.Configuration(baseURL: URL(string: "https://fixture.invalid")!, topic: "test", environment: "sandbox").isValid, "valid configuration")
    require(!LiveBellRelay.Configuration(baseURL: URL(string: "https://fixture.invalid/unsafe")!, topic: "test", environment: "sandbox").isValid, "reject path-bearing configuration")
    require(!LiveBellRelay.Configuration(baseURL: URL(string: "https://fixture.invalid")!, topic: "test", environment: "typo").isValid, "reject invalid APNs environment")
    let proofProvider = FixturePurchaseProof()
    let vectors = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [String: Any]
    let proof = (vectors["key_proofs"] as! [[String: Any]])[0]
    let proofBell = Bell(id: BellWireEnvelope.uuid(proof["bell_id_hex"] as! String)!, name: "vector", token: "", bellKey: hexData(proof["bell_key_seed_hex"] as! String).base64EncodedString(), contentSecret: nil)
    let auth = try LiveBellRelay.authorization(bell: proofBell, method: proof["method"] as! String,
      path: proof["request_uri"] as! String, body: Data((proof["body"] as! String).utf8),
      timestamp: proof["ts"] as! Int64, nonce: hexData(proof["nonce_hex"] as! String))
    let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: proof["verifier"] as! String)!)
    let signatureText = auth.components(separatedBy: ", sig=").last!
    let signedData = Data((proof["proof_string"] as! String).utf8)
    require(publicKey.isValidSignature(Data(base64Encoded: signatureText)!, for: signedData), "Swift signature verifies over Go proof bytes")
    require(publicKey.isValidSignature(hexData(proof["sig_hex"] as! String), for: signedData), "Go signature verifies with CryptoKit")
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bell-transport-" + UUID().uuidString)
    let url = directory.appendingPathComponent("journal.json")
    let config = LiveBellRelay.Configuration(baseURL: URL(string: "https://fixture.invalid")!, topic: "test.blink", environment: "sandbox")
    let sessionConfig = URLSessionConfiguration.ephemeral; sessionConfig.protocolClasses = [FixtureProtocol.self]
    let session = URLSession(configuration: sessionConfig)
    let owner = UUID()
    let relay = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: url, session: session)
    let bell = try relay.createBell(name: "build", ownerID: owner)
    require(try! relay.createBell(name: "retry", ownerID: owner) == bell, "owner creation is stable")
    _ = try relay.bind(bell.id, bellKey: bell.bellKey, apnsToken: Data([1]), level: .loud)
    var observed: [BellOperationStatus] = []
    let observation = relay.operationStatus(for: bell.id).sink { observed.append($0) }
    require(observed.last == .pending, "binding exposes local pending, not success")
    FixtureProtocol.failBind = true
    do { try await relay.synchronize(apnsToken: Data([1])); preconditionFailure("failed bind accepted") }
    catch LiveBellRelay.Failure.response(503) {}
    require(observed.last == .retrying(LiveBellRelay.Failure.response(503).localizedDescription), "failed bind publishes useful retry reason")
    withExtendedLifetime(observation) {}
    let restored = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: url, session: session)
    require(try! restored.createBell(name: "restart", ownerID: owner) == bell, "lost reply/restart preserves identity and secrets")
    FixtureProtocol.failBind = false
    try await restored.synchronize(apnsToken: Data([2]))
    var restoredStatus: BellOperationStatus?
    let restoredObservation = restored.operationStatus(for: bell.id).sink { restoredStatus = $0 }
    require(restoredStatus == .confirmed, "only acknowledged bind is confirmed after restart")
    withExtendedLifetime(restoredObservation) {}
    let createCount = FixtureProtocol.paths.filter { $0 == "POST /bells" }.count
    require(createCount == 2, "retry same create after ambiguous completion")
    FixtureProtocol.paths = []
    try await restored.synchronize(apnsToken: Data([3]))
    require(!FixtureProtocol.paths.contains(where: { $0.hasSuffix("/bindings/self") }), "token rotation does not rebind")
    require(FixtureProtocol.paths.contains(where: { $0.contains("/endpoint") }), "token rotation updates endpoint")
    let messageID = Data(repeating: 5, count: 16)
    let timestamp: Int64 = 1790000000
    var aad = Data("blinkbell/v1".utf8); var id = bell.id.uuid
    withUnsafeBytes(of: &id) { aad.append(contentsOf: $0) }; aad.append(messageID)
    var ts = timestamp.bigEndian; withUnsafeBytes(of: &ts) { aad.append(contentsOf: $0) }
    let ciphertext = try ChaChaPoly.seal(Data("{\"title\":\"done\"}".utf8), using: SymmetricKey(data: Data(base64Encoded: bell.contentSecret!)!), authenticating: aad).combined
    FixtureProtocol.state = ["bell_id": LiveBellRelay.wireID(bell.id), "seq": 9, "state": "ok", "progress": 100,
                            "enc": true, "ct": LiveBellRelay.url64(ciphertext), "id": LiveBellRelay.url64(messageID), "ts": timestamp]
    let states = try await restored.fetchState(since: [:])
    require(states.count == 1 && states[0].1.title == "done" && states[0].1.stateVersion == 9, "encrypted snapshot decoded with version")
    try restored.unbind(bell.id, bellKey: bell.bellKey)
    try await restored.synchronize(apnsToken: Data([3]))
    require(FixtureProtocol.paths.contains(where: { $0.contains("DELETE /bells/") && $0.contains("/bindings/device:") }), "durable unbind")
    try restored.deleteBell(bell.id, bellKey: bell.bellKey)
    let retired = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: url, session: session)
    FixtureProtocol.paths = []
    try await retired.synchronize(apnsToken: Data([3]))
    require(FixtureProtocol.paths.contains(where: { $0.hasPrefix("DELETE /bells/") && !$0.contains("/bindings/") }), "offline revocation survives restart")
    require(!FixtureProtocol.paths.contains("POST /bells"), "retirement never recreates")
    let isolated = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: directory.appendingPathComponent("isolation.json"), session: session)
    let bad = try isolated.createBell(name: "unavailable", ownerID: UUID())
    let good = try isolated.createBell(name: "independent", ownerID: UUID())
    _ = try isolated.bind(bad.id, bellKey: bad.bellKey, apnsToken: Data([1]), level: .loud)
    _ = try isolated.bind(good.id, bellKey: good.bellKey, apnsToken: Data([1]), level: .loud)
    FixtureProtocol.failedBindingID = LiveBellRelay.wireID(bad.id)
    FixtureProtocol.paths = []
    do { try await isolated.synchronize(apnsToken: Data([1])); preconditionFailure("failed operation accepted") }
    catch LiveBellRelay.Failure.response(503) {}
    require(FixtureProtocol.paths.contains("PUT /bells/" + LiveBellRelay.wireID(good.id) + "/bindings/self"), "failed Bell does not starve independent Bell")
    require(isolated.hasPendingOperations, "failed operation remains pending")
    FixtureProtocol.failedBindingID = nil
    try await isolated.synchronize(apnsToken: Data([1]))
    require(!isolated.hasPendingOperations, "pending operation recovers")
    let askID = LiveBellRelay.url64(Data(repeating: 8, count: 16))
    FixtureProtocol.failVerdict = true
    do { _ = try await isolated.submitVerdict(bellID: good.id, askID: askID, verdict: "approve"); preconditionFailure("failed verdict accepted") }
    catch LiveBellRelay.Failure.response(503) {}
    let restarted = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: directory.appendingPathComponent("isolation.json"), session: session)
    require(restarted.hasPendingOperations, "Ask submission survives restart")
    FixtureProtocol.failVerdict = false
    FixtureProtocol.verdictResult = "deny"
    let outcome = try await restarted.submitVerdict(bellID: good.id, askID: askID, verdict: "deny")
    require(outcome == "resolved_elsewhere", "original saved choice not overwritten and competing result is truthful")
    require(!restarted.hasPendingOperations, "resolved Ask is not retried")
    let pending = try await restarted.pendingForms(good.id)
    require(pending == ["active"], "pending form list")
    let formID = LiveBellRelay.url64(Data(repeating: 11, count: 16))
    let answer = try BellAskForm.seal([["A"]], secret: good.contentSecret!, bellID: good.id, askID: formID)
    FixtureProtocol.verdictResult = answer
    let sent = try await restarted.submitVerdict(bellID: good.id, askID: formID, verdict: answer)
    require(sent == "accepted", "encrypted answer submitted")
    FixtureProtocol.verdictStatus = "expired"
    let expired = try await restarted.submitVerdict(bellID: good.id, askID: LiveBellRelay.url64(Data(repeating: 9,count:16)), verdict: "approve")
    require(expired == "expired", "expired Ask remains expired")
    // Distinguish a missing local input from a server rejection and from APNs registration.
    do { _ = try LiveBellRelay.requireEnrollmentToken(" \n"); preconditionFailure("blank enrollment accepted") }
    catch LiveBellRelay.Failure.missingEnrollment {}
    require(try! LiveBellRelay.requireEnrollmentToken(" dev:carlos ") == "dev:carlos", "trim enrollment input")
    let diagnostic = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: directory.appendingPathComponent("diagnostic.json"), session: session)
    let diagnosticBell = try diagnostic.createBell(name: "diagnostic", ownerID: UUID())
    _ = try diagnostic.bind(diagnosticBell.id, bellKey: diagnosticBell.bellKey, apnsToken: nil, level: .loud)
    FixtureProtocol.enrollmentStatus = 401
    do { try await diagnostic.synchronize(apnsToken: nil); preconditionFailure("rejected enrollment accepted") }
    catch LiveBellRelay.Failure.enrollmentRejected(401) {}
    require(FixtureProtocol.enrollmentToken == "dev:test", "explicit test token reaches enrollment HTTP body")
    FixtureProtocol.enrollmentStatus = 200
    FixtureProtocol.paths = []
    do { try await diagnostic.synchronize(apnsToken: nil); preconditionFailure("binding without APNs accepted") }
    catch LiveBellRelay.Failure.missingAPNsToken {}
    require(diagnostic.hasPendingOperations && !FixtureProtocol.paths.contains(where: { $0.hasSuffix("/bindings/self") }), "missing APNs preserves pending binding without sending it")
    FixtureProtocol.paths = []
    do { try await diagnostic.synchronize(apnsToken: Data()); preconditionFailure("empty APNs accepted") }
    catch LiveBellRelay.Failure.missingAPNsToken {}
    require(!FixtureProtocol.paths.contains(where: { $0.hasSuffix("/endpoint") }), "empty APNs is not registered")
    try await diagnostic.synchronize(apnsToken: Data([4]))
    require(!diagnostic.hasPendingOperations && !FixtureProtocol.paths.contains("POST /devices"), "APNs arrival completes binding without reenrollment")
    let lazyProof = FixturePurchaseProof()
    lazyProof.value = ""
    let lazy = try LiveBellRelay(configuration: config, proofProvider: lazyProof, journalURL: directory.appendingPathComponent("lazy.json"), session: session)
    let lazyBell = try lazy.createBell(name: "late purchase", ownerID: nil)
    _ = try lazy.bind(lazyBell.id, bellKey: lazyBell.bellKey, apnsToken: nil, level: .loud)
    require(lazyProof.calls == 0, "startup does not snapshot purchase")
    do { try await lazy.synchronize(apnsToken: Data([1])); preconditionFailure("empty purchase accepted") } catch LiveBellRelay.Failure.missingEnrollment {}
    lazyProof.value = "dev:late"
    try await lazy.synchronize(apnsToken: Data([1]))
    require(lazyProof.calls == 2 && !lazy.hasPendingOperations, "late purchase is requested again and recovers")
    let compacted = try JSONDecoder().decode(LiveBellRelay.Journal.self, from: Data(contentsOf: LiveBellRelay.scopedURL(url, origin: config.baseURL.absoluteString)))
    require(compacted.records.isEmpty, "acknowledged retirement compacted")
    let scheduledProof = FixturePurchaseProof()
    let scheduled = try LiveBellRelay(configuration: config, proofProvider: scheduledProof, journalURL: directory.appendingPathComponent("scheduler.json"), session: session)
    let scheduledBell = try scheduled.createBell(name: "foreground", ownerID: nil)
    _ = try scheduled.bind(scheduledBell.id, bellKey: scheduledBell.bellKey, apnsToken: nil, level: .loud)
    scheduled.updateEndpoint(Data([7]))
    require(scheduledProof.calls == 0 && scheduled.hasPendingOperations, "inactive Relay retains work without starting requests")
    FixtureProtocol.paths = []
    scheduled.setActive(true)
    let deadline = Date().addingTimeInterval(3)
    while scheduled.hasPendingOperations && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
    require(!scheduled.hasPendingOperations, "activation drains queue without Tower refresh")
    scheduled.setActive(false)
    require(!FixtureProtocol.paths.contains("POST /state"), "scheduler does not require state refresh")
    // Simulate a pre-upgrade installation registered against another relay.
    let legacy = directory.appendingPathComponent("RelayOperations.json")
    let prior = try Data(contentsOf: LiveBellRelay.scopedURL(url, origin: config.baseURL.absoluteString))
    try prior.write(to: legacy)
    let other = LiveBellRelay.Configuration(baseURL: URL(string: "https://other.invalid")!, topic: config.topic, environment: config.environment)
    let secondURL = LiveBellRelay.scopedURL(legacy, origin: other.baseURL.absoluteString)
    let second = try LiveBellRelay(configuration: other, proofProvider: proofProvider, journalURL: legacy, session: session)
    let otherBell = try second.createBell(name: "new", ownerID: owner)
    let otherJournal = try JSONDecoder().decode(LiveBellRelay.Journal.self, from: Data(contentsOf: secondURL))
    require(otherJournal.mintKey == nil && otherJournal.deviceID == nil, "no enrollment credential reuse")
    require(otherJournal.endpointKey != compacted.endpointKey && otherJournal.records.count == 1, "separate endpoint and operations")
    let back = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: legacy, session: session)
    require(try! back.pairingScope() == relay.pairingScope(), "original relay remains available")
    let again = try LiveBellRelay(configuration: other, proofProvider: proofProvider, journalURL: legacy, session: session)
    require(try! again.createBell(name: "retry", ownerID: owner) == otherBell, "new relay survives restart")
    require(try! Data(contentsOf: legacy) == prior, "old journal unchanged")
    let wrong = directory.appendingPathComponent("wrong.json")
    try prior.write(to: LiveBellRelay.scopedURL(wrong, origin: other.baseURL.absoluteString))
    do { _ = try LiveBellRelay(configuration: other, proofProvider: proofProvider, journalURL: wrong, session: session)
      preconditionFailure("wrong origin accepted")
    } catch LiveBellRelay.Failure.configuration {}
    let invitation = BellPairing()
    let pairing = try BellPairing(scanning: invitation.code)
    let scope = try relay.pairingScope()
    require(pairing.serviceName == invitation.serviceName, "scan selects advertised service")
    require(!invitation.code.contains(bell.bellKey) && !invitation.code.contains(bell.token), "no permanent secrets in QR")
    require((try? BellPairing(scanning: "unrelated")) == nil, "reject unrelated QR")
    let request = pairing.request(scope: scope)
    require(request.count == 64, "fixed-size request")
    require((try? BellPairing().seal(bell, request: request, scope: scope)) == nil, "different QR cannot authenticate")
    require((try? invitation.seal(bell, request: request, scope: scope + "x")) == nil, "mismatched relay")
    var forged = request
    forged[1] ^= 1
    require((try? invitation.seal(bell, request: forged, scope: scope)) == nil, "reject substituted key")
    let encrypted = try invitation.seal(bell, request: request, scope: scope)
    require(encrypted.count <= 2048 && encrypted.range(of: Data(bell.bellKey.utf8)) == nil, "bounded ciphertext")
    let incoming = try pairing.open(encrypted, scope: scope)
    require(incoming == bell, "paired Bell preserves sender and encryption")
    let otherReceiver = try BellPairing(scanning: invitation.code)
    require((try? otherReceiver.open(encrypted, scope: scope)) == nil, "QR alone cannot decrypt recorded transfer")
    require((try? pairing.open(encrypted, scope: scope + "x")) == nil, "wrong environment")
    require((try? pairing.open(encrypted.dropLast(4), scope: scope)) == nil, "truncated reply")
    let phoneURL = directory.appendingPathComponent("paired.json")
    let phone = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: phoneURL, session: session)
    FixtureProtocol.paths = []
    try phone.acceptPairing(incoming, ownerID: UUID())
    do { try phone.acceptPairing(incoming, ownerID: UUID()); preconditionFailure("duplicate pairing") }
    catch BellPairing.Problem.duplicate {}
    _ = try phone.bind(bell.id, bellKey: bell.bellKey, apnsToken: Data([7]), level: .loud)
    try await phone.synchronize(apnsToken: Data([7]))
    require(!phone.canShare(bell), "joined terminal cannot reshare")
    require(!FixtureProtocol.paths.contains("POST /bells"), "joining never creates a second Bell")
    require(FixtureProtocol.paths.contains("PUT /bells/" + LiveBellRelay.wireID(bell.id) + "/bindings/self"), "join binds original Bell")
    let joinedTab = phone.savedBells.first!.ownerID!
    FixtureProtocol.paths = []
    try phone.assign(nil, to: joinedTab)
    require(phone.savedBells.first?.level == .loud && !phone.hasPendingOperations, "closing joined tab keeps loud binding")
    try phone.rename(incoming.id, to: "My shared bell")
    try phone.setDefault(incoming.id)
    let replacement = UUID()
    try phone.assign(incoming.id, to: replacement)
    require(FixtureProtocol.paths.isEmpty, "moving and renaming never touch the relay")
    let libraryURL = directory.appendingPathComponent("library.json")
    let library = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: libraryURL, session: session)
    let originalTab = UUID()
    let first = try library.createBell(name: "One", ownerID: originalTab)
    _ = try library.bind(first.id, bellKey: first.bellKey, apnsToken: Data([7]), level: .silent)
    try await library.synchronize(apnsToken: Data([7]))
    FixtureProtocol.paths = []
    // Original journals predate both optional display properties.
    let oldURL = LiveBellRelay.scopedURL(libraryURL, origin: config.baseURL.absoluteString)
    let oldData = try Data(contentsOf: oldURL)
    let original = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: libraryURL, session: session)
    require(original.savedBells.first?.ownerID == originalTab && original.savedBells.first?.label == "One", "legacy owner and name resolved")
    require(original.savedBells.first?.isDefault == nil && original.savedBells.first?.bell == first, "legacy defaults and keys preserved")
    require((try! Data(contentsOf: oldURL)) == oldData, "opening an existing library never rewrites credentials")
    try original.assign(nil, to: originalTab)
    let reopened = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: libraryURL, session: session)
    require(reopened.savedBells.first?.bell == first && reopened.savedBells.first?.ownerID == nil, "closed owner survives restart with original keys")
    require(!reopened.hasPendingOperations && reopened.savedBells.first?.level == .silent, "owner close preserves silent subscription")
    require(reopened.canShare(first) && FixtureProtocol.paths.isEmpty, "owner close never deletes bell")
    try reopened.assign(first.id, to: replacement)
    let next = try reopened.createBell(name: "Two", ownerID: replacement, replacing: true)
    require(reopened.savedBells.count == 2 && reopened.savedBells.first?.ownerID == nil, "creating another bell keeps first")
    try reopened.setDefault(first.id)
    try reopened.setDefault(next.id)
    require(reopened.savedBells.filter { $0.isDefault == true }.map { $0.bell.id } == [next.id], "only one default")
    try reopened.assign(first.id, to: replacement)
    require(reopened.savedBells.filter { $0.ownerID == replacement }.map { $0.bell.id } == [first.id], "one primary bell per tab")
    do { try reopened.assign(UUID(), to: replacement); preconditionFailure("unknown assignment") }
    catch LiveBellRelay.Failure.missingRecord {}
    require(reopened.savedBells.first?.ownerID == replacement, "failed assignment leaves previous tab intact")
    let pairedRestart = try LiveBellRelay(configuration: config, proofProvider: proofProvider, journalURL: phoneURL, session: session)
    let saved = pairedRestart.savedBells.first!
    require(saved.bell == incoming && saved.joined == true && saved.ownerID == replacement, "joined credentials and role survive restart")
    require(saved.label == "My shared bell" && saved.isDefault == true, "default and local label persist")
    try pairedRestart.deleteBell(bell.id, bellKey: bell.bellKey)
    FixtureProtocol.paths = []
    try await pairedRestart.synchronize(apnsToken: Data([7]))
    let deletes = FixtureProtocol.paths.filter { $0.hasPrefix("DELETE ") }
    require(deletes.count == 1 && deletes[0].hasPrefix("DELETE /bells/" + LiveBellRelay.wireID(bell.id) + "/bindings/device:"), "explicitly leaving only removes its device after restart")
    print("\(checks) transport/configuration/recovery/Ask/pairing checks passed")
  }
}
