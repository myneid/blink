#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
{
echo 'import Foundation'
sed -n '/^private struct GraphicsRoute:/,$p' Blink/Commands/mosh/mosh.swift
cat <<'SWIFT'
func check() throws {
  func route(_ token: String) throws -> Data {
    try JSONEncoder().encode(GraphicsRoute(alias: "home", host: "test.invalid", user: "test",
                                         port: "2222", identity: "key-id", token: token))
  }
  let token = String(repeating: "a1", count: 16)
  let data = try route(token)
  let saved = try NSKeyedArchiver.archivedData(withRootObject: data, requiringSecureCoding: true)
  let restored = try NSKeyedUnarchiver.unarchivedObject(ofClass: NSData.self, from: saved)
  let r = GraphicsRoute.decode(restored as Data?)
  precondition(r?.host == "test.invalid" && r?.alias == "home" && r?.user == "test")
  precondition(r?.port == "2222" && r?.identity == "key-id" && r?.token == token)
  precondition(GraphicsRoute.decode(nil) == nil && GraphicsRoute.decode(Data()) == nil)
  for bad in ["", token + "0", String(token.dropLast()) + ";", String(token.dropLast()) + "\n"] {
    let invalid = try route(bad)
    precondition(GraphicsRoute.decode(invalid) == nil)
  }
  var retry = GraphicsRetry()
  precondition((0..<7).map { _ in retry.next(after: 0) } == [2,4,8,16,30,30,30])
  precondition(retry.next(after: 60) == 2)
  print("PASS route archive, missing/invalid data, token validation, backoff and reset")
}
try check()
SWIFT
} | swift -
