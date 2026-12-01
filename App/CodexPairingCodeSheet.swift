import RiptideCore
import SwiftUI
import VisionKit

enum CodexPairingCodeInput: String, Identifiable {
    case scan, enter

    var id: Self { self }

    @MainActor
    static var supportsCamera: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        DataScannerViewController.isSupported
        #endif
    }
}

struct CodexPairingCodeSheet: View {
    let onImport: (CodexPairingCode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input: CodexPairingCodeInput
    @State private var codeText = ""
    @State private var invalidCode = false
    @State private var cameraUnavailable = false

    init(input: CodexPairingCodeInput, onImport: @escaping (CodexPairingCode) -> Void) {
        _input = State(initialValue: input)
        self.onImport = onImport
    }

    var body: some View {
        NavigationStack {
            Group {
                switch input {
                case .scan:
                    scanner
                case .enter:
                    form
                }
            }
            .navigationTitle(input == .scan ? "Scan pairing code" : "Enter pairing code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if input == .enter {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use code") { _ = importCode(codeText) }
                            .disabled(codeText.isEmpty)
                            .accessibilityIdentifier("pair-code-submit")
                    }
                }
            }
        }
    }

    private var scanner: some View {
        VStack(spacing: 0) {
            if cameraUnavailable || !DataScannerViewController.isAvailable {
                ContentUnavailableView("Camera unavailable", systemImage: "camera")
            } else {
                PairingQRScanner(read: importCode) { cameraUnavailable = true }
            }
            VStack(alignment: .leading, spacing: 12) {
                if invalidCode {
                    Text("This code is not a valid Riptide Codex pairing code.")
                        .foregroundStyle(ChatTheme.warning)
                } else if !cameraUnavailable && DataScannerViewController.isAvailable {
                    Text("Point the camera at the Riptide pairing code on your Mac.")
                        .foregroundStyle(.secondary)
                }
                Button("Enter pairing code", systemImage: "keyboard") {
                    invalidCode = false
                    input = .enter
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    private var form: some View {
        Form {
            Section {
                SecureField("Pairing code", text: $codeText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .privacySensitive()
                    .accessibilityIdentifier("pair-code-text")
            } footer: {
                Text("Paste the pairing code from the Riptide setup window on your Mac.")
            }
            if invalidCode {
                Text("This code is not a valid Riptide Codex pairing code.")
                    .foregroundStyle(ChatTheme.warning)
                    .accessibilityIdentifier("pair-code-error")
            }
        }
    }

    private func importCode(_ value: String) -> Bool {
        guard let code = CodexPairingCode(value) else {
            invalidCode = true
            return false
        }
        codeText = ""
        onImport(code)
        dismiss()
        return true
    }
}

private struct PairingQRScanner: UIViewControllerRepresentable {
    let read: (String) -> Bool
    let onUnavailable: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(read: read, onUnavailable: onUnavailable) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        do {
            try scanner.startScanning()
        } catch {
            Task { @MainActor in onUnavailable() }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.delegate = nil
        scanner.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let read: (String) -> Bool
        let onUnavailable: () -> Void

        init(read: @escaping (String) -> Bool, onUnavailable: @escaping () -> Void) {
            self.read = read
            self.onUnavailable = onUnavailable
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                if case let .barcode(barcode) = item, let value = barcode.payloadStringValue, read(value) {
                    scanner.delegate = nil
                    scanner.stopScanning()
                    return
                }
            }
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            onUnavailable()
        }
    }
}
