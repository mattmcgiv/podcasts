import AppKit
import SwiftUI
import SQLite3

struct PipelineEpisode: Decodable, Identifiable {
    let id: String
    let episodeId: Int
    let title: String
    let podcastTitle: String
    let stage: String
    let blockingReason: String?
    let lastErrorMessage: String?
    let completedUnits: Int?
    let totalUnits: Int?

    var state: String? = nil
    var statusLabel: String? = nil
    var nextRetryAt: Int? = nil
    var canRetry: Bool? = nil
    var updatedAt: Int? = nil
    var stalled: Bool? = nil
    /// Unix seconds from the feed; nil for links that have no episode yet or a feed without dates.
    var publishedAt: Int? = nil

    var needsAttention: Bool { state == "needs_attention" || ["failed", "blocked", "review"].contains(stage) || blockingReason != nil }
    var isWaiting: Bool { state == "queued" || state == "waiting" || state == "retry_scheduled" || ["queued", "downloaded", "retry"].contains(stage) || ["memory_busy", "omlx_busy", "power_unplugged", "power_status_unavailable", "pipeline_paused"].contains(lastErrorMessage ?? "") }
    var progress: Double? {
        guard let completedUnits, let totalUnits, totalUnits > 0,
              completedUnits >= 0, completedUnits <= totalUnits else { return nil }
        return Double(completedUnits) / Double(totalUnits)
    }
    var stageLabel: String {
        if let statusLabel { return statusLabel }
        switch stage {
        case "queued": return "Waiting to download"
        case "downloading": return "Downloading audio"
        case "downloaded": return "Waiting to transcribe"
        case "transcribing": return "Transcribing"
        case "classifying": return "Finding ad breaks"
        case "fetching": return "Fetching article"
        case "synthesizing": return "Synthesizing audio"
        case "failed": return "Processing failed"
        case "blocked", "review": return "Needs attention"
        case "retry": return "Waiting to retry"
        default: return stage.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
    var attentionLabel: String {
        if let blockingReason { return blockingReason.replacingOccurrences(of: "_", with: " ").capitalized }
        return lastErrorMessage ?? "Processing failed"
    }
    var releaseDate: String? { publishedAt.flatMap { Self.releaseDate(publishedAt: $0) } }
    var releaseLabel: String? { releaseDate.map { "Released \($0)" } }
    var copyDetails: String {
        [title, "ID: \(id)", releaseLabel, stageLabel, attentionLabel].compactMap { $0 }.joined(separator: "\n")
    }

    static func releaseDate(publishedAt: Int, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String? {
        guard publishedAt > 0 else { return nil }
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, timeZone: timeZone)
        return Date(timeIntervalSince1970: Double(publishedAt)).formatted(style)
    }

    func displayStage(power: PipelinePower) -> String {
        if stalled == true { return "Worker stopped reporting progress" }
        if let nextRetryAt, stage == "retry" { return "Retry at \(Date(timeIntervalSince1970: Double(nextRetryAt)).formatted(date: .omitted, time: .shortened))" }
        if lastErrorMessage == "memory_busy" { return "\(stageLabel) · paused for memory" }
        if lastErrorMessage == "omlx_busy" { return "\(stageLabel) · waiting for local AI" }
        if lastErrorMessage == "pipeline_paused" { return "\(stageLabel) · paused" }
        if lastErrorMessage == "power_unplugged" {
            return power == .battery ? "\(stageLabel) · paused until plugged in" : stageLabel
        }
        if lastErrorMessage == "power_status_unavailable" {
            return power == .external ? stageLabel : "\(stageLabel) · paused while checking power"
        }
        return stageLabel
    }
}

enum PipelinePower: Equatable {
    case external
    case battery
    case unknown

    static func parsePmset(_ output: String) -> PipelinePower {
        if let source = output
            .split(separator: "\n")
            .compactMap({ line -> Substring? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("Now drawing from '") else { return nil }
                return trimmed.dropFirst("Now drawing from '".count).split(separator: "'").first
            })
            .first
        {
            switch source {
            case "AC Power", "UPS Power": return .external
            case "Battery Power": return .battery
            default: return .unknown
            }
        }
        return .unknown
    }

    static func sample() -> PipelinePower {
        parsePmset(pmsetOutput())
    }

    private static func pmsetOutput() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "batt"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
}

struct PipelinePresentation {
    let items: [PipelineEpisode]
    var processing: [PipelineEpisode] { items.filter { !$0.needsAttention && !$0.isWaiting } }
    var queued: [PipelineEpisode] { items.filter { !$0.needsAttention && $0.isWaiting } }
    var stuck: [PipelineEpisode] { items.filter(\.needsAttention) }
    func statusSummary(visibleStuckCount: Int) -> String {
        "\(processing.count) processing · \(queued.count) queued · \(visibleStuckCount) stuck"
    }
    var statusSummary: String { statusSummary(visibleStuckCount: stuck.count) }
}

enum PipelineAttentionDismissals {
    static let defaultsKey = "dismissedPipelineAttentionEpisodeIDs"

    static func load(from defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    static func save(_ episodeIDs: Set<String>, to defaults: UserDefaults = .standard) {
        defaults.set(episodeIDs.sorted(), forKey: defaultsKey)
    }

    static func signature(_ episode: PipelineEpisode) -> String {
        "\(episode.id)\u{1f}\(episode.lastErrorMessage ?? episode.stage)"
    }

    static func visibleAttention(in items: [PipelineEpisode], dismissedEpisodeIDs: Set<String>) -> [PipelineEpisode] {
        items.filter { $0.needsAttention && !dismissedEpisodeIDs.contains(signature($0)) }
    }
}

enum PipelineAttentionPaging {
    static let pageSize = 5

    static func pageCount(itemCount: Int) -> Int {
        guard itemCount > 0 else { return 0 }
        return (itemCount + pageSize - 1) / pageSize
    }

    static func clamp(page: Int, itemCount: Int) -> Int {
        let pages = pageCount(itemCount: itemCount)
        guard pages > 0 else { return 0 }
        return min(max(page, 0), pages - 1)
    }

    static func slice(_ items: [PipelineEpisode], page: Int) -> [PipelineEpisode] {
        let pageIndex = clamp(page: page, itemCount: items.count)
        let start = pageIndex * pageSize
        guard start < items.count else { return [] }
        return Array(items[start..<min(start + pageSize, items.count)])
    }

    static func summary(itemCount: Int, page: Int) -> String {
        guard itemCount > 0 else { return "0 of 0" }
        let pageIndex = clamp(page: page, itemCount: itemCount)
        let start = pageIndex * pageSize + 1
        let end = min((pageIndex + 1) * pageSize, itemCount)
        return "\(start)-\(end) of \(itemCount)"
    }
}

struct PipelineTroubleshootLaunch: Equatable {
    let prompt: String
    let promptURL: URL
    let scriptURL: URL
    let codexConfigURL: URL
    let openArguments: [String]
}

/// Troubleshoot (AI) runs Codex CLI against DeepSeek V4 Flash served by the local DwarfStar ds4-server.
/// The launch script starts the server when nothing serves its port and stops it when the last
/// Troubleshoot window that relies on it closes. A server started elsewhere keeps running.
enum PipelineTroubleshoot {
    static let model = "deepseek-v4-flash"
    static let modelDisplayName = "DeepSeek V4 Flash"
    static let provider = "ds4"
    static let reasoningEffort = "high"
    static let contextWindow = 100_000
    static let autoCompactTokenLimit = 85_000
    static let serverPort = 8040
    static let serverReadyTimeoutSeconds = 600
    static let ghosttyURL = URL(fileURLWithPath: "/Applications/Ghostty.app")
    static let codexURL = URL(fileURLWithPath: "/opt/homebrew/bin/codex")

    static var homeURL: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var repositoryURL: URL { homeURL.appendingPathComponent("projects/podcasts") }
    static var cargoBinURL: URL { homeURL.appendingPathComponent(".cargo/bin") }
    static var serverLauncherURL: URL { homeURL.appendingPathComponent("dwarfstar/bin/ds4-flash-server") }
    static var serverLogURL: URL { homeURL.appendingPathComponent("dwarfstar/server.log") }
    /// Shared with the DwarfStar Raycast toggle, so it can stop a server started here.
    static var serverPIDURL: URL { homeURL.appendingPathComponent("dwarfstar/server.pid") }
    static var stateURL: URL { homeURL.appendingPathComponent(".local/share/pods/troubleshoot", isDirectory: true) }
    static var databaseURL: URL { homeURL.appendingPathComponent(".local/share/pods/data/pods.sqlite") }
    static var serviceLogURL: URL { homeURL.appendingPathComponent(".local/share/pods/service.log") }
    static var serviceErrorLogURL: URL { homeURL.appendingPathComponent(".local/share/pods/service-error.log") }
    static var serverBaseURL: String { "http://127.0.0.1:\(serverPort)" }

    static func prompt(for episode: PipelineEpisode) -> String {
        let progress: String
        if let value = episode.progress {
            progress = "\(Int(value * 100))%"
        } else if let completed = episode.completedUnits, let total = episode.totalUnits {
            progress = "\(completed)/\(total)"
        } else {
            progress = "unknown"
        }
        let retryAvailable = episode.canRetry.map { $0 ? "yes" : "no" } ?? "unknown"
        return """
        Troubleshoot and repair this Pods pipeline item. Work in \(repositoryURL.path). You run as \(model) on DwarfStar, a local server, so keep command output short (head, tail, grep, LIMIT).

        Job ID: \(episode.id)
        Episode ID: \(episode.episodeId)
        Title: \(episode.title)
        Podcast: \(episode.podcastTitle)
        Released: \(episode.releaseDate ?? "unknown")
        Pipeline stage: \(episode.stage) (\(episode.stageLabel))
        Attention: \(episode.attentionLabel)
        Last error: \(episode.lastErrorMessage ?? "none")
        Blocking reason: \(episode.blockingReason ?? "none")
        Progress: \(progress)
        Retry available: \(retryAvailable)

        Evidence you can read:
        - Pipeline snapshot (what the menu bar shows): curl -s \(PipelineClient.endpoint)
        - Live database, read only: sqlite3 -readonly \(databaseURL.path)
          Jobs are in browser_jobs (stage, attempts, error, error_code, next_retry_at). The menu reads browser_pending_jobs joined to episodes and podcasts.
        - Logs: \(serviceLogURL.path) and \(serviceErrorLogURL.path)
        - Code: backend/src/local_worker.rs (job stages and failure handling), backend/src/reliability.rs (error codes, retry limits, the retry endpoint), backend/src/jev.rs (TypeSafe ad classifier client).

        Please:
        1. Confirm the job and episode state with evidence: rows, timestamps, log lines, and retained work.
        2. Explain why this item needs attention and find the root cause. Keep what the evidence shows separate from what you infer.
        3. Apply the smallest safe fix.
           - If the failure was transient and work is retained, retry it through the supported endpoint and expect HTTP 202:
             curl -sS -w '%{http_code}\\n' -X POST -H 'Content-Type: application/json' -d '{"id":"\(episode.id)"}' \(PipelineClient.endpoint)/retry
             Then check the snapshot for up to 5 minutes and report whether the job advanced, finished, or failed again.
           - If code must change, make the smallest change in this repository and run cargo test --manifest-path backend/Cargo.toml --features passkey. Leave the change uncommitted.
           - Do not write to the SQLite database directly, delete cached work, change credentials, commit, push, install, or deploy.
        4. End with a short report: root cause, evidence, fix applied, verification, and recommended follow-up.
        """
    }

    /// A dedicated CODEX_HOME keeps the personal Codex configuration (MCP servers, approval policy) out of these sessions.
    static func codexConfig(repositoryURL: URL = repositoryURL) -> String {
        """
        # Written by Pods Pipeline Preview before each Troubleshoot (AI) launch. Edits are replaced.
        model = \(tomlQuote(model))
        model_provider = \(tomlQuote(provider))
        model_reasoning_effort = \(tomlQuote(reasoningEffort))
        model_context_window = \(contextWindow)
        model_auto_compact_token_limit = \(autoCompactTokenLimit)
        approval_policy = "on-request"
        sandbox_mode = "workspace-write"
        check_for_update_on_startup = false

        [sandbox_workspace_write]
        network_access = true

        [model_providers.\(provider)]
        name = "DwarfStar"
        base_url = \(tomlQuote(serverBaseURL + "/v1"))
        wire_api = "responses"
        stream_idle_timeout_ms = 1000000

        [projects.\(tomlQuote(repositoryURL.path))]
        trust_level = "trusted"

        # Codex otherwise copies itself into CODEX_HOME and leaves a background app-server daemon running.
        [features]
        daemon_auto_start = false
        in_app_updates = false

        """
    }

    static func ghosttyOpenArguments(scriptURL: URL, repositoryURL: URL = repositoryURL) -> [String] {
        [
            "-na", "Ghostty.app",
            "--args",
            "--working-directory=\(repositoryURL.path)",
            "--window-save-state=never",
            "--quit-after-last-window-closed=true",
            "--initial-command=direct:\(scriptURL.path)",
        ]
    }

    static func launchScript(promptURL: URL, stateDirectory: URL, repositoryURL: URL = repositoryURL) -> String {
        let codexHome = stateDirectory.appendingPathComponent("codex", isDirectory: true)
        let dwarfstarState = stateDirectory.appendingPathComponent("dwarfstar", isDirectory: true)
        let sessions = dwarfstarState.appendingPathComponent("sessions", isDirectory: true)
        let ownedPID = dwarfstarState.appendingPathComponent("server.pid")
        return """
        #!/bin/zsh
        # Pods Troubleshoot (AI): \(model) on DwarfStar through Codex CLI.
        set -uo pipefail
        export PATH=\(shellQuote(cargoBinURL.path)):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
        export CODEX_HOME=\(shellQuote(codexHome.path))
        cd -- \(shellQuote(repositoryURL.path)) || exit 1

        port=\(serverPort)
        models_url=\(shellQuote(serverBaseURL + "/v1/models"))
        launcher=\(shellQuote(serverLauncherURL.path))
        server_log=\(shellQuote(serverLogURL.path))
        raycast_pid_file=\(shellQuote(serverPIDURL.path))
        sessions_dir=\(shellQuote(sessions.path))
        owned_pid_file=\(shellQuote(ownedPID.path))
        ready_timeout=\(serverReadyTimeoutSeconds)
        finished=0
        # Runs a command in its own session, so this window's terminal signals and process group never reach it.
        detach=(/usr/bin/perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or die "exec failed: $!"' --)

        mkdir -p -- "$sessions_dir"
        : >"$sessions_dir/$$"

        close_prompt() {
          print -n -- "Press any key to close."
          read -k 1 2>/dev/null
        }

        is_dwarfstar() {
          [[ -n ${1:-} && "$(ps -o comm= -p "$1" 2>/dev/null)" == *ds4-server* ]]
        }

        owned_pid() {
          cat -- "$owned_pid_file" 2>/dev/null
        }

        server_ready() {
          curl -sf --max-time 5 -o /dev/null -- "$models_url"
        }

        # Other Troubleshoot windows still using DwarfStar. Entries for closed windows are pruned.
        other_sessions() {
          local f found=1
          for f in "$sessions_dir"/*(N); do
            [[ ${f:t} == $$ ]] && continue
            if kill -0 "${f:t}" 2>/dev/null; then found=0; else rm -f -- "$f"; fi
          done
          return $found
        }

        # Pid files are removed only after the process exits, so a new window waits for a server that is still stopping.
        stop_owned_server() {
          local pid i
          pid=$(owned_pid)
          if ! is_dwarfstar "$pid"; then
            rm -f -- "$owned_pid_file"
            return 0
          fi
          print -- "Stopping DwarfStar (pid $pid)…"
          kill -TERM "$pid" 2>/dev/null
          for i in {1..30}; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
          kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
          [[ "$(owned_pid)" == "$pid" ]] && rm -f -- "$owned_pid_file"
          [[ "$(cat -- "$raycast_pid_file" 2>/dev/null)" == "$pid" ]] && rm -f -- "$raycast_pid_file"
          print -- "DwarfStar stopped. Its memory is free."
        }

        finish() {
          (( finished )) && return 0
          finished=1
          rm -f -- "$sessions_dir/$$"
          if other_sessions; then
            is_dwarfstar "$(owned_pid)" && print -- "Another Troubleshoot window is using DwarfStar, so it keeps running."
            return 0
          fi
          stop_owned_server
        }

        # Stops the server if this window dies without running its traps (for example, SIGKILL).
        start_watchdog() {
          nohup "${detach[@]}" /bin/zsh -fc '
            sessions_dir=$1 owned_pid_file=$2 raycast_pid_file=$3 pid=$4
            while true; do
              sleep 5
              [[ "$(cat -- "$owned_pid_file" 2>/dev/null)" == "$pid" ]] || exit 0
              live=0
              for f in "$sessions_dir"/*(N); do
                if kill -0 "${f:t}" 2>/dev/null; then live=1; else rm -f -- "$f"; fi
              done
              (( live )) || break
            done
            if [[ "$(ps -o comm= -p "$pid" 2>/dev/null)" == *ds4-server* ]]; then
              kill -TERM "$pid" 2>/dev/null
              for i in {1..30}; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
              kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
            fi
            [[ "$(cat -- "$owned_pid_file" 2>/dev/null)" == "$pid" ]] && rm -f -- "$owned_pid_file"
            [[ "$(cat -- "$raycast_pid_file" 2>/dev/null)" == "$pid" ]] && rm -f -- "$raycast_pid_file"
          ' pods-dwarfstar-watchdog "$sessions_dir" "$owned_pid_file" "$raycast_pid_file" "$1" >/dev/null 2>&1 </dev/null &!
        }

        start_server() {
          if [[ ! -x $launcher ]]; then
            print -u2 -- "DwarfStar launcher not found at $launcher"
            close_prompt
            exit 1
          fi
          print -- "Starting DwarfStar (\(model)) on port $port…"
          nohup "${detach[@]}" "$launcher" >"$server_log" 2>&1 </dev/null &!
          wait_pid=$!
          started_here=1
          print -- "$wait_pid" >"$owned_pid_file"
          print -- "$wait_pid" >"$raycast_pid_file"
          start_watchdog "$wait_pid"
        }

        trap finish EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM

        if server_ready; then
          if is_dwarfstar "$(owned_pid)"; then
            print -- "DwarfStar is already running for another Troubleshoot window."
          else
            print -- "DwarfStar is already running on port $port. It was started outside Troubleshoot, so it keeps running afterwards."
          fi
        else
          started_here=0
          wait_pid=$(lsof -nP -t -iTCP:$port -sTCP:LISTEN 2>/dev/null | head -n 1)
          if [[ -z $wait_pid ]] && is_dwarfstar "$(owned_pid)"; then wait_pid=$(owned_pid); fi
          if [[ -z $wait_pid ]] && is_dwarfstar "$(cat -- "$raycast_pid_file" 2>/dev/null)"; then wait_pid=$(cat -- "$raycast_pid_file"); fi
          if [[ -n $wait_pid ]]; then
            print -- "DwarfStar (pid $wait_pid) is starting or stopping. Waiting for it."
          else
            start_server
          fi
          waited=0
          print -n -- "Waiting for the model to load"
          until server_ready; do
            if ! kill -0 "$wait_pid" 2>/dev/null; then
              print
              if (( ! started_here )); then
                start_server
                waited=0
                print -n -- "Waiting for the model to load"
                continue
              fi
              print -u2 -- "DwarfStar exited before it was ready. Last lines of $server_log:"
              tail -n 20 -- "$server_log" >&2
              close_prompt
              exit 1
            fi
            if (( waited >= ready_timeout )); then
              print
              print -u2 -- "DwarfStar was not ready after ${ready_timeout}s. See $server_log"
              close_prompt
              exit 1
            fi
            sleep 2
            (( waited += 2 ))
            print -n -- "."
          done
          print
          print -- "DwarfStar is ready."
        fi

        if [[ ! -x \(shellQuote(codexURL.path)) ]]; then
          print -u2 -- "Codex CLI not found at \(codexURL.path)"
          close_prompt
          exit 1
        fi
        print -- "Opening Codex with \(model) on DwarfStar. The first reply can take a minute while the prompt loads."
        \(shellQuote(codexURL.path)) --cd \(shellQuote(repositoryURL.path)) -- "$(< \(shellQuote(promptURL.path)))"
        agent_status=$?
        finish
        (( agent_status == 0 )) || print -u2 -- "Codex exited $agent_status"
        close_prompt
        exit $agent_status

        """
    }

    static func prepare(
        for episode: PipelineEpisode,
        directory: URL? = nil,
        stateDirectory: URL = stateURL,
        fileManager: FileManager = .default
    ) throws -> PipelineTroubleshootLaunch {
        let folder = directory ?? fileManager.temporaryDirectory
            .appendingPathComponent("pods-troubleshoot-\(episode.episodeId)-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let codexHome = stateDirectory.appendingPathComponent("codex", isDirectory: true)
        try fileManager.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let codexConfigURL = codexHome.appendingPathComponent("config.toml")
        try codexConfig().write(to: codexConfigURL, atomically: true, encoding: .utf8)
        let prompt = prompt(for: episode)
        let promptURL = folder.appendingPathComponent("prompt.txt")
        let scriptURL = folder.appendingPathComponent("launch.zsh")
        try prompt.write(to: promptURL, atomically: true, encoding: .utf8)
        let script = launchScript(promptURL: promptURL, stateDirectory: stateDirectory)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return PipelineTroubleshootLaunch(
            prompt: prompt,
            promptURL: promptURL,
            scriptURL: scriptURL,
            codexConfigURL: codexConfigURL,
            openArguments: ghosttyOpenArguments(scriptURL: scriptURL, repositoryURL: repositoryURL)
        )
    }

    @discardableResult
    static func open(for episode: PipelineEpisode) throws -> PipelineTroubleshootLaunch {
        let launch = try prepare(for: episode)
        guard FileManager.default.fileExists(atPath: ghosttyURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = launch.openArguments
        try process.run()
        return launch
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func tomlQuote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

struct PipelineSnapshot: Decodable {
    let items: [PipelineEpisode]
    let observedAt: Int
    let workerError: String?
}

enum PipelineClient {
    static let endpoint = "http://127.0.0.1:18180/api/internal/pipeline"
    static func snapshot() async throws -> PipelineSnapshot {
        var request = URLRequest(url: URL(string: endpoint)!)
        request.timeoutInterval = 5
        let (data,response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CocoaError(.fileReadUnknown) }
        return try JSONDecoder().decode(PipelineSnapshot.self,from: data)
    }
    static func retry(_ id: String) async throws {
        var request = URLRequest(url: URL(string: endpoint + "/retry")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json",forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["id":id])
        let (_,response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 202 else { throw CocoaError(.fileWriteUnknown) }
    }
}

@MainActor
final class PipelineMonitor: ObservableObject {
    @Published private(set) var items: [PipelineEpisode] = []
    @Published private(set) var power: PipelinePower = .unknown
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var unavailable = false
    @Published private(set) var refreshing = false
    @Published private(set) var workerError: String?

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let power = await Task.detached(priority: .utility) { PipelinePower.sample() }.value
        if !Task.isCancelled { self.power = power }
        do {
            let snapshot = try await PipelineClient.snapshot()
            guard !Task.isCancelled else { return }
            items = snapshot.items
            workerError = snapshot.workerError
            lastUpdated = Date(timeIntervalSince1970: Double(snapshot.observedAt))
            unavailable = false
        } catch {
            if !Task.isCancelled { unavailable = true }
        }
    }

    func poll() async {
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }
}

private enum PipelineTheme {
    static let background = Color(red: 11/255, green: 13/255, blue: 16/255)
    static let surface = Color(red: 20/255, green: 24/255, blue: 29/255)
    static let blue = Color(red: 79/255, green: 156/255, blue: 249/255)
    static let muted = Color(red: 151/255, green: 161/255, blue: 173/255)
    static let line = Color.white.opacity(0.12)
    static let danger = Color(red: 1, green: 0.39, blue: 0.41)
}

struct PipelineMenu: View {
    @StateObject private var monitor = PipelineMonitor()
    @StateObject private var pause = PipelinePauseController()
    @State private var dismissedAttentionIDs = PipelineAttentionDismissals.load()
    @State private var attentionPage = 0
    @State private var showDismissed = false
    @State private var troubleshootError: String?
    private var presentation: PipelinePresentation { PipelinePresentation(items: monitor.items) }
    private var attention: [PipelineEpisode] {
        showDismissed ? presentation.stuck : PipelineAttentionDismissals.visibleAttention(in: monitor.items, dismissedEpisodeIDs: dismissedAttentionIDs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 22)
            PipelineAddLink()
                .padding(.bottom, 22)
            if monitor.unavailable {
                Text(monitor.lastUpdated == nil ? "Pipeline status unavailable" : "Showing last update · server unavailable")
                    .font(.system(size: 11)).foregroundStyle(PipelineTheme.danger)
                    .padding(.bottom, 10)
            }
            if let error = monitor.workerError { Text(error).font(.system(size: 11)).foregroundStyle(PipelineTheme.danger) }
            if presentation.stuck.count > attention.count { Button("Show all unresolved issues") { showDismissed = true }.buttonStyle(.plain).padding(.bottom,8) }
            sectionHeading("PROCESSING")
            rule.padding(.top, 9)
            if presentation.processing.isEmpty {
                emptyState(monitor.lastUpdated == nil ? "Loading pipeline…" : "Nothing processing")
            } else {
                ForEach(Array(presentation.processing.enumerated()), id: \.element.id) { index, episode in
                    PipelineEpisodeRow(episode: episode, stale: monitor.unavailable, index: index, power: monitor.power)
                    rule
                }
            }

            sectionHeading("QUEUE")
                .padding(.top, 14)
            rule.padding(.top, 9)
            if presentation.queued.isEmpty {
                emptyState(monitor.lastUpdated == nil ? "Loading pipeline…" : "Nothing queued")
            } else {
                ForEach(Array(presentation.queued.enumerated()), id: \.element.id) { index, episode in
                    PipelineEpisodeRow(episode: episode, stale: monitor.unavailable, index: index, power: monitor.power)
                    rule
                }
            }

            if !attention.isEmpty {
                sectionHeading("STUCK")
                    .padding(.top, 14)
                rule.padding(.top, 9)
                PipelineAttentionList(
                    items: attention,
                    page: $attentionPage,
                    error: troubleshootError,
                    onDismiss: dismiss,
                    onTroubleshoot: troubleshoot,
                    onRetry: retry
                )
                .padding(.top, 10)
            }
            footer
                .padding(.top, 18)
        }
        .onChange(of: attention.count) { _, count in
            attentionPage = PipelineAttentionPaging.clamp(page: attentionPage, itemCount: count)
            if count == 0 {
                troubleshootError = nil
            }
        }
        .onChange(of: monitor.lastUpdated) { _, _ in
            pause.refresh()
        }
        .padding(18)
        .frame(width: 440, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(PipelineTheme.background)
        .foregroundStyle(Color(red: 0.94, green: 0.96, blue: 0.98))
        .preferredColorScheme(.dark)
        .task { await monitor.poll() }
    }

    private var header: some View {
        HStack(spacing: 22) {
            Text("Pods").font(.system(size: 27, weight: .semibold))
            Rectangle().fill(PipelineTheme.line).frame(width: 1, height: 37)
            Text("Pipeline").font(.system(size: 19, weight: .semibold))
            Spacer(minLength: 0)
            PipelinePauseToggle(controller: pause)
        }
    }

    private var footer: some View {
        Text(presentation.statusSummary(visibleStuckCount: attention.count))
            .font(.system(size: 12))
            .foregroundStyle(PipelineTheme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rule: some View { Rectangle().fill(PipelineTheme.line).frame(height: 1) }
    private func sectionHeading(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).tracking(1.5).foregroundStyle(PipelineTheme.muted)
    }
    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(PipelineTheme.muted)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }

    private func dismiss(_ episode: PipelineEpisode) {
        dismissedAttentionIDs.insert(PipelineAttentionDismissals.signature(episode))
        PipelineAttentionDismissals.save(dismissedAttentionIDs)
    }

    private func retry(_ episode: PipelineEpisode) {
        Task {
            do { try await PipelineClient.retry(episode.id); await monitor.refresh(); troubleshootError = nil }
            catch { troubleshootError = "Retry was not accepted. Refresh the status and try again." }
        }
    }

    private func troubleshoot(_ episode: PipelineEpisode) {
        do {
            try PipelineTroubleshoot.open(for: episode)
            troubleshootError = nil
        } catch {
            troubleshootError = "Could not open Ghostty for \(episode.title)"
        }
    }
}

enum PipelineLibraryKind: String {
    case channel
    case video
    case podcast
    case article
    case invalid
}

enum PipelineLibraryLink {
    static let refusal = "Paste a podcast feed, a channel, a video, or an article."

    static func preview(_ kind: PipelineLibraryKind) -> String {
        switch kind {
        case .channel: return "Subscribe to this channel. The two newest videos will be prepared."
        case .video: return "Add this video to Listen. The channel is not subscribed."
        // Feed-vs-article is undecidable locally; the backend sniffs the fetch.
        case .podcast: return "Subscribe to this podcast, or queue it as an article."
        case .article: return "Add this article to Listen. The Mac will read it aloud."
        case .invalid: return refusal
        }
    }

    static func confirmation(_ kind: PipelineLibraryKind) -> String {
        switch kind {
        case .channel: return "Subscribed. The two newest videos will be prepared."
        case .video: return "Queued for processing. Follow its status in Pipeline."
        case .podcast: return "Subscribed."
        case .article: return "Queued for processing. Follow its status in Pipeline."
        case .invalid: return refusal
        }
    }

    static func classify(_ raw: String) -> PipelineLibraryKind {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .invalid }
        if trimmed.hasPrefix("@") {
            let name = String(trimmed.dropFirst())
            return handleOk(name) && !name.contains("/") ? .channel : .invalid
        }
        if channelOk(trimmed) { return .channel }
        let lower = trimmed.lowercased()
        if !lower.contains("youtube.com") && !lower.contains("youtu.be") {
            return podcastURL(trimmed) ? .podcast : .invalid
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme,
              scheme == "https" || scheme == "http",
              let host = components.host
        else { return .invalid }
        var normalized = host
        if normalized.hasPrefix("www.") { normalized.removeFirst(4) }
        if normalized.hasPrefix("m.") { normalized.removeFirst(2) }
        let parts = (components.path as NSString).pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if normalized == "youtu.be" {
            return parts.count == 1 && videoOk(parts[0]) ? .video : .invalid
        }
        if normalized != "youtube.com" && normalized != "music.youtube.com" {
            return podcastURL(trimmed) ? .podcast : .invalid
        }
        if parts.first == "feeds" && parts.dropFirst().first == "videos.xml" {
            return channelOk(query(components, "channel_id") ?? "") ? .channel : .invalid
        }
        if parts.first == "watch" || parts.isEmpty {
            if let id = query(components, "v"), videoOk(id) { return .video }
        }
        if let kind = parts.first, let id = parts.dropFirst().first, parts.count == 2,
           kind == "shorts" || kind == "embed" || kind == "live" || kind == "v", videoOk(id) {
            return .video
        }
        if let handle = parts.first, handle.hasPrefix("@"), handleOk(String(handle.dropFirst())) {
            return .channel
        }
        if parts.first == "channel", channelOk(parts.dropFirst().first ?? "") { return .channel }
        if let kind = parts.first, kind == "c" || kind == "user", handleOk(parts.dropFirst().first ?? "") {
            return .channel
        }
        return .invalid
    }

    private static func query(_ components: URLComponents, _ name: String) -> String? {
        components.queryItems?.first { $0.name == name }?.value
    }

    private static func podcastURL(_ raw: String) -> Bool {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme,
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil
        else { return false }
        return true
    }

    private static func handleOk(_ name: String) -> Bool {
        (1...60).contains(name.count) && name.allSatisfy(handleCharacter)
    }

    private static func channelOk(_ id: String) -> Bool {
        id.count == 24 && id.hasPrefix("UC") && id.allSatisfy(idCharacter)
    }

    private static func videoOk(_ id: String) -> Bool {
        id.count == 11 && id.allSatisfy(idCharacter)
    }

    private static func handleCharacter(_ character: Character) -> Bool {
        idCharacter(character) || character == "."
    }

    private static func idCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-")
    }
}

enum PipelineLibraryAdd {
    case accepted(PipelineLibraryKind)
    case rejected(String)
}

enum PipelineLibraryClient {
    static var endpoint = URL(string: "http://127.0.0.1:18180/api/internal/library")!

    static func add(_ url: String) async -> PipelineLibraryAdd {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["url": url])
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if status == 201, let kind = json?["kind"] as? String, let parsed = PipelineLibraryKind(rawValue: kind), parsed != .invalid {
                return .accepted(parsed)
            }
            if let error = json?["error"] as? String, !error.isEmpty {
                return .rejected(error)
            }
            return .rejected("The Mac did not accept that link.")
        } catch {
            return .rejected("The Mac is not reachable. The link was not added.")
        }
    }
}

private struct PipelineAddLink: View {
    @State private var link = ""
    @State private var message = ""
    @State private var messageIsError = false
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Podcast feed, YouTube, or article link")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PipelineTheme.muted)
            HStack(spacing: 8) {
                TextField("", text: $link)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(PipelineTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .accessibilityLabel("Podcast feed, YouTube, or article link")
                    .onSubmit(submit)
                Button(action: submit) {
                    Text(adding ? "Adding…" : "Add")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 4/255, green: 16/255, blue: 24/255))
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(PipelineTheme.blue, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(adding)
                .opacity(adding ? 0.55 : 1)
                .accessibilityLabel(adding ? "Adding" : "Add")
            }
            if !message.isEmpty {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(messageIsError ? PipelineTheme.danger : Color(red: 197/255, green: 206/255, blue: 214/255))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: link) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return }
            let kind = PipelineLibraryLink.classify(trimmed)
            message = PipelineLibraryLink.preview(kind)
            messageIsError = kind == .invalid
        }
    }

    private func submit() {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = PipelineLibraryLink.classify(trimmed)
        if trimmed.isEmpty || kind == .invalid {
            message = PipelineLibraryLink.refusal
            messageIsError = true
            return
        }
        adding = true
        Task {
            let result = await PipelineLibraryClient.add(trimmed)
            adding = false
            switch result {
            case .accepted(let accepted):
                link = ""
                message = PipelineLibraryLink.confirmation(accepted)
                messageIsError = false
            case .rejected(let error):
                message = error
                messageIsError = true
            }
        }
    }
}

private struct PipelinePauseToggle: View {
    @ObservedObject var controller: PipelinePauseController

    private var binding: Binding<Bool> {
        Binding(get: { controller.isPaused }, set: { controller.setPaused($0) })
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Toggle(isOn: binding) {
                Text("Pause")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PipelineTheme.muted)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("Pause local pipeline inference")
            .help("Pause Whisper, ad classification, and show notes for up to four hours")
            if let remaining = controller.remaining, remaining > 0 {
                Text("resumes in \(PipelinePauseController.formatRemaining(remaining))")
                    .font(.system(size: 10))
                    .foregroundStyle(PipelineTheme.muted)
                    .monospacedDigit()
            }
        }
    }
}

private struct PipelineAttentionList: View {
    let items: [PipelineEpisode]
    @Binding var page: Int
    let error: String?
    let onDismiss: (PipelineEpisode) -> Void
    let onTroubleshoot: (PipelineEpisode) -> Void
    let onRetry: (PipelineEpisode) -> Void

    private var pageCount: Int { PipelineAttentionPaging.pageCount(itemCount: items.count) }
    private var visible: [PipelineEpisode] { PipelineAttentionPaging.slice(items, page: page) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if pageCount > 1 {
                HStack {
                    Spacer(minLength: 0)
                    Text(PipelineAttentionPaging.summary(itemCount: items.count, page: page))
                        .font(.system(size: 11)).foregroundStyle(PipelineTheme.muted)
                }
                .padding(.bottom, 8)
            }
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, episode in
                if index > 0 {
                    Rectangle().fill(PipelineTheme.danger.opacity(0.18)).frame(height: 1)
                }
                PipelineAttentionRow(episode: episode, onDismiss: { onDismiss(episode) }, onTroubleshoot: { onTroubleshoot(episode) }, onRetry: { onRetry(episode) })
            }
            if pageCount > 1 {
                HStack(spacing: 12) {
                    Button("Previous") {
                        page = PipelineAttentionPaging.clamp(page: page - 1, itemCount: items.count)
                    }
                    .disabled(page <= 0)
                    .accessibilityLabel("Previous attention page")
                    Spacer(minLength: 0)
                    Text("Page \(page + 1) of \(pageCount)")
                    Spacer(minLength: 0)
                    Button("Next") {
                        page = PipelineAttentionPaging.clamp(page: page + 1, itemCount: items.count)
                    }
                    .disabled(page + 1 >= pageCount)
                    .accessibilityLabel("Next attention page")
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PipelineTheme.muted)
                .padding(.top, 8)
            }
            if let error {
                Text(error)
                    .font(.system(size: 11)).foregroundStyle(PipelineTheme.danger)
                    .padding(.top, 8)
            }
        }
        .padding(12)
        .background(PipelineTheme.danger.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(PipelineTheme.danger.opacity(0.45), lineWidth: 1))
    }
}

