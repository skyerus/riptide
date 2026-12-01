import AppKit
import CoreImage.CIFilterBuiltins
import Foundation

@main
@MainActor
struct CodexPairingTool {
    private static let usage = """
        Usage: riptide-codex-pairing --invitation-file <one-time-pairing-code-file>
               riptide-codex-pairing <private-wss-endpoint> <capability-token-file> [host-name]
        """

    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] {
            print(usage)
            return
        }
        let code: CodexPairingCode
        if arguments.first == "--invitation-file" {
            guard arguments.count == 2 else { fail(usage) }
            guard let text = readInvitation(at: arguments[1]), let invitation = CodexPairingCode(text),
                  case .invitation = invitation.credential else {
                fail("Use a valid one-time pairing code file readable only by its owner.")
            }
            code = invitation
        } else {
            guard (2...3).contains(arguments.count) else { fail(usage) }
            guard let token = readToken(at: arguments[1]) else {
                fail("Could not read the capability token file.")
            }
            let name = arguments.count == 3 ? arguments[2] : nil
            guard let legacy = CodexPairingCode(address: arguments[0], name: name, token: token) else {
                fail("Enter a valid private wss endpoint, capability token file, and optional host name.")
            }
            code = legacy
        }
        guard let encoded = try? code.encoded() else { fail("Could not encode the pairing code.") }

        let app = NSApplication.shared
        let pairing = PairingWindow(code: encoded)
        app.setActivationPolicy(.regular)
        app.delegate = pairing
        withExtendedLifetime(pairing) { app.run() }
    }

    private static func readInvitation(at path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == getuid(), metadata.st_mode & (S_IRWXG | S_IRWXO) == 0,
              (1...8_192).contains(metadata.st_size),
              let data = try? file.read(upToCount: 8_193), data.count <= 8_192 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func readToken(at path: String) -> String? {
        let limit = RemotePairingFields.maximumBearerBytes + 2
        guard let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .newlines)
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

@MainActor
private final class PairingWindow: NSObject, NSApplicationDelegate {
    private let code: String
    private var window: NSWindow?
    private var clipboardChange: Int?
    private var clipboardExpiry: Task<Void, Never>?
    private let copyStatus = NSTextField(labelWithString: "")

    init(code: String) {
        self.code = code
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let image = Self.makeQR(from: code)
        let instruction = image == nil
            ? "This pairing code is too long for a QR image.\nCopy it and choose Enter pairing code in Riptide."
            : "In Riptide, choose Codex → Scan pairing code."
        let label = NSTextField(wrappingLabelWithString: instruction)
        label.alignment = .center
        let copy = NSButton(title: "Copy pairing code", target: self, action: #selector(copyCode))
        let stack = NSStackView(views: [label, copy, copyStatus])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        if let image {
            let imageView = NSImageView(image: image)
            imageView.imageScaling = .scaleNone
            imageView.wantsLayer = true
            imageView.layer?.backgroundColor = NSColor.white.cgColor
            imageView.widthAnchor.constraint(equalToConstant: 400).isActive = true
            imageView.heightAnchor.constraint(equalToConstant: 400).isActive = true
            stack.insertArrangedSubview(imageView, at: 1)
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: image == nil ? 150 : 520),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Pair Codex with Riptide"
        guard let content = window.contentView else { return }
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 410)
        ])
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        clearCopiedCode()
    }

    @objc private func copyCode() {
        let clipboard = NSPasteboard.general
        clipboard.prepareForNewContents(with: .currentHostOnly)
        guard clipboard.setString(code, forType: .string) else {
            copyStatus.stringValue = "Could not copy the pairing code."
            return
        }
        clipboardChange = clipboard.changeCount
        copyStatus.stringValue = "Copied on this Mac for two minutes."
        clipboardExpiry?.cancel()
        clipboardExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            self?.clearCopiedCode()
        }
    }

    private func clearCopiedCode() {
        clipboardExpiry?.cancel()
        let clipboard = NSPasteboard.general
        if clipboard.changeCount == clipboardChange { clipboard.clearContents() }
        clipboardChange = nil
        copyStatus.stringValue = ""
    }

    private static func makeQR(from code: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        filter.correctionLevel = "M"
        guard let modules = filter.outputImage, !modules.extent.isEmpty else { return nil }
        let scale = floor(360 / modules.extent.width)
        guard scale >= 1 else { return nil }
        let pixels = modules.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = CIContext().createCGImage(pixels, from: pixels.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: pixels.extent.size)
    }
}
