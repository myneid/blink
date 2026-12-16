#!/bin/sh
# Exercise the production delivery block with the same implicitly unwrapped
# Objective-C properties, without requiring a device or a live SSH session.
set -eu
cd "$(dirname "$0")/../.."
{
cat <<'SWIFT'
import Foundation
final class View {
  var frames = [String]()
  func moshGraphics(_ frame: String) { frames.append(frame) }
}
final class Device { var view: View! }
final class Session {
  var device: Device!
  func queue(_ batch: String, _ thread: Thread) {
SWIFT
sed -n '/let sink = GraphicsSink { \[weak self\] batch in/,/^      }$/p' Blink/Commands/mosh/mosh.swift | sed '1d;$d'
cat <<'SWIFT'
  }
}
let worker = Thread {}
let session = Session()
let old = View(), current = View()
session.device = Device()
session.device.view = old
session.queue("detached", worker)
session.device.view = nil
DispatchQueue.main.async {
  session.device = nil
  session.queue("missing device", worker)
  DispatchQueue.main.async {
    session.device = Device()
    session.device.view = current
    session.queue("resumed", worker)
    let stale = Thread {}
    session.queue("cancelled", stale)
    stale.cancel()
    DispatchQueue.main.async {
      precondition(old.frames.isEmpty && current.frames == ["resumed"])
      print("PASS detached view, missing device, resumed delivery, cancelled reader")
      exit(0)
    }
  }
}
dispatchMain()
SWIFT
} | swift -
