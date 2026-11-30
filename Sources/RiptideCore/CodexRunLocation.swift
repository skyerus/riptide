import Foundation

public enum CodexInitialApprovalPolicy: String, CaseIterable, Identifiable, Sendable {
    case askAsNeeded = "on-request"
    case askBeforeUntrusted = "untrusted"
    case neverRequest = "never"

    public var id: Self { self }
}

public enum CodexChatStartLocation: Sendable {
    case currentCheckout(String)
    case worktree(CodexPreparedWorktree)
}

public struct CodexWorktreeBranch: Hashable, Identifiable, Sendable {
    public var id: String { reference }
    public let reference: String
    let commit: String

    public var name: String {
        if reference.hasPrefix("refs/heads/") { return String(reference.dropFirst("refs/heads/".count)) }
        return String(reference.dropFirst("refs/remotes/".count))
    }

    init?(_ reference: String, commit: String) {
        let prefixes = ["refs/heads/", "refs/remotes/"]
        guard let prefix = prefixes.first(where: { reference.hasPrefix($0) }),
              CodexWorktreeGit.objectID(commit) != nil,
              !reference.dropFirst(prefix.count).isEmpty, reference.utf8.count <= 512,
              !reference.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !reference.contains(" "), !reference.contains(".."), !reference.contains("@{"),
              !reference.contains(where: { "~^:?*[\\".contains($0) }),
              reference.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock")
              }), !reference.hasSuffix(".") else { return nil }
        self.reference = reference
        self.commit = commit
    }
}

public struct CodexPreparedWorktree: Sendable {
    let projectID: String
    let sourceRoot: String
    public let cwd: String
}

enum CodexWorktreeGit {
    static let gitEnvironment: [String: JSON] = Dictionary(uniqueKeysWithValues: [
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CEILING_DIRECTORIES", "GIT_COMMON_DIR", "GIT_CONFIG",
        "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_DIR", "GIT_EXEC_PATH", "GIT_GRAFT_FILE",
        "GIT_IMPLICIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_PREFIX",
        "GIT_REPLACE_REF_BASE", "GIT_SHALLOW_FILE", "GIT_WORK_TREE"
    ].map { ($0, JSON.null) }).merging([
        "GIT_LFS_SKIP_SMUDGE": "1", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1",
        "GIT_ALLOW_PROTOCOL": "", "GIT_NO_REPLACE_OBJECTS": "1", "LC_ALL": "C"
    ]) { _, installed in installed }

    static func command(_ arguments: [String], filters: [String] = []) -> [String] {
        ["git", "--no-pager", "-c", "safe.bareRepository=explicit", "-c", "core.hooksPath=/dev/null",
         "-c", "core.fsmonitor=", "-c", "attr.tree=", "-c", "core.attributesFile=",
         "-c", "protocol.allow=never", "-c", "submodule.recurse=false",
         "-c", "core.sparseCheckout=false", "-c", "index.sparse=false"] +
        filters.flatMap { driver in
            ["-c", "filter.\(driver).process=", "-c", "filter.\(driver).clean=",
             "-c", "filter.\(driver).smudge=", "-c", "filter.\(driver).required=false"]
        } + arguments
    }

    static let listBranches = ["for-each-ref", "--count=2000", "--format=%(refname)%00%(symref)%00%(objectname)", "refs/heads", "refs/remotes"]
    static let listWorktrees = ["worktree", "list", "--porcelain", "-z"]
    static let readFilters = ["config", "--null", "--name-only", "--get-regexp", #"^filter\."#]

    static func branches(_ output: String) throws -> [CodexWorktreeBranch] {
        guard output.isEmpty || output.hasSuffix("\n") else { throw CodexLiveError.invalidResponse }
        var rows: [CodexWorktreeBranch] = []
        var symbolic: [(ref: String, target: String)] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard fields.count == 3 else { throw CodexLiveError.invalidResponse }
            if fields[1].isEmpty {
                if let branch = CodexWorktreeBranch(String(fields[0]), commit: String(fields[2])) { rows.append(branch) }
            } else if fields[0].hasSuffix("/HEAD") {
                symbolic.append((String(fields[0]), String(fields[1])))
            }
        }
        let preferred = symbolic.first { $0.ref == "refs/remotes/origin/HEAD" }?.target ??
            symbolic.first?.target
        let fallbacks = ["refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master"]
        if let index = ([preferred].compactMap { $0 } + fallbacks).lazy.compactMap({ ref in
            rows.firstIndex { $0.reference == ref }
        }).first {
            let defaultBranch = rows.remove(at: index)
            rows.insert(defaultBranch, at: 0)
        }
        return rows
    }

    static func filters(_ output: String) throws -> [String] {
        guard output.isEmpty || output.hasSuffix("\0") else { throw CodexLiveError.invalidResponse }
        var drivers = Set<String>()
        for key in output.split(separator: "\0") {
            guard key.hasPrefix("filter."), let end = key.lastIndex(of: "."),
                  end > key.index(key.startIndex, offsetBy: "filter.".count) else {
                throw CodexLiveError.invalidResponse
            }
            let attribute = key[key.index(after: end)...]
            guard ["clean", "smudge", "process", "required"].contains(attribute) else { continue }
            let driver = key[key.index(key.startIndex, offsetBy: "filter.".count)..<end]
            guard !driver.contains("="), !driver.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw CodexLiveError.invalidResponse }
            drivers.insert(String(driver))
        }
        return drivers.sorted()
    }

    static func registeredCommit(_ output: String, destination: String) throws -> String? {
        guard output.hasSuffix("\0\0") else { throw CodexLiveError.invalidResponse }
        for entry in output.components(separatedBy: "\0\0") {
            let rows = entry.split(separator: "\0")
            guard rows.first == "worktree \(destination)" else { continue }
            guard rows.contains("detached"), let head = rows.first(where: { $0.hasPrefix("HEAD ") }),
                  let commit = objectID(String(head.dropFirst("HEAD ".count))) else {
                throw CodexLiveError.rejected("The destination is already in use by a different checkout.")
            }
            return commit
        }
        return nil
    }

    static func objectID(_ value: String) -> String? {
        guard [40, 64].contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }
}
