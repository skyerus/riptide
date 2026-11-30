import Foundation

public struct CodeReviewSource: Equatable, Sendable {
    public let path: String
    public let text: String

    public func appendingReference(to draft: String) -> String {
        let reference = "File reference: \(String(reflecting: path))"
        if draft.split(separator: "\n").contains(where: { $0 == reference }) { return draft }
        return (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : draft + "\n\n") + reference
    }

    public static let byteLimit = 96 * 1024
    static let base64Limit = (byteLimit + 2) / 3 * 4
    static let interpreterPath = [
        "/Library/Developer/CommandLineTools/usr/bin", "/Applications/Xcode.app/Contents/Developer/usr/bin",
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"
    ].joined(separator: ":")

    static func relativePath(for changedPath: String, in cwd: String) -> String? {
        guard let root = CodexProject.directoryPath(cwd), root.utf8.elementsEqual(cwd.utf8),
              changedPath.utf8.count <= 4_096 else { return nil }
        let relativePath: String
        if changedPath.hasPrefix("/") {
            let prefix = (root + "/").utf8
            guard changedPath.utf8.starts(with: prefix) else { return nil }
            relativePath = String(decoding: changedPath.utf8.dropFirst(prefix.count), as: UTF8.self)
        } else {
            relativePath = changedPath
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy(CodexProject.validDirectoryName),
              !components.contains(".git"), (root + "/" + relativePath).utf8.count <= 4_096 else { return nil }
        return relativePath
    }

    static func supportsLocalEnvironment(_ value: JSON?, cwd: String) -> Bool {
        guard let value, value != .null else { return true }
        // command/exec runs only on the paired App Server's local environment.
        guard let entries = value.array, entries.count == 1, let entry = entries.first,
              entry["environmentId"] == "local", let environmentCwd = entry["cwd"]?.string else { return false }
        return environmentCwd.utf8.elementsEqual(cwd.utf8)
    }

    static func isTextScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 9, 10, 13: true
        case 0...31, 127...159: false
        default: true
        }
    }

    static func readCommand(cwd: String, path: String) -> [String] {
        ["/usr/bin/env", "python3", "-I", "-S", "-c", reader, cwd, path, String(byteLimit)]
    }

    // App Server's fs/readFile follows links and has no read limit. Keep directory and file
    // descriptors for the walk so a concurrent symlink replacement cannot redirect it.
    // App Server starts the command in the thread cwd. Verify that it is the physical cwd.
    private static let reader = """
        import base64
        import errno
        import os
        import stat
        import sys

        root, path, limit = sys.argv[1:]
        limit = int(limit)
        components = path.split("/")
        if any(
            component in ("", ".", "..", ".git") or "\\\\" in component for component in components
        ):
            sys.exit(3)

        directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        try:
            if os.getcwd() != root:
                sys.exit(3)
            directory = os.open(".", directory_flags)
            for component in components[:-1]:
                child = os.open(component, directory_flags, dir_fd=directory)
                os.close(directory)
                directory = child
            try:
                metadata = os.stat(components[-1], dir_fd=directory, follow_symlinks=False)
                if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                    sys.exit(3)
                if metadata.st_size > limit:
                    sys.exit(4)
                flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
                fd = os.open(components[-1], flags, dir_fd=directory)
            finally:
                os.close(directory)
            with os.fdopen(fd, "rb") as source:
                metadata = os.fstat(source.fileno())
                if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                    sys.exit(3)
                if metadata.st_size > limit:
                    sys.exit(4)
                data = source.read(limit + 1)
                if len(data) > limit:
                    sys.exit(4)
        except OSError as error:
            sys.exit(2 if error.errno == errno.ENOENT else 3)

        try:
            text = data.decode("utf-8")
        except UnicodeError:
            sys.exit(5)
        if any((ord(char) < 32 and char not in "\\t\\n\\r") or 127 <= ord(char) <= 159 for char in text):
            sys.exit(5)
        sys.stdout.buffer.write(base64.b64encode(data))
        """
}
