// Bootstrap — lives in main.swift so top-level expressions are allowed
// (single-expression files other than main.swift are rejected in multi-file builds).
import AppKit
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // no dock icon

// Minimal Edit menu. Without any menu bar, Cmd-C key equivalents never reach
// the first responder chain (this is why right-click Copy worked but ⌘C didn't
// — the right-click menu calls the responder action directly). An Edit menu
// with standard actions gives ⌘C/⌘V/⌘A the canonical first-responder route.
// NOTE: the Edit submenu is nested under the APP menu (the second bar item —
// same trick Finder's Edit menu sits under "Edit" only because Finder's main
// menu also carries an app menu first). top-level items beyond the app menu
// did NOT render in accessory apps, but key equivalents registered under the
// app menu still route through the responder chain.
let mainMenu = NSMenu()
let appItem = NSMenuItem()
appItem.title = NSRunningApplication.current.localizedName ?? "NotchHermes"
let appMenu = NSMenu(title: NSRunningApplication.current.localizedName ?? "NotchHermes")
let editTitle = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
for (title, sel, key) in [("Cut", NSSelectorFromString("cut:"), "x"),
                          ("Copy", NSSelectorFromString("copy:"), "c"),
                          ("Paste", NSSelectorFromString("paste:"), "v"),
                          ("Select All", NSSelectorFromString("selectAll:"), "a")] {
    let mi = NSMenuItem(title: title, action: sel, keyEquivalent: key)
    appMenu.addItem(mi)
}
editTitle.submenu = appMenu
appItem.submenu = appMenu
mainMenu.addItem(appItem)
app.mainMenu = mainMenu

app.run()