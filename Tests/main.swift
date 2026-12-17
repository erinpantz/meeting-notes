// Test runner for Sources/Cleanup.swift (no app code needed).
//   ./Tests/run.sh                       checks the cleanup rules
//   ./Tests/run.sh replay <transcript>   re-cleans an old transcript's text (no audio needed):
//                                        repeat loops, filler and text-matched speaker bleed
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    print((ok ? "ok    " : "FAIL  ") + name + (ok ? "" : "  " + detail()))
    if !ok { failures += 1 }
}
/// Fake Whisper tokens for a sentence: one word per token, 0.3 s apart.
func tokens(_ text: String, at t0: Double, step: Double = 0.3) -> [Segment] {
    text.split(separator: " ").enumerated().map { i, w in
        Segment(start: t0 + Double(i) * step, end: t0 + Double(i + 1) * step, text: " " + w, no_speech_prob: 0.01)
    }
}

let args = CommandLine.arguments
if args.count >= 3, args[1] == "replay" {
    // Rebuild per-speaker token streams from "[mm:ss] Speaker: text" lines.
    let raw = try String(contentsOfFile: args[2], encoding: .utf8)
    let body = raw.components(separatedBy: "\n---\n").last ?? raw
    var lines: [(Double, String, String)] = []
    let re = try NSRegularExpression(pattern: #"^\[(?:(\d+):)?(\d+):(\d+)\] ([^:]+): (.*)$"#)
    for l in body.components(separatedBy: "\n") {
        let ns = l as NSString
        guard let m = re.firstMatch(in: l, range: NSRange(location: 0, length: ns.length)) else { continue }
        func g(_ i: Int) -> String { m.range(at: i).location == NSNotFound ? "0" : ns.substring(with: m.range(at: i)) }
        lines.append((Double(g(1))! * 3600 + Double(g(2))! * 60 + Double(g(3))!, g(4), g(5)))
    }
    var streams: [String: [Segment]] = [:]
    for (i, (t, who, text)) in lines.enumerated() {
        let next = lines[(i + 1)...].first { $0.1 == who }?.0 ?? t + 60
        let n = max(1, text.split(separator: " ").count)
        streams[who, default: []] += tokens(text, at: t, step: min(0.4, max(0.05, (next - t) / Double(n))))
    }
    let me = streams.keys.first { $0 != "Others" } ?? "Erin"
    let empty = Envelope(rms: [], step: 0.02)
    let out = Cleanup.twoTrack(system: streams["Others"] ?? [], mic: streams[me] ?? [], systemLevel: empty, micLevel: empty,
                               me: me, report: { print("  " + $0) })
    print("\n---\n")
    for l in out { print("[\(Int(l.start) / 60):\(String(format: "%02d", Int(l.start) % 60))] \(l.speaker): \(l.text)\n") }
    exit(0)
}

// Repetition loops
do {
    let loop = Array(repeating: "So you can do a lot of things.", count: 9).joined(separator: " ")
    let w = Cleanup.collapseLoops(Cleanup.words(fromTokens: tokens(loop, at: 0))).words
    check("loop collapsed to one copy", Cleanup.text(w) == "So you can do a lot of things.", Cleanup.text(w))
    let cut = "How do you feel about that? How do you feel about that? How do you feel abo"
    let w2 = Cleanup.collapseLoops(Cleanup.words(fromTokens: tokens(cut, at: 0))).words
    check("cut-off last copy dropped", Cleanup.text(w2) == "How do you feel about that?", Cleanup.text(w2))
    let real = "I want to I want to push the envelope. Thank you. Thank you. No no no."
    let w3 = Cleanup.collapseLoops(Cleanup.words(fromTokens: tokens(real, at: 0))).words
    check("normal repeats kept", Cleanup.text(w3) == real, Cleanup.text(w3))
    let again = loop + " Then something else. So you can do a lot of things. And more."
    let r4 = Cleanup.collapseLoops(Cleanup.words(fromTokens: tokens(again, at: 0)))
    check("loop phrase dropped when it comes back", Cleanup.text(r4.words) == "So you can do a lot of things. Then something else. And more.", Cleanup.text(r4.words))
    check("loop span reported", !r4.loops.isEmpty)
}

// Filler
do {
    func filler(_ t: String) -> Bool { Cleanup.isFillerOnly(Cleanup.words(fromTokens: tokens(t, at: 0))) }
    check("dots are filler", filler(". . . . . . . . ."))
    check("um-only is filler", filler("And, um . . . Um . . . Mm."))
    check("yeah is not filler", !filler("Yeah."))
    check("ellipsis tidied", Cleanup.text(Cleanup.words(fromTokens: tokens("Um . . . So, I've been", at: 0))) == "Um… So, I've been")
}

// Speaker bleed by text (no audio)
do {
    let none = Envelope(rms: [], step: 0.02)
    let sys = tokens("So let's do this. If you could give me some feedback on the UI.", at: 10)
    let mic = tokens("Yeah that makes sense. So let's do this. If you could give me some feedback", at: 9)
    let lines = Cleanup.twoTrack(system: sys, mic: mic, systemLevel: none, micLevel: none, me: "Erin")
    let erin = lines.filter { $0.speaker == "Erin" }.map(\.text).joined(separator: " ")
    check("echoed words dropped from Erin", erin == "Yeah that makes sense.", erin)
    let mic2 = tokens("Thank you so much.", at: 8)
    let sys2 = tokens("Thank you too.", at: 10.5)
    let l2 = Cleanup.twoTrack(system: sys2, mic: mic2, systemLevel: none, micLevel: none, me: "Erin")
    check("Erin's own words kept", l2.contains { $0.speaker == "Erin" && $0.text == "Thank you so much." }, "\(l2)")
}

// Speaker bleed by audio: Others track looped, mic holds their real words.
do {
    let step = 0.02, n = Int(40 / step)
    var sysR = [Float](repeating: 0, count: n), micR = [Float](repeating: 0.001, count: n)
    for i in 0..<n {
        let t = Double(i) * step
        let talking = sin(t * 9) > -0.3  // syllable-ish on/off
        if t >= 2 && t < 20 && talking { sysR[i] = Float(0.05 + 0.05 * abs(sin(t * 23))) }  // they talk 2-20 s
        if i >= 4 { micR[i] = max(micR[i], sysR[i - 4] * 0.2) }            // bleed 80 ms late, -14 dB
        if t >= 22 && t < 30 && talking { micR[i] = 0.15 }                 // Erin talks 22-30 s
    }
    let sysEnv = Envelope(rms: sysR, step: step), micEnv = Envelope(rms: micR, step: step)
    var sys = tokens("Great so tell me about yourself.", at: 2.2)
    for k in 0..<12 { sys += tokens("And then we have two, ends of the spectrum.", at: 5 + Double(k) * 1.2, step: 0.13) }
    let mic = tokens("Our team is eleven people and we pay livable salaries with equity on top.", at: 6, step: 0.8)
        + tokens("That makes sense, I appreciate you being upfront.", at: 22.5, step: 0.8)
    let lines = Cleanup.twoTrack(system: sys, mic: mic, systemLevel: sysEnv, micLevel: micEnv, me: "Erin", report: { print("      " + $0) })
    check("missed words relabeled Others", lines.contains { $0.speaker == "Others" && $0.text.contains("livable salaries") }, "\(lines)")
    check("Erin's line stays Erin", lines.contains { $0.speaker == "Erin" && $0.text.contains("appreciate") }, "\(lines)")
    check("loop phrase removed", !lines.contains { $0.text.contains("spectrum") }, "\(lines)")
}

// Turns and tidying
do {
    func piece(_ who: String, _ t: String, _ a: Double, _ step: Double = 0.3) -> (String, Double, Double, [Word]) {
        let w = Cleanup.words(fromTokens: tokens(t, at: a, step: step)); return (who, w.first!.start, w.last!.end, w)
    }
    var mv = 0
    let l = Cleanup.turns([piece("Others", "Are you becoming", 10), piece("Erin", "Oh, okay.", 11),
                           piece("Others", "a developer now?", 11.5), piece("Erin", "No, I could never be a developer.", 14)], moved: &mv)
    check("short interjection waits for the turn to end",
          l.map(\.speaker) == ["Others", "Erin"] && l[0].text == "Are you becoming a developer now?" && l[1].text.hasPrefix("Oh, okay."), "\(l)")
    check("case tidied", Cleanup.tidyCase("oh man i'm busy. so i left. visit aby.one now") == "Oh man I'm busy. So I left. Visit aby.one now",
          Cleanup.tidyCase("oh man i'm busy. so i left. visit aby.one now"))
}

check("time span with end before start does not crash", Cleanup.span(5.2, 4.9) == 4.9...5.2)

print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
exit(failures == 0 ? 0 : 1)
