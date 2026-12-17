// Transcript cleanup: turns Whisper's raw output for the two tracks (the Mac's sound and the
// microphone) into clean, labeled lines.
//
// - Repetition loops: Whisper sometimes gets stuck repeating one phrase ("So you can do a lot of
//   things." x 40). Repeats are collapsed to one, and the stretch is marked unreliable.
// - Filler: lines with no words (". . . .") or only "um"/"uh" are dropped.
// - Speaker bleed: with laptop speakers, the mic also hears the other person. Each mic word is
//   checked against the loudness of both tracks: if the mic at that moment is about as loud as
//   the speaker sound would make it, it's bleed. Bleed that the computer-sound track already has
//   is dropped; bleed where that track has nothing usable (silence or a repetition loop) is kept
//   and labeled "Others".
//
// This file has no app or UI code, so it can be compiled into the test runner (Tests/main.swift).

import Foundation
import AVFoundation

/// One segment of Whisper output. The app asks for one token per segment (token-level timing).
struct Segment: Codable {
    var start: Double
    var end: Double
    var text: String
    var no_speech_prob: Double?
}

/// A word with its time, rebuilt from Whisper's tokens.
struct Word {
    var start: Double
    var end: Double
    var text: String       // as Whisper wrote it, usually with a leading space
    var noSpeech: Double
    var key: String        // lowercased letters and digits only; empty for punctuation
    init(start: Double, end: Double, text: String, noSpeech: Double = 0) {
        self.start = start; self.end = end; self.text = text; self.noSpeech = noSpeech
        key = Cleanup.key(text)
    }
}

/// Loudness envelope: RMS per short window, from a 16 kHz mono WAV.
struct Envelope {
    let rms: [Float]
    let step: Double  // seconds per value

    init(wav: URL, window: Int = 320) {  // 320 samples = 20 ms
        var values: [Float] = []
        if let f = try? AVAudioFile(forReading: wav),
           let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(window)) {
            while (try? f.read(into: buf)) != nil, buf.frameLength > 0, let d = buf.floatChannelData?[0] {
                var s: Float = 0
                for i in 0..<Int(buf.frameLength) { s += d[i] * d[i] }
                values.append(sqrt(s / Float(buf.frameLength)))
            }
        }
        rms = values
        step = Double(window) / 16000
    }

    init(rms: [Float], step: Double) { self.rms = rms; self.step = step }

    /// Share of windows loud enough to be speech. Near zero means the track is just silence.
    var activeFraction: Double {
        guard !rms.isEmpty else { return 0 }
        return Double(rms.filter { $0 > 0.01 }.count) / Double(rms.count)
    }

    func index(_ t: Double) -> Int { Int(t / step) }

    func level(from start: Double, to end: Double) -> Float {
        let a = max(0, index(start)), b = min(rms.count, max(a + 1, index(end)))
        guard a < b else { return 0 }
        let slice = rms[a..<b]
        return sqrt(slice.reduce(0) { $0 + $1 * $1 } / Float(slice.count))
    }
}

/// How the mic relates to the speaker sound: the delay and level at which the computer's sound
/// shows up in the mic. Fit per recording, because it depends on the room, volume and Mac.
struct BleedModel {
    enum Label { case silent, bleed, own }
    let sys: [Float], mic: [Float], step: Double
    let lags: [Int]       // mic delay in windows, per block
    let block: Int
    let gain: Float       // mic level / speaker-sound level when only the speakers are heard
    let micGate: Float    // below this the mic is just room noise

    static func percentile(_ v: [Float], _ p: Double) -> Float {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[min(s.count - 1, max(0, Int(Double(s.count - 1) * p)))]
    }

