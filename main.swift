// Bootstrap — lives in main.swift so top-level expressions are allowed
// (single-expression files other than main.swift are rejected in multi-file builds).
import AppKit
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // no dock icon
app.run()