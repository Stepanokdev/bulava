import Foundation

/// The folder Claude Code keeps its settings, sign-in and conversations in.
///
/// `~/.claude`, unless `CLAUDE_CONFIG_DIR` names another — which is how one Mac keeps two Claude
/// accounts. An app opened from Finder inherits no such variable, so the folder can be chosen in
/// Settings, and Bulava then sets the variable on itself: the installer, the engine and every Claude
/// it starts read it from the environment they inherit. The engine's own state stays where it is.
nonisolated enum ClaudeHome {

    static let variable = "CLAUDE_CONFIG_DIR"

    /// What the variable said when Bulava was opened — the answer again once the setting is cleared.
    private static let atLaunch = named(in: ProcessInfo.processInfo.environment)

    static func directory(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                          environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        named(in: environment).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".claude", isDirectory: true)
    }

    /// `.claude.json` stands beside `~/.claude`, but inside a folder that was named.
    static func configFile(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                           environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        (named(in: environment).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home)
            .appendingPathComponent(".claude.json")
    }

    /// A frozen copy made for a measurement (`AgentHome`) comes before the folder in use.
    static var projects: URL {
        (AgentHome.copy?.appendingPathComponent(".claude", isDirectory: true) ?? directory())
            .appendingPathComponent("projects")
    }

    /// Every folder a live run may belong to: this one, the default, and those the engine recorded —
    /// a run started from a terminal can be on the other account.
    static func known(stateDir: URL,
                      home: URL = FileManager.default.homeDirectoryForCurrentUser,
                      environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        let recorded = (try? String(contentsOf: stateDir.appendingPathComponent("claude-config-dirs"),
                                    encoding: .utf8)) ?? ""
        var seen = Set<String>()
        return ([directory(home: home, environment: environment).path,
                 home.appendingPathComponent(".claude").path]
                + recorded.split(whereSeparator: \.isNewline).map(String.init))
            .filter { seen.insert($0).inserted }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Claude Code writes `.claude.json` into a named folder the first time it runs there.
    static func isClaudeFolder(_ url: URL,
                               home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        url.standardizedFileURL.path == home.appendingPathComponent(".claude").standardizedFileURL.path
            || FileManager.default.fileExists(atPath: url.appendingPathComponent(".claude.json").path)
    }

    /// The folders to offer in Settings: `~/.claude`, those beside it and those the engine recorded.
    /// Only names with "claude" in them are looked into — looking inside Documents or Desktop would
    /// have macOS ask the person for access to them.
    static func offered(stateDir: URL,
                       home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let beside = ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [])
            .filter { $0.localizedCaseInsensitiveContains("claude") }
            .map { home.appendingPathComponent($0, isDirectory: true) }
        let all = beside + known(stateDir: stateDir, home: home, environment: [:])
        return Set(all.filter { isClaudeFolder($0, home: home) }.map(\.path)).sorted()
    }

    /// The folder in use when none is chosen.
    static var unchosen: String {
        atLaunch ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
    }

    /// What the variable should be for a folder chosen in Settings; nil means it should not be set.
    ///
    /// `~/.claude` is the default and is said by leaving the variable out: with it set, even to that
    /// folder, Claude Code looks for its sign-in and `.claude.json` somewhere else.
    static func value(chosen: String?, atLaunch: String?,
                      home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        var path = (chosen ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return atLaunch }
        path = (path as NSString).expandingTildeInPath
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path == home.appendingPathComponent(".claude").path ? nil : path
    }

    static func adopt(_ chosen: String?) {
        if let value = value(chosen: chosen, atLaunch: atLaunch) {
            setenv(variable, value, 1)
        } else {
            unsetenv(variable)
        }
    }

    private static func named(in environment: [String: String]) -> String? {
        environment[variable].flatMap { $0.isEmpty ? nil : $0 }
    }
}
