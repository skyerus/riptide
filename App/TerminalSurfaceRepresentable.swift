import RiptideCore
import RiptideTerminal
import SwiftUI
import UIKit

struct TerminalSurfaceRepresentable: UIViewRepresentable {
    let terminalKey: String
    let buffer: DeviceTerminalController.StreamBuffer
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

    private func applyProps(to view: TerminalSurfaceView, coordinator: Coordinator) {
        if view.terminalKey != terminalKey {
            view.terminalKey = terminalKey
            coordinator.lastResetGeneration = -1
            coordinator.deliveredSequence = 0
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
        let config = theme.ghosttyThemeConfig()
        if view.themeConfig != config {
            view.themeConfig = config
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

        if coordinator.lastResetGeneration != buffer.resetGeneration {
            coordinator.lastResetGeneration = buffer.resetGeneration
            coordinator.deliveredSequence = buffer.endSequence
            let snapshotText = buffer.slice(after: 0)
            view.writeOutput(snapshotText, reset: true)
        } else if buffer.endSequence > coordinator.deliveredSequence {
            let delta = buffer.slice(after: coordinator.deliveredSequence)
            coordinator.deliveredSequence = buffer.endSequence
            if !delta.isEmpty {
                view.writeOutput(delta, reset: false)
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
        var lastResetGeneration = -1
        var deliveredSequence = 0
        var lastFocusRequestToken = 0
        var lastCaptureRequestToken = 0
        var lastResetInputToken = 0
        var lastDismissKeyboardToken = 0

        init(parent: TerminalSurfaceRepresentable) {
            self.parent = parent
        }
    }
}
