import Foundation

/// Local CLI that answers the prompts. No API key in the app: both run as external, already logged-in processes.
enum LLMProvider: String, CaseIterable, Identifiable, Sendable {
    case codex, claude

    var id: String { rawValue }
    var displayName: String { self == .codex ? "Codex" : "Claude" }
    var loginStatusArguments: [String] { self == .codex ? ["login", "status"] : ["auth", "status"] }
}

/// Owns the running Codex/Claude process: sandboxed `exec` arguments, timeout and user cancellation.
@MainActor
final class CodexRunner {
    private let service = CodexCLIService()
    private var activeProcess: CodexProcessHandle?
    private(set) var cancelRequested = false

    /// `codex exec` always runs read-only: prompts embed untrusted third-party text (absences, LLM research).
    static func execArguments(outputFile: URL) -> [String] {
        ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--output-last-message", outputFile.path, "-"]
    }

    /// `claude -p` gets web tools only (no shell, no file access) for the same reason; `--safe-mode` keeps the
    /// user's hooks, plugins and MCP servers out of the run. The answer is printed to stdout.
    static let claudePrintArguments = [
        "-p", "--safe-mode", "--no-session-persistence",
        "--tools", "WebSearch,WebFetch", "--allowedTools", "WebSearch,WebFetch",
    ]

    /// Called when a new user operation starts.
    func resetCancellation() {
        cancelRequested = false
    }

    /// Stops the running process; further runs of the same operation fail fast with `.cancelled`.
    func cancel() {
        cancelRequested = true
        activeProcess?.terminate()
    }

    func run(
        executablePath: String,
        arguments: [String],
        standardInput: String?,
        timeout: TimeInterval,
        onChunk: @escaping @MainActor (String) -> Void
    ) async throws -> CodexCommandResult {
        guard !cancelRequested else { throw CodexCLIError.cancelled }
        let handle = CodexProcessHandle()
        activeProcess = handle
        defer { activeProcess = nil }

        // One serial consumer keeps the console in output order (separate Tasks per chunk may reorder).
        let (chunks, continuation) = AsyncStream<String>.makeStream()
        let consumer = Task { @MainActor in
            for await chunk in chunks { onChunk(chunk) }
        }
        defer { continuation.finish() }

        let result = try await service.run(
            executablePath: executablePath,
            arguments: arguments,
            standardInput: standardInput,
            timeout: timeout,
            handle: handle
        ) { chunk in
            continuation.yield(chunk)
        }
        continuation.finish()
        await consumer.value
        return result
    }
}
