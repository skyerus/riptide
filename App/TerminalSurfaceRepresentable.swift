import RiptideCore
import RiptideTerminal
import SwiftUI
import UIKit

struct TerminalSurfaceRepresentable: UIViewRepresentable {
    let terminalKey: String
    let terminalID: String
    let controller: DeviceTerminalController
    let sharedGrid: [Int]
    let fontSize: Double
    let theme: TerminalThemeSpec
    let appearance: TerminalAppearanceScheme
    let readOnly: Bool
    let autoFocus: Bool
    let focusRequestToken: Int
    let captureRequestToken: Int
    let resetInputToken: Int
    let dismissKeyboardToken: Int
    let accessoryJSON: String
    let onInput: (String) -> Void
    let onPaste: (String) -> Void
    let onResize: (Int, Int) -> Void
    let onCapture: (String) -> Void
    let onAccessoryAction: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> TerminalSurfaceView {
        let view = TerminalSurfaceView()
        let coordinator = context.coordinator
        view.onInput = { [weak coordinator] data in
            coordinator?.parent.onInput(data)
        }
        view.onPaste = { [weak coordinator] text in
            coordinator?.parent.onPaste(text)
        }
        view.onResize = { [weak coordinator] cols, rows in
            coordinator?.parent.onResize(cols, rows)
        }
        view.onCapture = { [weak coordinator] text in
            coordinator?.parent.onCapture(text)
        }
        view.onAccessoryAction = { [weak coordinator] key in
            coordinator?.parent.onAccessoryAction(key)
        }
        applyProps(to: view, coordinator: coordinator)
        return view
    }

    func updateUIView(_ view: TerminalSurfaceView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        applyProps(to: view, coordinator: coordinator)
    }

    static func dismantleUIView(_ view: TerminalSurfaceView, coordinator: Coordinator) {
        coordinator.parent.controller.detachSurface()
    }

    private func applyProps(to view: TerminalSurfaceView, coordinator: Coordinator) {
        let terminalChanged = view.terminalKey != terminalKey || coordinator.attachedTerminalID != terminalID
        if view.terminalKey != terminalKey {
            view.terminalKey = terminalKey
        }
        if view.fontSize != CGFloat(fontSize) {
            view.fontSize = CGFloat(fontSize)
        }
        if view.fontFamily != "ui-monospace" {
            view.fontFamily = "ui-monospace"
        }
        if view.appearanceScheme != appearance.rawValue {
            view.appearanceScheme = appearance.rawValue
        }
        if coordinator.lastTheme != theme {
            coordinator.lastTheme = theme
            let config = theme.ghosttyThemeConfig()
            if view.themeConfig != config {
                view.themeConfig = config
            }
        }
        if view.backgroundColorHex != theme.background {
            view.backgroundColorHex = theme.background
        }
        if view.readOnly != readOnly {
            view.readOnly = readOnly
        }
        if view.autoFocus != autoFocus {
            view.autoFocus = autoFocus
        }
        if view.sharedGrid != sharedGrid {
            view.sharedGrid = sharedGrid
        }
        if view.accessoryJson != accessoryJSON {
            view.accessoryJson = accessoryJSON
        }

        if terminalChanged {
            coordinator.attachedTerminalID = terminalID
            controller.attachSurface(terminalID: terminalID) { [weak view] data, reset in
                view?.writeOutput(data, reset: reset)
            }
        }

        if coordinator.lastFocusRequestToken != focusRequestToken {
            coordinator.lastFocusRequestToken = focusRequestToken
            if focusRequestToken > 0 {
                view.focusRequest = Double(focusRequestToken)
            }
        }
        if coordinator.lastCaptureRequestToken != captureRequestToken {
            coordinator.lastCaptureRequestToken = captureRequestToken
            if captureRequestToken > 0 {
                view.captureRequest = Double(captureRequestToken)
            }
        }
        if coordinator.lastResetInputToken != resetInputToken {
            coordinator.lastResetInputToken = resetInputToken
            if resetInputToken > 0 {
                view.resetInputField()
            }
        }
        if coordinator.lastDismissKeyboardToken != dismissKeyboardToken {
            coordinator.lastDismissKeyboardToken = dismissKeyboardToken
            if dismissKeyboardToken > 0 {
                view.dismissKeyboard()
            }
        }
    }

    @MainActor
    final class Coordinator {
        var parent: TerminalSurfaceRepresentable
        var attachedTerminalID: String?
        var lastTheme: TerminalThemeSpec?
        var lastFocusRequestToken = 0
        var lastCaptureRequestToken = 0
        var lastResetInputToken = 0
        var lastDismissKeyboardToken = 0

        init(parent: TerminalSurfaceRepresentable) {
            self.parent = parent
        }
    }
}