    /// Returns nil when the mic shows no trace of the speaker sound (for example with headphones).
    static func fit(sys sysEnv: Envelope, mic micEnv: Envelope) -> BleedModel? {
        let n = min(sysEnv.rms.count, micEnv.rms.count)
        guard n > 500 else { return nil }
        let sys = Array(sysEnv.rms[0..<n]), mic = Array(micEnv.rms[0..<n])
        let step = sysEnv.step
        let block = Int(60 / step)  // re-fit the delay every minute (the two clocks drift a little)
        let ls = sys.map { log10($0 + 1e-4) }, lm = mic.map { log10($0 + 1e-4) }
        let lagRange = -Int(0.5 / step)...Int(1.0 / step)
        var lags: [Int?] = []
        var b = 0
        while b < n {
            let e = min(n, b + block)
            let idx = (b..<e).filter { sys[$0] > 0.003 }
            var best: (Int, Double)? = nil
            if idx.count >= Int(3 / step) {
                for L in lagRange {
                    var xs: [Double] = [], ys: [Double] = []
                    for i in idx where i + L >= 0 && i + L < n { xs.append(Double(ls[i])); ys.append(Double(lm[i + L])) }
                    let c = pearson(xs, ys)
                    if c > (best?.1 ?? -1) { best = (L, c) }
                }
            }
            lags.append(best.flatMap { $0.1 > 0.25 ? $0.0 : nil })
            b = e
        }
        let good = lags.compactMap { $0 }.sorted()
        guard !good.isEmpty else { return nil }
        let global = good[good.count / 2]
        let blockLags = lags.map { $0 ?? global }
        // Gain: the typical mic/speaker ratio while the speakers are clearly playing.
        var ratios: [Float] = []
        for i in 0..<n where sys[i] > 0.01 {
            let j = i + blockLags[min(blockLags.count - 1, i / block)]
            if j >= 0 && j < n { ratios.append(mic[j] / sys[i]) }
        }
        guard ratios.count > Int(2 / step) else { return nil }
        let gain = percentile(ratios, 0.3)
        let gate = max(0.001, percentile(mic, 0.2) * 3)
        return BleedModel(sys: sys, mic: mic, step: step, lags: blockLags, block: block, gain: gain, micGate: gate)
    }

    static func pearson(_ x: [Double], _ y: [Double]) -> Double {
        let n = Double(x.count)
        guard n > 2 else { return 0 }
        let mx = x.reduce(0, +) / n, my = y.reduce(0, +) / n
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in 0..<x.count { let a = x[i] - mx, b = y[i] - my; sxy += a * b; sxx += a * a; syy += b * b }
        return sxx > 0 && syy > 0 ? sxy / sqrt(sxx * syy) : 0
    }

    /// The speaker sound expected in mic window j (includes ~120 ms of room echo).
    func expected(_ j: Int) -> Float {
        let L = lags[min(lags.count - 1, max(0, j / block))]
        let i = j - L
        let a = max(0, i - 6), b = min(sys.count - 1, i + 1)
        guard a <= b else { return 0 }
        return gain * (sys[a...b].max() ?? 0)
    }

    func label(_ j: Int) -> Label {
        guard j >= 0 && j < mic.count else { return .silent }
        if mic[j] < micGate { return .silent }
        return mic[j] <= 2.5 * expected(j) ? .bleed : .own  // within ~8 dB of the bleed level
    }

    func counts(from start: Double, to end: Double) -> (own: Int, bleed: Int) {
        var own = 0, bleed = 0
        let a = Int(start / step), b = max(a + 1, Int(end / step))
        for j in a..<b {
            switch label(j) { case .own: own += 1; case .bleed: bleed += 1; case .silent: break }
        }
        return (own, bleed)
    }
}