private struct PipelineAttentionRow: View {
    let episode: PipelineEpisode
    let onDismiss: () -> Void
    let onTroubleshoot: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(episode.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(2)
                .help(episode.title)
            HStack(spacing: 4) {
                Text(episode.podcastTitle).lineLimit(1)
                if let release = episode.releaseLabel {
                    Text("·")
                    Text(release).foregroundStyle(Color.white.opacity(0.85)).fixedSize()
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(PipelineTheme.muted)
            .help([episode.podcastTitle, episode.releaseLabel].compactMap { $0 }.joined(separator: "\n"))
            Text(episode.attentionLabel)
                .font(.system(size: 12))
                .foregroundStyle(PipelineTheme.muted)
                .lineLimit(2)
                .help("\(episode.title)\n\(episode.attentionLabel)")
            HStack(spacing: 10) {
                if episode.canRetry == true { Button("Retry",action: onRetry).buttonStyle(.plain) }
                Button("Copy details") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(episode.copyDetails,forType: .string) }.buttonStyle(.plain)
                Button(action: onTroubleshoot) {
                    Text("Troubleshoot (AI)")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(PipelineTheme.blue.opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(PipelineTheme.blue.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Troubleshoot \(episode.title) with AI")
                .help("Open a new Ghostty window running \(PipelineTroubleshoot.modelDisplayName) (local, \(PipelineTroubleshoot.reasoningEffort) reasoning) in ~/projects/podcasts")
                Spacer(minLength: 0)
                Button(action: onDismiss) {
                    Text("Dismiss").underline()
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(PipelineTheme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss attention for \(episode.title)")
                .help("Hide this notice. Show all unresolved issues to see it again.")
            }
        }
        .padding(.vertical, 8)
    }
}

private struct PipelineEpisodeRow: View {
    let episode: PipelineEpisode
    let stale: Bool
    let index: Int
    let power: PipelinePower

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(PipelineTheme.surface)
                RoundedRectangle(cornerRadius: 8)
                    .fill(RadialGradient(colors: [tileColor.opacity(0.65), tileColor.opacity(0.1), .clear],
                                         center: .bottomLeading, startRadius: 0, endRadius: 80))
                Image(systemName: "waveform").font(.system(size: 22, weight: .light))
                    .foregroundStyle(Color.white.opacity(0.55))
            }
            .frame(width: 64, height: 68)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.18), lineWidth: 1))
            VStack(alignment: .leading, spacing: 5) {
                Text(episode.title).font(.system(size: 14, weight: .semibold))
                    .lineLimit(2).help(episode.title)
                Text(episode.podcastTitle).font(.system(size: 12))
                    .foregroundStyle(PipelineTheme.muted).lineLimit(1)
                HStack(spacing: 4) {
                    Text(episode.displayStage(power: power)).lineLimit(1)
                    Spacer(minLength: 0)
                    if episode.isWaiting { Image(systemName: "pause.fill") }
                }.font(.system(size: 11)).foregroundStyle(PipelineTheme.muted)
                HStack(spacing: 8) {
                    PipelineProgressBar(progress: episode.progress, paused: episode.isWaiting || stale)
                    if let progress = episode.progress {
                        Text("\(Int(progress * 100))%").font(.system(size: 11)).foregroundStyle(PipelineTheme.muted)
                    }
                }.padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.vertical, 13)
        .frame(height: 117, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var tileColor: Color { [PipelineTheme.blue, Color.orange, Color.mint][index % 3] }
}

private struct PipelineProgressBar: View {
    let progress: Double?
    let paused: Bool
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.1))
                if let progress {
                    Capsule().fill(PipelineTheme.blue).frame(width: geometry.size.width * progress)
                }
            }.clipShape(Capsule())
        }
        .frame(height: 7)
        .accessibilityLabel(progress.map { "\(Int($0 * 100)) percent" } ?? (paused ? "Paused; progress unavailable" : "Processing; progress unavailable"))
    }
}
