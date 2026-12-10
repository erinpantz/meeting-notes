// Optional last step: Claude fixes mis-heard words, names and punctuation in the transcript.
//
// It uses the Claude Code command-line tool already on this Mac (`claude -p`), signed in with
// the user's Claude plan, so there's no API key and no extra cost. Claude gets no tools: it only
// reads the text and returns it. Long transcripts go in chunks. Each chunk's answer is checked
// (same timestamps and speakers, about the same length); a chunk that fails keeps its original
// text, so a transcript is never lost or shortened. Turn off with
// `defaults write com.erin.meetingnotes claudeCleanup -bool false`.

import Foundation

enum ClaudeCleanup {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "claudeCleanup") as? Bool ?? true }

    /// Finds the `claude` command (apps don't get the Terminal's PATH).
    static func claudePath() -> String? {
        let fm = FileManager.default
        if let p = UserDefaults.standard.string(forKey: "claudePath"), fm.isExecutableFile(atPath: p) { return p }
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates = ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude",
                          "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        let nvm = "\(home)/.nvm/versions/node"
        for v in ((try? fm.contentsOfDirectory(atPath: nvm)) ?? []).sorted().reversed() {
            candidates.append("\(nvm)/\(v)/bin/claude")
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    static func instructions(title: String?, people: [String], me: String) -> String {
        var s = """
        You are cleaning up an automatic speech-to-text transcript of a meeting. Output only the cleaned \
        transcript text, with nothing before or after it.

        Rules:
        - Keep every line's "[time] Speaker:" prefix exactly as it is, in the same order. Don't add, merge \
        or remove lines.
        - Fix words that were clearly mis-heard, using the context (for example product names, company \
        names, people's names, technical terms). Fix punctuation and capitalization.
        - Where a sentence was cut in two across lines (the end of one line continues in the next line of \
        the same or the other speaker), you may move the few words at the edge so each line reads as \
        complete sentences. Keep each word with the speaker who most likely said it.
        - Never summarize, shorten, add content or change meaning. Keep filler words like "like" and "you \
        know" unless they are an obvious stutter repeat ("I I I"). If you can't tell what was said, leave \
        the words as they are.
        - "\(me)" is the person recording; "Others" is everyone else on the call.
        """
        if let t = title, !t.isEmpty { s += "\n\nMeeting title: \(t)" }
        if !people.isEmpty { s += "\nInvited: \(people.joined(separator: ", "))" }
        return s
    }

    /// "[12:34] Speaker:" prefixes, in order, for checking an answer.
    static func prefixes(_ text: String) -> [String] {
        text.components(separatedBy: "\n").compactMap { line in
            guard line.hasPrefix("["), let r = line.range(of: ": ") else { return nil }
            return String(line[..<r.upperBound])
        }
    }

    /// Splits the transcript body (lines separated by blank lines) into chunks of about `size` characters.
    static func chunks(_ body: String, size: Int = 7000) -> [String] {
        var out: [String] = [], cur = ""
        for para in body.components(separatedBy: "\n\n") {
            if !cur.isEmpty && cur.count + para.count > size { out.append(cur); cur = "" }
            cur += (cur.isEmpty ? "" : "\n\n") + para
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// Runs one chunk through Claude. Returns nil on any failure.
    static func run(_ claude: String, _ system: String, _ text: String, timeout: TimeInterval = 600) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = ["-p", "--model", "sonnet", "--tools", "", "--strict-mcp-config", "--no-session-persistence",
                       "--system-prompt", system, "--output-format", "text"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ANTHROPIC_API_KEY")  // use the Claude plan sign-in, never a paid API key
        env["CLAUDE_CODE_ENTRYPOINT"] = "meeting-notes"
        p.environment = env
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let writer = DispatchQueue(label: "claude-in")
        writer.async {
            inPipe.fileHandleForWriting.write(("Transcript to clean up:\n\n" + text).data(using: .utf8)!)
            try? inPipe.fileHandleForWriting.close()
        }
        var data = Data()
        let reader = DispatchQueue(label: "claude-out"), done = DispatchSemaphore(value: 0)
        reader.async { data = outPipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0, let s = String(data: data, encoding: .utf8) else { return nil }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Checks Claude kept the structure and didn't drop or add much.
    static func valid(_ original: String, _ cleaned: String) -> Bool {
        guard prefixes(original) == prefixes(cleaned) else { return false }
        let a = Double(original.count), b = Double(cleaned.count)
        return b >= a * 0.85 && b <= a * 1.15
    }

    /// Returns the cleaned body and how many chunks were cleaned, or nil if nothing could be cleaned.
    static func clean(body: String, title: String?, people: [String], me: String,
                      log: ((String) -> Void)? = nil) -> (String, Int, Int)? {
        guard enabled, let claude = claudePath() else { log?("Claude cleanup: no claude command found"); return nil }
        let system = instructions(title: title, people: people, me: me)
        let parts = chunks(body)
        var results = [String?](repeating: nil, count: parts.count)
        let group = DispatchGroup(), lock = NSLock(), limit = DispatchSemaphore(value: 3)
        for (i, part) in parts.enumerated() {
            group.enter()
            DispatchQueue.global().async {
                limit.wait(); defer { limit.signal(); group.leave() }
                var answer: String? = nil
                for attempt in 1...2 {  // one retry
                    if let a = run(claude, system, part), valid(part, a) { answer = a; break }
                    log?("Claude cleanup: chunk \(i + 1) attempt \(attempt) failed the check")
                }
                lock.lock(); results[i] = answer; lock.unlock()
            }
        }
        group.wait()
        let ok = results.compactMap { $0 }.count
        guard ok > 0 else { return nil }
        let merged = zip(parts, results).map { $1 ?? $0 }.joined(separator: "\n\n")
        return (merged, ok, parts.count)
    }
}