enum Cleanup {
    static func key(_ s: String) -> String {
        String(String.UnicodeScalarView(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    // MARK: Tokens to words

    /// Whisper tokens to words: a token that starts with a space starts a new word; others
    /// (word pieces, punctuation) attach to the word before. Drops [BLANK_AUDIO]-style tags.
    static func words(fromTokens segs: [Segment]) -> [Word] {
        var out: [Word] = []
        for s in segs where !s.text.isEmpty {
            if s.text.hasPrefix(" ") || out.isEmpty {
                out.append(Word(start: s.start, end: s.end, text: s.text, noSpeech: s.no_speech_prob ?? 0))
            } else {
                var w = out.removeLast()
                w.text += s.text; w.end = max(w.end, s.end); w.key = key(w.text)
                out.append(w)
            }
        }
        return out.filter {
            let t = $0.text.trimmingCharacters(in: .whitespaces)
            return !((t.hasPrefix("[") && t.hasSuffix("]")) || (t.hasPrefix("(") && t.hasSuffix(")")) || t.hasPrefix("[_"))
        }
    }

    // MARK: Repetition loops

    /// How many back-to-back copies of a phrase of k words count as a loop.
    static func needed(_ k: Int) -> Int { k == 1 ? 4 : (k <= 3 ? 3 : 2) }

    /// Collapses a phrase repeated back to back into one copy. Returns the words left and the
    /// time spans where Whisper was looping (3+ copies): what it wrote there is unreliable.
    /// A phrase found looping is also dropped if it shows up again within the next 5 minutes.
    static func collapseLoops(_ input: [Word]) -> (words: [Word], loops: [ClosedRange<Double>]) {
        let keyed = input.indices.filter { !input[$0].key.isEmpty }
        let K = keyed.map { input[$0].key }
        var drop = Set<Int>()   // indices into `input`
        var loops: [ClosedRange<Double>] = []
        var loopPhrases: [([String], Double)] = []  // phrase and when it was last seen
        var p = 0
        while p < K.count {
            // A phrase already caught looping shows up again: drop this copy.
            if let (phrase, _) = loopPhrases.first(where: { ph in
                p + ph.0.count <= K.count && Array(K[p..<p + ph.0.count]) == ph.0
                    && input[keyed[p]].start - ph.1 < 300 }) {
                let last = p + phrase.count - 1
                for i in keyed[p]...keyed[last] { drop.insert(i) }
                loops.append(span(input[keyed[p]].start, input[keyed[last]].end))
                if let n = loopPhrases.firstIndex(where: { $0.0 == phrase }) { loopPhrases[n].1 = input[keyed[last]].end }
                p = last + 1
                continue
            }
            var best: (k: Int, r: Int)? = nil
            for k in 1...max(1, min(30, (K.count - p) / 2)) where p + 2 * k <= K.count {
                var r = 1
                while p + (r + 1) * k <= K.count && Array(K[p + r * k..<p + (r + 1) * k]) == Array(K[p..<p + k]) { r += 1 }
                if r >= needed(k), r * k > (best.map { $0.r * $0.k } ?? 0) { best = (k, r) }
            }
            guard let (k, r) = best else { p += 1; continue }
            let phrase = Array(K[p..<p + k])
            var endP = p + r * k  // first keyed index after the repeats
            // A trailing, cut-off copy ("How do you feel abo") goes too.
            var m = 0
            while endP + m < K.count && m < k && K[endP + m] == phrase[m] { m += 1 }
            if m >= 2, endP + m == K.count - 1, m < k, phrase[m].hasPrefix(K[endP + m]) { m += 1 }  // "...feel abo"
            if m >= 2 || (m >= 1 && endP + m == K.count) { endP += m }
            let firstDropped = keyed[p + k]
            let lastDropped = endP < K.count ? keyed[endP] - 1 : input.count - 1
            if firstDropped <= lastDropped { for i in firstDropped...lastDropped { drop.insert(i) } }
            if r >= 3 || k >= 4 {
                loops.append(span(input[keyed[p]].start, input[lastDropped].end))
                if k >= 3 { loopPhrases.append((phrase, input[lastDropped].end)) }
            }
            p = endP
        }
        let kept = input.indices.filter { !drop.contains($0) }.map { input[$0] }
        return (kept, merge(loops))
    }

    /// A time range that never traps: Whisper sometimes gives a later word an end time before
    /// an earlier word's start, and `a...b` with b < a crashes the app.
    static func span(_ a: Double, _ b: Double) -> ClosedRange<Double> { min(a, b)...max(a, b) }

    static func merge(_ r: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        for x in r.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let l = out.last, x.lowerBound <= l.upperBound + 2 { out[out.count - 1] = l.lowerBound...max(l.upperBound, x.upperBound) }
            else { out.append(x) }
        }
        return out
    }

    // MARK: Sentences and filler

    /// Splits words into sentences: after . ? ! or at a pause over 1.5 s.
    static func sentences(_ words: [Word]) -> [[Word]] {
        var out: [[Word]] = [], cur: [Word] = []
        for w in words {
            if let last = cur.last, w.start - last.end > 1.5 { out.append(cur); cur = [] }
            cur.append(w)
            let t = w.text.trimmingCharacters(in: .whitespaces)
            if (t.hasSuffix(".") || t.hasSuffix("?") || t.hasSuffix("!")) && !t.hasSuffix("..") && t.count > 1 || cur.count >= 60 {
                out.append(cur); cur = []
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    static let fillers: Set<String> = ["um", "uh", "umm", "uhm", "hmm", "mm", "mmm", "mhm", "ah", "er", "erm"]
    static let joiners: Set<String> = ["and", "so", "but", "or"]

    /// True for ". . . ." or "And, um . . . Um . . ." (no real words).
    static func isFillerOnly(_ ws: [Word]) -> Bool {
        let keys = ws.map(\.key).filter { !$0.isEmpty }
        if keys.isEmpty { return true }
        return keys.allSatisfy { fillers.contains($0) || joiners.contains($0) } && keys.contains { fillers.contains($0) }
    }

    static func text(_ ws: [Word]) -> String {
        var t = ws.map(\.text).joined().trimmingCharacters(in: .whitespaces)
        // Whisper's ". . . ." pauses become a plain ellipsis.
        t = t.replacingOccurrences(of: #"(\s*\.){3,}"#, with: "…", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }

    static let phantomPhrases: Set<String> = ["thank you", "thanks", "thank you very much", "thanks for watching",
        "thank you for watching", "thank you so much", "you", "bye", "bye bye", "so", "okay", "oh", "hmm", "um",
        "music", "applause", "silence", "subtitles by the amaraorg community", "please subscribe"]
    static func isLikelyPhantom(_ ws: [Word]) -> Bool {
        phantomPhrases.contains(ws.map(\.key).filter { !$0.isEmpty }.joined(separator: " "))
    }

    // MARK: Word timing

    /// Whisper's word times drift across pauses: it often spreads words over a silent stretch.
    /// Each run of words that sits on silence is moved to where its track has sound: a short
    /// run right after speech is the end of that speech ("...can you hear | me okay?"); anything
    /// else belongs to the next sound ("surprised. | So let us do this").
    static func snap(_ words: [Word], to env: Envelope, gate: Float) -> [Word] {
        guard !env.rms.isEmpty else { return words }
        var out = words
        func active(_ a: Double, _ b: Double) -> Bool {
            let i = max(0, min(env.rms.count - 1, env.index(a))), j = min(env.rms.count - 1, max(i, env.index(b)))
            return env.rms[i...j].contains { $0 >= gate }
        }
        let silent = out.map { w in w.key.isEmpty ? nil : !active(w.start, w.start + min(max(w.end - w.start, 0.05), 1.0)) }
        var k = 0
        while k < out.count {
            guard silent[k] == true else { k += 1; continue }
            var e = k  // run of silent words (punctuation-only words ride along)
            while e + 1 < out.count && silent[e + 1] != false { e += 1 }
            let run = Array(k...e).filter { silent[$0] == true }
            let t = out[k].start
            var j = env.index(t)
            let lo = max(0, env.index(t - 10)), hi = min(env.rms.count, env.index(t + 10))
            j = min(j, env.rms.count - 1)
            var back = j; while back > lo && env.rms[back] < gate { back -= 1 }
            var fwd = j; while fwd < hi - 1 && env.rms[fwd] < gate { fwd += 1 }
            let gapStart = Double(back + 1) * env.step, gapEnd = Double(fwd) * env.step
            let hasBack = back > lo || env.rms[back] >= gate, hasFwd = fwd < hi - 1 || (fwd < env.rms.count && env.rms[fwd] >= gate)
            if run.count <= 2 && hasBack && t - gapStart < 1.0 {
                for (n, i) in (k...e).enumerated() {
                    out[i].start = gapStart - 0.12 * Double(e - k + 1 - n); out[i].end = out[i].start + 0.1
                }
            } else if hasFwd {
                for (n, i) in (k...e).enumerated() {
                    out[i].start = gapEnd + 0.25 * Double(n); out[i].end = out[i].start + 0.2
                }
            }
            k = e + 1
        }
        return out
    }

    // MARK: One track

    struct Track {
        var sentences: [[Word]]
        var loops: [ClosedRange<Double>]
    }

    /// Words, loops collapsed, split into sentences, filler and silence hallucinations removed.
    static func track(_ tokens: [Segment], level: Envelope?, gate: Float = 0.002) -> Track {
        var (ws, loops) = collapseLoops(words(fromTokens: tokens))
        if let env = level { ws = snap(ws, to: env, gate: gate) }
        let sents = sentences(ws).filter { s in
            if isFillerOnly(s) { return false }
            let p = s.map(\.noSpeech).max() ?? 0
            if p > 0.8 { return false }
            guard let env = level, !env.rms.isEmpty, let a = s.first?.start, let b = s.last?.end else { return true }
            let l = env.level(from: a, to: b)
            // Whisper's favorite phrases when it hears silence or a chime ("Thank you.", "Bye.", ...).
            if isLikelyPhantom(s), l < 0.02 { return false }
            return !(l < gate && (p > 0.3 || l < gate / 2))
        }
        return Track(sentences: sents, loops: loops)
    }

    // MARK: Two tracks

    struct Line { var speaker: String; var start: Double; var text: String }

    /// Labels and merges the two tracks. `me` is the name for the person at the mic.
    static func twoTrack(system: [Segment], mic: [Segment], systemLevel: Envelope, micLevel: Envelope,
                         me: String, report: ((String) -> Void)? = nil) -> [Line] {
        let model = BleedModel.fit(sys: systemLevel, mic: micLevel)
        report?(model.map { "bleed model: delay \(Int(Double($0.lags.sorted()[$0.lags.count / 2]) * $0.step * 1000)) ms, level \(String(format: "%.1f", 20 * log10(Double(max($0.gain, 1e-6))))) dB, mic gate \(String(format: "%.4f", $0.micGate))" } ?? "bleed model: none (no speaker sound in the mic)")
        let sysT = track(system, level: systemLevel, gate: 0.001)
        let micT = track(mic, level: micLevel, gate: max(0.0015, model?.micGate ?? 0))
        report?("loops: others \(sysT.loops.map { "\(Int($0.lowerBound))-\(Int($0.upperBound))s" }), mic \(micT.loops.map { "\(Int($0.lowerBound))-\(Int($0.upperBound))s" })")

        var pieces: [(String, [Word])] = sysT.sentences.map { ("Others", $0) }
        let sysWords = sysT.sentences.flatMap { $0 }

        func inLoop(_ a: Double, _ b: Double) -> Bool { sysT.loops.contains { $0.lowerBound < b && $0.upperBound > a } }
        /// Share of a span covered by usable text from the computer's sound.
        func sysCoverage(_ a: Double, _ b: Double) -> Double {
            guard b > a else { return 0 }
            var covered = 0.0
            for s in sysT.sentences {
                guard let s0 = s.first?.start, let s1 = s.last?.end else { continue }
                covered += max(0, min(b, s1) - max(a, s0))
            }
            return min(1, covered / (b - a))
        }

        let sk = sysWords.filter { !$0.key.isEmpty }
        var relabeled: [ClosedRange<Double>] = []
        for sent in micT.sentences {
            // 1. Text: mic words that repeat the other person's words at about the same time
            //    are speaker bleed. 3+ words in a row anywhere in the sentence; 2 at its start or
            //    end (Whisper's timing often tucks their first or last words into your sentence);
            //    a one-word sentence only if they said that word within a second.
            let ws = sent.filter { !$0.key.isEmpty }
            var bleed = [Bool](repeating: false, count: ws.count)
            var i = 0
            while i < ws.count {
                var best = 0, bestDt = 99.0
                for j in sk.indices where sk[j].key == ws[i].key && abs(sk[j].start - ws[i].start) < 6 {
                    var L = 0
                    while i + L < ws.count && j + L < sk.count && sk[j + L].key == ws[i + L].key { L += 1 }
                    if L > best || (L == best && abs(sk[j].start - ws[i].start) < bestDt) { best = L; bestDt = abs(sk[j].start - ws[i].start) }
                }
                let edge = i == 0 || i + best == ws.count
                // A single stray word at the start or end of your sentence ("friend oh my goodness"):
                // only a longer word they said within a second, and only if the audio doesn't say it's you.
                var strayWord = false
                if best == 1 && edge && ws.count > 1 && bestDt < 1.0 && ws[i].key.count >= 4, let model {
                    let c = model.counts(from: ws[i].start - 0.05, to: ws[i].end + 0.05)
                    strayWord = c.own <= c.bleed
                }
                if best >= 3 || (best == 2 && edge && bestDt < 1.5) || (best == 1 && ws.count == 1 && bestDt < 1.5) || strayWord {
                    for k in i..<i + best { bleed[k] = true }
                    i += best
                } else { i += 1 }
            }
            for k in ws.indices where !bleed[k] && k > 0 && k < ws.count - 1 && bleed[k - 1] && bleed[k + 1] { bleed[k] = true }
            if bleed.contains(true) { report?("drop (bleed, already in Others): \(text(zip(ws, bleed).filter { $0.1 }.map(\.0)))") }

            // 2. What's left, in runs. Audio decides if a run is the other person that the
            //    Others track missed (it was looping or silent there): then it's labeled Others.
            var runs: [[Word]] = [], cur: [Word] = [], wi = 0
            for w in sent {
                if w.key.isEmpty { if !cur.isEmpty { cur.append(w) }; continue }
                if bleed[wi] { if !cur.isEmpty { runs.append(cur); cur = [] } } else { cur.append(w) }
                wi += 1
            }
            if !cur.isEmpty { runs.append(cur) }
            for run in runs {
                guard let a = run.first?.start, let b = run.last?.end else { continue }
                let n = run.filter { !$0.key.isEmpty }.count
                if let model, n >= 3 {
                    let c = model.counts(from: a, to: max(b, a + 1))
                    let frac = c.bleed + c.own > 0 ? Double(c.bleed) / Double(c.bleed + c.own) : 0
                    let cover = sysCoverage(a, max(b, a + 1))
                    report?(String(format: "  mic run %.1f-%.1fs bleed %.2f cover %.2f: ", a, b, frac, cover) + text(run))
                    if inLoop(a, b) || cover < 0.3 {
                        if frac >= 0.3 {
                            // Mixed stretch: split it word by word by the audio.
                            for (isBleed, part) in splitByAudio(run, model) {
                                if isBleed && part.filter({ !$0.key.isEmpty }).count >= 2 {
                                    report?("relabel as Others (bleed the Others track missed): \(text(part))")
                                    pieces.append(("Others", part))
                                    if let p0 = part.first?.start, let p1 = part.last?.end { relabeled.append(span(p0, p1)) }
                                } else {
                                    pieces.append((me, part))
                                }
                            }
                            continue
                        }
                    } else if frac >= 0.75 {
                        // Only the speakers are heard here and the Others track has this stretch:
                        // the mic misheard the bleed.
                        report?("drop (bleed, misheard): \(text(run))"); continue
                    }
                }
                pieces.append((me, run))
            }
        }

        // Where the mic supplied the other person's real words during an Others loop, the one
        // copy of the loop phrase that was kept goes too.
        for loop in sysT.loops where relabeled.contains(where: { $0.overlaps(loop) }) {
            pieces.removeAll { p in
                p.0 == "Others" && p.1.first.map { loop.contains($0.start) } == true
                    && !relabeled.contains { r in p.1.first.map { r.contains($0.start) } == true }
            }
        }
        pieces.sort { ($0.1.first?.start ?? 0) < ($1.1.first?.start ?? 0) }
        // Long sentences are cut into short stretches, so the two sides interleave in the order
        // they were actually said (a 20-second sentence would otherwise jump ahead of everything
        // the other person said during it).
        let short = pieces.flatMap { p in chunks(p.1).map { (p.0, $0) } }
            .sorted { ($0.1.first?.start ?? 0) < ($1.1.first?.start ?? 0) }
        var moved = 0
        let lines = turns(short.compactMap { p in
            guard let a = p.1.first?.start, let b = p.1.last?.end, !text(p.1).isEmpty else { return nil }
            return (p.0, a, b, p.1)
        }, moved: &moved)
        report?("order: \(short.count) stretches, \(moved) words moved more than 3 s from their time")
        return lines
    }

    /// Splits a run of words into stretches of about 3-6 seconds, at punctuation when possible.
    static func chunks(_ ws: [Word]) -> [[Word]] {
        var out: [[Word]] = [], cur: [Word] = []
        for w in ws {
            if let f = cur.first, let l = cur.last {
                let dur = w.end - f.start
                let t = l.text.trimmingCharacters(in: .whitespaces)
                let atPunct = t.hasSuffix(",") || t.hasSuffix(".") || t.hasSuffix("?") || t.hasSuffix("!") || t.hasSuffix(";")
                if (dur > 3 && atPunct) || dur > 6 || w.start - l.end > 0.8 { out.append(cur); cur = [] }
            }
            cur.append(w)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// Builds readable turns from time-ordered pieces. A short interjection from the other side
    /// ("Okay.", "Yeah, totally.") that lands in the middle of someone's turn is moved to just
    /// after it, instead of chopping that turn into short alternating lines.
    static func turns(_ pieces: [(String, Double, Double, [Word])], moved: inout Int) -> [Line] {
        var lines: [Line] = []
        var lastEnd = 0.0, latestStart = 0.0
        var movedWords = 0
        func add(_ who: String, _ a: Double, _ b: Double, _ ws: [Word]) {
            let t = text(ws)
            if a < latestStart - 3 { movedWords += ws.filter { !$0.key.isEmpty }.count }
            latestStart = max(latestStart, a)
            if let last = lines.last, last.speaker == who, a - lastEnd < 90 {
                lines[lines.count - 1].text += " " + t
            } else {
                lines.append(Line(speaker: who, start: a, text: t))
            }
            lastEnd = max(lastEnd, b)
        }
        var pending: [(String, Double, Double, [Word])] = []  // interjections waiting for the turn to end
        func flush() { for p in pending { add(p.0, p.1, p.2, p.3) }; pending = [] }
        for (idx, p) in pieces.enumerated() {
            // An interjection waits at most 3 seconds: past that, it goes in where it was said.
            if let first = pending.first, p.1 > first.2 + 3 { flush() }
            let n = p.3.filter { !$0.key.isEmpty }.count
            if let last = lines.last, last.speaker != p.0, n <= 3, p.2 - p.1 < 2 {
                // Short, and the current turn is still going, or its sentence is unfinished and
                // carries on right after ("I don't | I know. | know why...").
                let unfinished = !(last.text.hasSuffix(".") || last.text.hasSuffix("?") || last.text.hasSuffix("!"))
                let resumes = pieces[(idx + 1)...].first { $0.0 == last.speaker }.map { $0.1 - p.2 < 1.5 } ?? false
                if p.1 < lastEnd + 0.3 || (unfinished && resumes) { pending.append(p); continue }
            }
            if let last = lines.last, last.speaker == p.0, !pending.isEmpty, p.1 - lastEnd < 1.5 {
                add(p.0, p.1, p.2, p.3); continue  // the same turn continues; the interjection still waits
            }
            flush()
            add(p.0, p.1, p.2, p.3)
        }
        flush()
        moved = movedWords
        // A line that continues the previous line's unfinished sentence keeps its lowercase start.
        return lines.enumerated().map { i, l in
            let prev = i > 0 ? lines[i - 1].text : "."
            let ended = prev.hasSuffix(".") || prev.hasSuffix("?") || prev.hasSuffix("!") || prev.hasSuffix("…")
            return Line(speaker: l.speaker, start: l.start, text: tidyCase(l.text, capitalizeStart: ended))
        }
    }

    /// Capitalizes sentence starts and "I" ("i'm" -> "I'm"); Whisper sometimes writes a stretch in lowercase.
    static func tidyCase(_ t: String, capitalizeStart: Bool = true) -> String {
        var out = t.replacingOccurrences(of: #"\bi('m|'ve|'ll|'d)?\b"#, with: "I$1", options: .regularExpression)
        var cap = capitalizeStart
        var chars = Array(out)
        for i in chars.indices {
            let c = chars[i]
            if cap, c.isLetter, i == 0 || chars[i - 1].isWhitespace { chars[i] = Character(c.uppercased()); cap = false }
            else if c.isLetter || c.isNumber { cap = false }
            if c == "." || c == "?" || c == "!" { cap = true }
        }
        out = String(chars)
        return out
    }

    /// Splits a run of mic words into stretches of your voice and of speaker bleed, by the audio.
    /// One- or two-word flips between stretches with the same label are treated as timing noise.
    static func splitByAudio(_ run: [Word], _ model: BleedModel) -> [(Bool, [Word])] {
        var labels: [Bool?] = run.map { w in
            if w.key.isEmpty { return nil }
            let c = model.counts(from: w.start - 0.1, to: max(w.end, w.start + 0.2) + 0.1)
            return c.own + c.bleed == 0 ? nil : c.bleed >= c.own
        }
        for i in labels.indices where labels[i] == nil {  // punctuation and silent words join a neighbor
            labels[i] = (i > 0 ? labels[i - 1] : nil) ?? labels[(i + 1)...].first { $0 != nil } ?? false
        }
        var parts: [(Bool, [Word])] = []
        for (w, l) in zip(run, labels) {
            if let last = parts.last, last.0 == l! { parts[parts.count - 1].1.append(w) } else { parts.append((l!, [w])) }
        }
        var changed = true
        while changed {
            changed = false
            for i in parts.indices where i > 0 && i < parts.count - 1 && parts[i - 1].0 == parts[i + 1].0
                && parts[i].1.filter({ !$0.key.isEmpty }).count <= 2 {
                parts[i - 1].1 += parts[i].1 + parts[i + 1].1
                parts.remove(at: i + 1); parts.remove(at: i); changed = true; break
            }
        }
        return parts
    }

    /// One track, no speaker labels (an imported file).
    static func oneTrack(_ tokens: [Segment]) -> [Line] {
        var lines: [Line] = []
        for s in track(tokens, level: nil).sentences {
            guard let st = s.first?.start else { continue }
            let t = text(s)
            if let last = lines.last, st - last.start < 90, lines.count > 0 { lines[lines.count - 1].text += " " + t }
            else { lines.append(Line(speaker: "", start: st, text: t)) }
        }
        return lines
    }
}
