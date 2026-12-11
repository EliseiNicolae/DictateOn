import AppKit
import Foundation

assert(
    Bundle.main.bundleIdentifier == "com.FluidApp.ASRBaselineHost",
    "FluidASRBaselineHost must run as com.FluidApp.ASRBaselineHost"
)

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.run()
