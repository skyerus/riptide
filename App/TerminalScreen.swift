import RiptideCore
import SwiftUI
import UIKit

struct TerminalScreen: View {
    let presentation: TerminalPresentation
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmClose = false
    @State private var capturedOutput: CapturedTerminalOutput?
    @State private var showEmptyCaptureAlert = false

    private var controller: DeviceTerminalController {
        workspace.terminals.controller(
            for: presentation.workspaceID,
            deviceName: presentation.deviceName,
            defaultWorkspace: workspace.profile(presentation.workspaceID)?.workspace ?? "/srv/workspace"
        )
    }

    private var appearance: TerminalAppearanceScheme {
        colorScheme == .light ? .light : .dark
    }

    private var theme: TerminalThemeSpec {
        TerminalThemeSpec.theme(for: appearance)
    }

    private var terminalBackgroundColor: Color {
        Color(uiColor: UIColor(terminalHexColor: theme.background))
    }

    private var headerStatus: HeaderConnectionStatus {
        switch controller.connectionState {
        case .connected:
            return .connected
        case .idle, .connecting:
            return .connecting
        case .failed(let message):
            return .offline(message)
        }
    }

    private var fontSize: Double {
        workspace.terminals.fontSize
    }

    var body: some View {
        NavigationStack {
            ZStack {
                terminalBackgroundColor.ignoresSafeArea()
                mainContent
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        controller.dismissKeyboardToken += 1
                        dismiss()
                    }
                    .accessibilityIdentifier("terminal-done-button")
                }

                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Terminal")
                            .font(.subheadline.weight(.medium))
                            .tracking(-0.2)
                            .foregroundStyle(ChatTheme.ink)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            ConnectionStatusDot(status: headerStatus, size: 6)
                                .accessibilityHidden(true)
                            Text(controller.subtitleText)
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("terminal-header-title")
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if controller.isActiveRunning {
                        Button("Show keyboard", systemImage: "keyboard") {
                            controller.focusRequestToken += 1
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("terminal-keyboard-button")
                    }

                    Menu {
                        if controller.connectionState == .connected {
                            Button(
                                presentation.sourceChat != nil ? "Attach visible output" : "Copy visible output",
                                systemImage: presentation.sourceChat != nil ? "text.badge.plus" : "doc.on.doc"
                            ) {
                                controller.captureRequestToken += 1
                            }
                            .accessibilityIdentifier("terminal-capture-output")
                        }

                        Section("Text size") {
                            Button {
                                workspace.terminals.adjustFontSize(delta: -TerminalMenuLogic.fontSizeStep)
                            } label: {
                                Label(
                                    "A- \(formatPt(max(TerminalMenuLogic.minFontSize, fontSize - TerminalMenuLogic.fontSizeStep)))",
                                    systemImage: "textformat.size.smaller"
                                )
                            }
                            .disabled(fontSize <= TerminalMenuLogic.minFontSize)
                            .accessibilityIdentifier("terminal-font-decrease")

                            Button {
                                workspace.terminals.adjustFontSize(delta: TerminalMenuLogic.fontSizeStep)
                            } label: {
                                Label(
                                    "A+ \(formatPt(min(TerminalMenuLogic.maxFontSize, fontSize + TerminalMenuLogic.fontSizeStep)))",
                                    systemImage: "textformat.size.larger"
                                )
                            }
                            .disabled(fontSize >= TerminalMenuLogic.maxFontSize)
                            .accessibilityIdentifier("terminal-font-increase")
                        }

                        if !controller.sessions.isEmpty {
                            Section("Sessions") {
                                ForEach(controller.sessions) { session in
                                    Button {
                                        controller.selectSession(session.terminalId)
                                    } label: {
                                        if session.terminalId == controller.activeTerminalID {
                                            Label(sessionMenuLabel(session), systemImage: "checkmark")
                                        } else {
                                            Label(sessionMenuLabel(session), systemImage: "terminal")
                                        }
                                    }
                                    .accessibilityIdentifier("terminal-session-\(session.terminalId)")
                                }
                            }
                        }

                        if controller.connectionState == .connected {
                            Section {
                                Button("Open new terminal", systemImage: "plus") {
                                    controller.openNewSession()
                                }
                                .accessibilityIdentifier("terminal-new-session")

                                Button("Restart terminal", systemImage: "arrow.clockwise") {
                                    controller.restartActiveSession()
                                }
                                .accessibilityIdentifier("terminal-restart-session")
                            }

                            Divider()

                            Button("Close terminal", systemImage: "trash", role: .destructive) {
                                confirmClose = true
                            }
                            .accessibilityIdentifier("terminal-close-session")
                        } else {
                            Button("Reconnect", systemImage: "arrow.clockwise") {
                                controller.reconnect {
                                    workspace.makeTerminalTransport(for: presentation.workspaceID)
                                }
                            }
                            .accessibilityIdentifier("terminal-reconnect")
                        }
                    } label: {
                        Label("Terminal options", systemImage: "ellipsis.circle")
                    }
                    .accessibilityIdentifier("terminal-options-menu")
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .accessibilityIdentifier("device-terminal-screen")
        .task(id: presentation.id) {
            controller.ensureConnected(initialTerminalID: presentation.initialTerminalID) {
                workspace.makeTerminalTransport(for: presentation.workspaceID)
            }
        }
        .confirmationDialog(
            "Close terminal \"\(controller.activeDisplayLabel)\"?",
            isPresented: $confirmClose,
            titleVisibility: .visible
        ) {
            Button("Close terminal", role: .destructive) {
                let dismissedAll = controller.closeActiveSession()
                if dismissedAll {
                    controller.disconnect(resetState: true)
                    dismiss()
                }
            }
        } message: {
            Text("This stops the running process and clears its history.")
        }
        .alert("No terminal output", isPresented: $showEmptyCaptureAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("There is no visible output to copy.")
        }
        .sheet(item: $capturedOutput) { captured in
            TerminalCapturedOutputSheet(
                title: controller.activeDisplayLabel,
                text: captured.text,
                canAttachToChat: presentation.sourceChat != nil,
                onAttach: { selectedText in
                    guard let chatKey = presentation.sourceChat else { return }
                    let snippet = "```text\n\(selectedText)\n```"
                    let existing = workspace.drafts[chatKey]
                    workspace.drafts[chatKey] = existing.isEmpty ? snippet : "\(existing)\n\n\(snippet)"
                    capturedOutput = nil
                    dismiss()
                }
            )
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        switch controller.connectionState {
        case .idle, .connecting:
            VStack(spacing: 12) {
                ProgressView()
                Text("Connecting to \(presentation.deviceName)…")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message):
            ContentUnavailableView {
                Label("Terminal unavailable", systemImage: "terminal")
            } description: {
                Text(message)
            } actions: {
                Button("Reconnect") {
                    controller.reconnect {
                        workspace.makeTerminalTransport(for: presentation.workspaceID)
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("terminal-retry-button")
            }

        case .connected:
            if let error = controller.activeError, controller.activeStatus == .error {
                ContentUnavailableView {
                    Label("Terminal error", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Restart terminal") {
                        controller.restartActiveSession()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ZStack(alignment: .bottom) {
                    TerminalSurfaceRepresentable(
                        terminalKey: "\(presentation.workspaceID):\(controller.activeTerminalID)",
                        terminalID: controller.activeTerminalID,
                        controller: controller,
                        sharedGrid: controller.sharedGrid,
                        fontSize: fontSize,
                        theme: theme,
                        appearance: appearance,
                        readOnly: !controller.isActiveRunning,
                        autoFocus: controller.isActiveRunning,
                        focusRequestToken: controller.focusRequestToken,
                        captureRequestToken: controller.captureRequestToken,
                        resetInputToken: controller.resetInputToken,
                        dismissKeyboardToken: controller.dismissKeyboardToken,
                        accessoryJSON: controller.accessoryJSON,
                        onInput: { data in
                            controller.sendInput(data)
                        },
                        onPaste: { text in
                            controller.resetInputToken += 1
                            controller.pasteText(text)
                        },
                        onResize: { cols, rows in
                            controller.reportGrid(cols: cols, rows: rows)
                        },
                        onCapture: { text in
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else {
                                showEmptyCaptureAlert = true
                                return
                            }
                            controller.dismissKeyboardToken += 1
                            capturedOutput = CapturedTerminalOutput(text: trimmed)
                        },
                        onAccessoryAction: { key in
                            controller.handleAccessoryAction(key)
                        }
                    )
                    .padding(.horizontal, 8)
                    .accessibilityIdentifier("device-terminal-surface")

                    if controller.activeStatus == .exited {
                        HStack(spacing: 12) {
                            let code = controller.activeSummary?.exitCode ?? 0
                            Text("Session exited (\(code))")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(ChatTheme.ink)
                            Button("Restart") {
                                controller.restartActiveSession()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .accessibilityIdentifier("terminal-exited-restart")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(ChatTheme.border, lineWidth: 0.5)
                        }
                        .padding(.bottom, 18)
                    }
                }
            }
        }
    }

    private func sessionMenuLabel(_ session: TerminalSessionSummary) -> String {
        let detail = [session.statusLabel, session.cwdBasename]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return detail.isEmpty ? session.displayLabel : "\(session.displayLabel) (\(detail))"
    }

    private func formatPt(_ size: Double) -> String {
        String(format: "%.0f pt", size)
    }
}

private struct CapturedTerminalOutput: Identifiable {
    let id = UUID()
    let text: String
}

private struct TerminalCapturedOutputSheet: View {
    let title: String
    let text: String
    let canAttachToChat: Bool
    let onAttach: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(ChatTheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(ChatTheme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        UIPasteboard.general.string = text
                        copied = true
                    }
                    .accessibilityIdentifier("terminal-captured-copy")

                    if canAttachToChat {
                        Button("Attach") {
                            onAttach(text)
                        }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("terminal-captured-attach")
                    }
                }
            }
        }
    }
}

private extension UIColor {
    convenience init(terminalHexColor hexString: String) {
        let sanitized = hexString.replacingOccurrences(of: "#", with: "")
        let value = Int(sanitized.prefix(6), radix: 16) ?? 0
        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}
