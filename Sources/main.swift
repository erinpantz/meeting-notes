// Meeting Recorder: a small menu bar app that records a call (your mic + the
// sound coming out of your Mac), transcribes it locally with the Whisper engine
// that ships inside Vibe, and saves a plain-text transcript to a folder
// (normally Google Drive > My Drive > Meeting Notes).

import AppKit
import AVFoundation
import CoreAudio
import EventKit
import ServiceManagement
import UserNotifications

// MARK: - Settings

enum Settings {
    static let d = UserDefaults.standard

    static var speakerName: String {
        get { d.string(forKey: "speakerName") ?? "Erin" }
        set { d.set(newValue, forKey: "speakerName") }
    }

    /// Where transcripts go. Defaults to Google Drive's "Meeting Notes" folder
    /// when Google Drive for desktop is installed, otherwise ~/Documents/Meeting Notes.
    static var testOverrideFolder: URL?  // used by --test-transcribe; never saved
    static var outputFolder: URL {
        get {
            if let t = testOverrideFolder { return t }
            if let p = d.string(forKey: "outputFolder") { return URL(fileURLWithPath: p) }
            return defaultOutputFolder()
        }
        set { d.set(newValue.path, forKey: "outputFolder") }
    }

    static func googleDriveFolder() -> URL? {
        let cloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/CloudStorage")
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: cloud.path) else { return nil }
        for item in items.sorted() where item.hasPrefix("GoogleDrive-") && item.contains("@") {
            let myDrive = cloud.appendingPathComponent(item).appendingPathComponent("My Drive")
            if FileManager.default.fileExists(atPath: myDrive.path) { return myDrive }
        }
        return nil
    }

    static func defaultOutputFolder() -> URL {
        if let drive = googleDriveFolder() { return drive.appendingPathComponent("Meeting Notes") }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Meeting Notes")
    }

    static let vibeApp = URL(fileURLWithPath: "/Applications/vibe.app/Contents/MacOS")
    static var sonaPath: String { vibeApp.appendingPathComponent("sona").path }
    static var ffmpegPath: String { vibeApp.appendingPathComponent("ffmpeg").path }
    static var modelPath: String {
        if let m = d.string(forKey: "modelPath") { return m }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/github.com.thewh1teagle.vibe")
        let preferred = dir.appendingPathComponent("ggml-large-v3-turbo.bin")
        if FileManager.default.fileExists(atPath: preferred.path) { return preferred.path }
        let any = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
            .filter { $0.hasSuffix(".bin") }.sorted().last
        return dir.appendingPathComponent(any ?? "ggml-large-v3-turbo.bin").path
    }

    static var workFolder: URL {
        let u = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Meeting Recorder")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}

// MARK: - Errors

struct AppError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw AppError("\(what) failed (code \(status))") }
}

// MARK: - Audio file writer (writes on a background queue, compressed AAC in CAF)

final class AudioFileWriter {
    private let file: AVAudioFile
    private let queue: DispatchQueue
    private(set) var framesWritten: Int64 = 0

    init(url: URL, format: AVAudioFormat, label: String) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: min(format.channelCount, 2),
            AVEncoderBitRateKey: format.channelCount > 1 ? 128_000 : 96_000,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
        queue = DispatchQueue(label: "writer.\(label)")
        _ = file
    }

    /// Copies the buffer so the caller's memory can be reused right away.
    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let target = file.processingFormat
        let copy: AVAudioPCMBuffer?
        if buffer.format == target {
            copy = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: buffer.frameLength)
            if let copy = copy {
                copy.frameLength = buffer.frameLength
                let chans = Int(target.channelCount)
                for c in 0..<chans {
                    if let src = buffer.floatChannelData?[c], let dst = copy.floatChannelData?[c] {
                        dst.update(from: src, count: Int(buffer.frameLength))
                    }
                }
            }
        } else {
            copy = convert(buffer, to: target)
        }
        guard let out = copy else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            do { try self.file.write(from: out); self.framesWritten += Int64(out.frameLength) }
            catch { NSLog("write failed: \(error)") }
        }
    }

    private var converter: AVAudioConverter?
    private func convert(_ buffer: AVAudioPCMBuffer, to target: AVAudioFormat) -> AVAudioPCMBuffer? {
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let conv = converter,
              let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: buffer.frameLength) else { return nil }
        do { try conv.convert(to: out, from: buffer) } catch { return nil }
        return out
    }

    func finish() {
        queue.sync {}  // drain pending writes; AVAudioFile closes when released
    }
}

// MARK: - System audio capture (Core Audio process tap, macOS 14.2+)

final class SystemAudioRecorder {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var writer: AudioFileWriter?
    private let ioQueue = DispatchQueue(label: "system-audio-io", qos: .userInitiated)

    func start(to url: URL) throws {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.muteBehavior = .unmuted
        desc.isPrivate = true
        desc.name = "Meeting Recorder"
        try check(AudioHardwareCreateProcessTap(desc, &tapID), "Creating the system audio tap")

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Meeting Recorder Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                  "Creating the recording device")

        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd), "Reading the tap format")
        guard let format = AVAudioFormat(streamDescription: &asbd) else {
            throw AppError("Unsupported system audio format")
        }

        let writer = try AudioFileWriter(url: url, format: format, label: "system")
        self.writer = writer
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { _, inInput, _, _, _ in
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inInput, deallocator: nil) else { return }
            writer.append(buf)
        }, "Starting system audio capture")
        try check(AudioDeviceStart(aggregateID, procID), "Starting system audio capture")
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(aggregateID, p)
                AudioDeviceDestroyIOProcID(aggregateID, p)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        ioQueue.sync {}
        writer?.finish()
        writer = nil
    }

    static func defaultOutputDeviceUID() throws -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID),
                  "Finding the speakers")
        addr.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try check(AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &uid), "Reading the speaker id")
        guard let s = uid?.takeRetainedValue() as String? else { throw AppError("No speaker id") }
        return s
    }
}

// MARK: - Microphone capture

final class MicRecorder {
    private let engine = AVAudioEngine()
    private var writer: AudioFileWriter?

    func start(to url: URL) throws {
        let input = engine.inputNode
        // Note: macOS echo cancellation (voice processing) is NOT used: it silences the
        // system-audio tap. Speaker echo is removed from the text afterwards instead.
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AppError("No microphone found") }
        // Store mono: the first mic channel is all we need.
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                       channels: 1, interleaved: false) else { throw AppError("Mic format") }
        let writer = try AudioFileWriter(url: url, format: mono, label: "mic")
        self.writer = writer
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            if buffer.format.channelCount == 1 && buffer.format.commonFormat == .pcmFormatFloat32 && !buffer.format.isInterleaved {
                writer.append(buffer)
            } else if let m = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
                      let src = buffer.floatChannelData?[0], let dst = m.floatChannelData?[0] {
                m.frameLength = buffer.frameLength
                dst.update(from: src, count: Int(buffer.frameLength))
                writer.append(m)
            }
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        writer?.finish()
        writer = nil
    }
}

// MARK: - Shell helper

@discardableResult
func run(_ path: String, _ args: [String], env: [String: String] = [:]) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    var e = ProcessInfo.processInfo.environment
    env.forEach { e[$0.key] = $0.value }
    p.environment = e
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    try p.run()
    let o = out.fileHandleForReading.readDataToEndOfFile()
    let er = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        let msg = String(data: er, encoding: .utf8) ?? ""
        throw AppError("\((path as NSString).lastPathComponent) failed: \(msg.suffix(400))")
    }
    return String(data: o, encoding: .utf8) ?? ""
}

// MARK: - Audio preparation

/// Turns any input file into 16 kHz mono 16-bit WAV (what Whisper wants).
func toWhisperWav(_ input: URL, _ output: URL) throws {
    try run(Settings.ffmpegPath, ["-nostdin", "-loglevel", "error", "-y", "-i", input.path,
                                  "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
                                  "-map_metadata", "-1", "-fflags", "+bitexact", output.path])
}

/// Mixes two 16 kHz mono WAVs into one.
func mixWavs(_ a: URL, _ b: URL, _ output: URL) throws {
    try run(Settings.ffmpegPath, ["-nostdin", "-loglevel", "error", "-y", "-i", a.path, "-i", b.path,
                                  "-filter_complex", "[0:a][1:a]amix=inputs=2:duration=longest:normalize=0,alimiter=limit=0.95",
                                  "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
                                  "-map_metadata", "-1", "-fflags", "+bitexact", output.path])
}

/// Loudness envelope: RMS per 100 ms window, from a 16 kHz mono WAV.
struct Envelope {
    let rms: [Float]  // one value per 100 ms
    init(wav: URL) {
        var values: [Float] = []
        if let f = try? AVAudioFile(forReading: wav),
           let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 1600) {
            while (try? f.read(into: buf)) != nil, buf.frameLength > 0, let d = buf.floatChannelData?[0] {
                var s: Float = 0
                for i in 0..<Int(buf.frameLength) { s += d[i] * d[i] }
                values.append(sqrt(s / Float(buf.frameLength)))
            }
        }
        rms = values
    }
    func level(from start: Double, to end: Double) -> Float {
        let a = max(0, Int(start * 10)), b = min(rms.count, max(a + 1, Int(end * 10)))
        guard a < b else { return 0 }
        let slice = rms[a..<b]
        return sqrt(slice.reduce(0) { $0 + $1 * $1 } / Float(slice.count))
    }
}

// MARK: - Transcription (Vibe's bundled "sona" whisper.cpp server)

struct Segment: Decodable { let start: Double; let end: Double; let text: String; let no_speech_prob: Double? }
struct TranscriptResponse: Decodable { let text: String; let segments: [Segment] }

enum Transcriber {
    static func transcribe(_ wav: URL) async throws -> [Segment] {
        try await transcribe([wav])[0]
    }

    static func transcribe(_ wavs: [URL]) async throws -> [[Segment]] {
        guard FileManager.default.isExecutableFile(atPath: Settings.sonaPath) else {
            throw AppError("Vibe isn't in your Applications folder, so there is no transcription engine.")
        }
        guard FileManager.default.fileExists(atPath: Settings.modelPath) else {
            throw AppError("No Whisper model found. Open Vibe once and download a model.")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Settings.sonaPath)
        p.arguments = ["serve", "--port", "0"]
        var env = ProcessInfo.processInfo.environment
        env["SONA_FFMPEG_PATH"] = Settings.ffmpegPath
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = Pipe()  // sona exits when we go away
        try p.run()
        defer { p.terminate() }

        // First stdout line is {"port": N, "status": "ready", ...}
        let port: Int = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                var data = Data()
                let h = out.fileHandleForReading
                while true {
                    let chunk = h.availableData
                    if chunk.isEmpty { cont.resume(throwing: AppError("Transcription engine did not start")); return }
                    data.append(chunk)
                    if let nl = data.firstIndex(of: 10) {
                        let line = data[..<nl]
                        if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                           let port = obj["port"] as? Int {
                            cont.resume(returning: port)
                        } else {
                            cont.resume(throwing: AppError("Unexpected engine output"))
                        }
                        return
                    }
                }
            }
        }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6 * 3600
        config.timeoutIntervalForResource = 6 * 3600
        let session = URLSession(configuration: config)

        var load = URLRequest(url: base.appendingPathComponent("v1/models/load"))
        load.httpMethod = "POST"
        load.setValue("application/json", forHTTPHeaderField: "Content-Type")
        load.httpBody = try JSONSerialization.data(withJSONObject: ["path": Settings.modelPath])
        let (_, loadResp) = try await session.data(for: load)
        guard (loadResp as? HTTPURLResponse)?.statusCode == 200 else { throw AppError("Could not load the Whisper model") }

        var results: [[Segment]] = []
        for wav in wavs {
            // Build a multipart body on disk (recordings can be hundreds of MB).
            let boundary = "MeetingRecorder-\(UUID().uuidString)"
            let bodyURL = Settings.workFolder.appendingPathComponent("upload-\(UUID().uuidString).tmp")
            FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: bodyURL) }
            let fh = try FileHandle(forWritingTo: bodyURL)
            func field(_ name: String, _ value: String) {
                fh.write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
            }
            field("response_format", "verbose_json")
            field("language", "en")
            fh.write("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
            let src = try FileHandle(forReadingFrom: wav)
            while true {
                let chunk = src.readData(ofLength: 8 << 20)
                if chunk.isEmpty { break }
                fh.write(chunk)
            }
            try src.close()
            fh.write("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
            try fh.close()

            var req = URLRequest(url: base.appendingPathComponent("v1/audio/transcriptions"))
            req.httpMethod = "POST"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let (data, resp) = try await session.upload(for: req, fromFile: bodyURL)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw AppError("Transcription failed: \(String(data: data, encoding: .utf8) ?? "")")
            }
    results.append(try JSONDecoder().decode(TranscriptResponse.self, from: data).segments)
        }
        return results
    }
}

// MARK: - Calendar lookup (macOS Calendar app, which can include Google accounts)

struct MeetingInfo { var title: String?; var participants: [String] = []; var start: Date? = nil; var end: Date? = nil }

enum CalendarLookup {
    static func log(_ msg: String) {
        let url = Settings.workFolder.appendingPathComponent("calendar-log.txt")
        let line = "\(Date()) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    static func requestAccess() async -> Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .fullAccess { return true }
        if status == .denied || status == .restricted || status == .writeOnly {
            log("calendar access not allowed (status \(status.rawValue))"); return false
        }
        let ok = (try? await EKEventStore().requestFullAccessToEvents()) ?? false
        log("asked for calendar access: \(ok)")
        return ok
    }

    /// Every timed event that overlaps the recording, best match first.
    static func candidates(from start: Date, to end: Date) async -> [MeetingInfo] {
        guard await requestAccess() else { return [] }
        // A fresh store each time, so newly granted access and newly synced events are seen.
        let store = EKEventStore()
        store.refreshSourcesIfNecessary()
        let pred = store.predicateForEvents(withStart: start.addingTimeInterval(-15 * 60),
                                            end: end.addingTimeInterval(5 * 60), calendars: nil)
        func overlap(_ e: EKEvent) -> TimeInterval {
            max(0, min(e.endDate, end).timeIntervalSince(max(e.startDate, start)))
        }
        // Count a recording started just before a meeting as overlapping it.
        let events = store.events(matching: pred)
            .filter { !$0.isAllDay && $0.status != .canceled && (overlap($0) > 0 || abs($0.startDate.timeIntervalSince(start)) < 10 * 60) }
        log("events near \(start): " + events.map { $0.title ?? "?" }.joined(separator: " | "))
        var seen = Set<String>()
        return events.sorted {
            let a = overlap($0), b = overlap($1)
            if abs(a - b) > 60 { return a > b }
            return abs($0.startDate.timeIntervalSince(start)) < abs($1.startDate.timeIntervalSince(start))
        }.compactMap { e -> MeetingInfo? in
            let key = "\(e.title ?? "")|\(e.startDate.timeIntervalSince1970)"
            guard seen.insert(key).inserted else { return nil }  // same event on two calendars
            let people = (e.attendees ?? []).compactMap { a -> String? in
                if let n = a.name, !n.isEmpty, !n.contains("@") { return n }
                let s = a.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
                return s.isEmpty ? nil : s
            }
            return MeetingInfo(title: e.title, participants: people, start: e.startDate, end: e.endDate)
        }
    }
}

// MARK: - Transcript formatting

enum TranscriptWriter {
    static func timestamp(_ t: Double) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// Labels each segment by which track was loud at that moment: if the sound
    /// came out of the Mac it's "Others", otherwise it's the person at the mic.
    static func body(_ segments: [Segment], system: Envelope?, mic: Envelope?) -> String {
        var lines: [(String?, Double, String)] = []
        for s in segments {
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            var speaker: String? = nil
            if let sys = system, let mic = mic {
                let sl = sys.level(from: s.start, to: s.end), ml = mic.level(from: s.start, to: s.end)
                if max(sl, ml) < 0.0015 && (s.no_speech_prob ?? 0) > 0.3 { continue }  // silence hallucination
                speaker = sl > 0.003 && sl * 2 > ml ? "Others" : Settings.speakerName
            } else if (s.no_speech_prob ?? 0) > 0.8 {
                continue
            }
            if let last = lines.last, last.0 == speaker, s.start - last.1 < 90 {
                lines[lines.count - 1].2 += " " + text
            } else {
                lines.append((speaker, s.start, text))
            }
        }
        return lines.map { l in
            "[\(timestamp(l.1))] " + (l.0.map { "\($0): " } ?? "") + l.2
        }.joined(separator: "\n\n")
    }

    static func words(_ t: String) -> [String] {
        t.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// The mic and the computer's sound are transcribed separately, so each line is labeled by
    /// where it came from. Mic lines that repeat what the computer just played (speaker echo)
    /// are dropped, as are "phantom" lines Whisper invents during silence.
    static func twoTrackBody(system: [Segment], mic: [Segment], systemLevel: Envelope, micLevel: Envelope) -> String {
        func keep(_ s: Segment, _ env: Envelope) -> Bool {
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return false }
            let p = s.no_speech_prob ?? 0
            if p > 0.8 { return false }
            return !(env.level(from: s.start, to: s.end) < 0.002 && p > 0.3)
        }
        let sys = system.filter { keep($0, systemLevel) }
        var lines: [(String, Segment)] = sys.map { ("Others", $0) }
        for m in mic where keep(m, micLevel) {
            let w = words(m.text)
            let nearby = Set(sys.filter { $0.end > m.start - 3 && $0.start < m.end + 3 }.flatMap { words($0.text) })
            let shared = w.filter { nearby.contains($0) }.count
            if !w.isEmpty, Double(shared) / Double(w.count) >= 0.6, w.count >= 2 || nearby.contains(w[0]) { continue }
            lines.append((Settings.speakerName, m))
        }
        lines.sort { $0.1.start < $1.1.start }
        var out: [(String, Double, String)] = []
        for (who, s) in lines {
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let last = out.last, last.0 == who, s.start - last.1 < 90 {
                out[out.count - 1].2 += " " + text
            } else {
                out.append((who, s.start, text))
            }
        }
        return out.map { "[\(timestamp($0.1))] \($0.0): \($0.2)" }.joined(separator: "\n\n")
    }

    static func safeFileName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        return s.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces).prefix(80).description
    }

    static func save(title: String?, start: Date, end: Date, participants: [String],
                     body: String, labeled: Bool) throws -> URL {
        let folder = Settings.outputFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HHmm"
        var name = df.string(from: start)
        if let t = title, !t.isEmpty { name += " - " + safeFileName(t) }
        var url = folder.appendingPathComponent(name + ".txt")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) (\(n)).txt"); n += 1
        }
        let longDate = DateFormatter(); longDate.dateStyle = .full; longDate.timeStyle = .short
        let tf = DateFormatter(); tf.timeStyle = .short
        let minutes = max(1, Int((end.timeIntervalSince(start) / 60).rounded()))
        var header = "Meeting: \(title?.isEmpty == false ? title! : "Untitled meeting")\n"
        header += "Date: \(longDate.string(from: start)) to \(tf.string(from: end))\n"
        header += "Length: \(minutes) min\n"
        if !participants.isEmpty { header += "Invited: \(participants.joined(separator: ", "))\n" }
        if labeled {
            header += "Speakers: \"\(Settings.speakerName)\" is the person at this Mac's microphone; \"Others\" is everyone heard through the computer. Labels are automatic and approximate.\n"
        }
        header += "Transcribed locally with Whisper (large-v3-turbo). Automatic transcript, may contain errors.\n"
        let text = header + "\n---\n\n" + body + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum State { case idle, recording, working(String) }

    var statusItem: NSStatusItem!
    var state: State = .idle { didSet { refresh() } }
    var system: SystemAudioRecorder?
    var mic: MicRecorder?
    var startedAt: Date?
    var sessionFolder: URL?
    var timer: Timer?
    var queue: [() async -> Void] = []
    var busy = false

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu(); menu.delegate = self
        statusItem.menu = menu
        refresh()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        recoverLeftovers()
    }

    // Rebuild the menu every time it opens so it's always current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        switch state {
        case .idle:
            add(menu, "Start Recording", #selector(startRecording), "r")
        case .recording:
            let item = NSMenuItem(title: "Recording… \(elapsed())", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            add(menu, "Stop and Transcribe", #selector(stopRecording), "s")
            add(menu, "Discard Recording", #selector(discardRecording), "")
        case .working(let what):
            let item = NSMenuItem(title: what, action: nil, keyEquivalent: ""); item.isEnabled = false
            menu.addItem(item)
            add(menu, "Start Recording", #selector(startRecording), "r")
        }
        menu.addItem(.separator())

        let recent = NSMenuItem(title: "Recent Transcripts", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for url in recentTranscripts().prefix(12) {
            let i = NSMenuItem(title: url.deletingPathExtension().lastPathComponent,
                               action: #selector(openFile(_:)), keyEquivalent: "")
            i.representedObject = url; i.target = self
            sub.addItem(i)
        }
        if sub.items.isEmpty { sub.addItem(NSMenuItem(title: "None yet", action: nil, keyEquivalent: "")) }
        recent.submenu = sub
        menu.addItem(recent)
        add(menu, "Open Meeting Notes Folder", #selector(openFolder), "o")
        add(menu, "Transcribe an Audio File…", #selector(transcribeFile), "")
        menu.addItem(.separator())

        let where_ = NSMenuItem(title: "Saving to: \(Settings.outputFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))",
                                action: nil, keyEquivalent: "")
        where_.isEnabled = false
        menu.addItem(where_)
        add(menu, "Change Save Folder…", #selector(chooseFolder), "")
        let login = add(menu, "Open at Login", #selector(toggleLogin), "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        add(menu, "Quit Meeting Recorder", #selector(quit), "q")
    }

    @discardableResult
    func add(_ menu: NSMenu, _ title: String, _ sel: Selector, _ key: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        menu.addItem(i)
        return i
    }

    func elapsed() -> String {
        guard let s = startedAt else { return "" }
        return TranscriptWriter.timestamp(Date().timeIntervalSince(s))
    }

    /// Erin's icons (Icons/*.svg, copied into the app bundle). Template images, so macOS
    /// colors them to match the menu bar (white on dark, black on light).
    static func icon(_ name: String, fallback: String) -> NSImage? {
        if let url = Bundle.main.url(forResource: name, withExtension: "svg"),
           let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: 18, height: 18)
            img.isTemplate = true
            return img
        }
        return NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
    }
    lazy var idleIcon = Self.icon("idle", fallback: "waveform")
    lazy var transcribingIcon = Self.icon("transcribing", fallback: "doc.text")
    // recording-5 is the same position as recording-1 (the shape is symmetric), so the loop uses 1 to 4.
    lazy var recordingFrames = (1...4).compactMap { Self.icon("recording-\($0)", fallback: "record.circle") }

    func refresh() {
        guard let button = statusItem?.button else { return }
        button.contentTintColor = nil
        switch state {
        case .idle:
            button.image = idleIcon
            button.title = ""
        case .recording:
            let t = startedAt.map { Date().timeIntervalSince($0) } ?? 0
            if !recordingFrames.isEmpty { button.image = recordingFrames[Int(t * 4) % recordingFrames.count] }
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.title = " " + elapsed()
        case .working:
            button.image = transcribingIcon
            button.title = ""
        }
        button.imagePosition = .imageLeading
    }

    // MARK: Recording

    @objc func startRecording() {
        if case .recording = state { return }
        let folder = Settings.workFolder.appendingPathComponent("Recording-\(Int(Date().timeIntervalSince1970))")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let sys = SystemAudioRecorder()
            try sys.start(to: folder.appendingPathComponent("system.caf"))
            system = sys
        } catch {
            system?.stop(); system = nil
            alert("Couldn't record the computer's sound", "\(error.localizedDescription)\n\nCheck System Settings > Privacy & Security > Screen & System Audio Recording, and make sure Meeting Recorder is allowed under \"System Audio Recording Only\".")
            try? FileManager.default.removeItem(at: folder)
            return
        }
        let m = MicRecorder()
        do { try m.start(to: folder.appendingPathComponent("mic.caf")); mic = m }
        catch {
            mic = nil
            notify("Recording without your microphone", "Meeting Recorder can't use the mic (\(error.localizedDescription)). Only the other side of the call will be captured.")
        }
        startedAt = Date()
        try? "\(startedAt!.timeIntervalSince1970)".write(to: folder.appendingPathComponent("started"), atomically: true, encoding: .utf8)
        sessionFolder = folder
        state = .recording
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stopCapture() -> (URL, Date, Date)? {
        timer?.invalidate(); timer = nil
        system?.stop(); system = nil
        mic?.stop(); mic = nil
        guard let folder = sessionFolder, let start = startedAt else { return nil }
        sessionFolder = nil; startedAt = nil
        return (folder, start, Date())
    }

    @objc func discardRecording() {
        if let (folder, _, _) = stopCapture() { try? FileManager.default.removeItem(at: folder) }
        state = .idle
    }

    @objc func stopRecording() {
        guard let (folder, start, end) = stopCapture() else { state = .idle; return }
        try? "\(end.timeIntervalSince1970)".write(to: folder.appendingPathComponent("ended"), atomically: true, encoding: .utf8)
        state = .working("Transcribing…")
        Task {
            // If several meetings overlap, ask now while Erin is still at the computer.
            let options = await CalendarLookup.candidates(from: start, to: end)
            if options.count > 1 {
                let choice = chooseMeeting(options)
                try? (choice?.title ?? "").write(to: folder.appendingPathComponent("chosen"), atomically: true, encoding: .utf8)
            }
            enqueue { await self.process(folder: folder, start: start, end: end) }
        }
    }

    /// Small dialog with a drop-down of the overlapping calendar events.
    func chooseMeeting(_ options: [MeetingInfo]) -> MeetingInfo? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Which meeting was this?"
        a.informativeText = "More than one event on your calendar overlaps this recording."
        let tf = DateFormatter(); tf.timeStyle = .short; tf.dateStyle = .none
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
        for o in options {
            var label = o.title ?? "Untitled event"
            if let s = o.start, let e = o.end { label += "  (\(tf.string(from: s)) to \(tf.string(from: e)))" }
            popup.addItem(withTitle: label)
        }
        popup.addItem(withTitle: "None of these (name by date and time)")
        a.accessoryView = popup
        a.addButton(withTitle: "OK")
        a.runModal()
        let i = popup.indexOfSelectedItem
        return i < options.count ? options[i] : nil
    }

    // MARK: Processing queue (one transcription at a time)

    func enqueue(_ job: @escaping () async -> Void) {
        queue.append(job)
        pump()
    }

    func pump() {
        guard !busy, !queue.isEmpty else {
            if !busy, case .working = state { state = .idle }
            return
        }
        busy = true
        let job = queue.removeFirst()
        Task {
            await job()
            busy = false
            pump()
        }
    }

    func setWorking(_ s: String) {
        if case .recording = state { return }
        state = .working(s)
    }

    func process(folder: URL, start: Date, end: Date) async {
        setWorking("Transcribing…")
        let sysCaf = folder.appendingPathComponent("system.caf"), micCaf = folder.appendingPathComponent("mic.caf")
        let sysWav = folder.appendingPathComponent("system16.wav"), micWav = folder.appendingPathComponent("mic16.wav")
        let mixWav = folder.appendingPathComponent("mix16.wav")
        do {
            let result: (String, Bool) = try await Task.detached {
                let fm = FileManager.default
                // A track counts only if it converts and holds at least ~1 second of audio.
                func usable(_ src: URL, _ dst: URL) -> Bool {
                    guard fm.fileExists(atPath: src.path), (try? toWhisperWav(src, dst)) != nil else { return false }
                    let size = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? Int) ?? 0
                    return (size ?? 0) > 32_000
                }
                let hasSys = usable(sysCaf, sysWav), hasMic = usable(micCaf, micWav)
                let labeled = hasSys && hasMic
                let body: String
                if labeled {
                    let r = try await Transcriber.transcribe([sysWav, micWav])
                    body = TranscriptWriter.twoTrackBody(system: r[0], mic: r[1],
                                                         systemLevel: Envelope(wav: sysWav), micLevel: Envelope(wav: micWav))
                } else if hasSys || hasMic {
                    body = TranscriptWriter.body(try await Transcriber.transcribe(hasSys ? sysWav : micWav), system: nil, mic: nil)
                } else { throw AppError("No audio was recorded") }
                if body.isEmpty { throw AppError("No speech was found in the recording") }
                return (body, labeled)
            }.value
            // Look up the meeting after transcribing, so a just-created invite has had time to sync.
            let options = await CalendarLookup.candidates(from: start, to: end)
            var info: MeetingInfo? = options.first
            let chosenFile = folder.appendingPathComponent("chosen")
            if let chosen = try? String(contentsOf: chosenFile, encoding: .utf8) {
                info = chosen.isEmpty ? nil : (options.first { $0.title == chosen } ?? MeetingInfo(title: chosen))
            } else if options.count > 1 {
                info = chooseMeeting(options)
            }
            let url = try TranscriptWriter.save(title: info?.title, start: start, end: end,
                                                participants: info?.participants ?? [], body: result.0, labeled: result.1)
            try? FileManager.default.removeItem(at: folder)  // delete the audio
            notify("Transcript saved", url.deletingPathExtension().lastPathComponent, file: url)
        } catch {
            for f in [sysWav, micWav, mixWav] { try? FileManager.default.removeItem(at: f) }
            notify("Transcription didn't finish", "\(error.localizedDescription) The audio was kept and will be retried next time Meeting Recorder opens.")
        }
    }

    /// Any recording left behind (app quit mid-transcription, crash) gets processed on launch.
    func recoverLeftovers() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: Settings.workFolder, includingPropertiesForKeys: nil) else { return }
        for folder in items where folder.lastPathComponent.hasPrefix("Recording-") {
            let read = { (n: String) in try? String(contentsOf: folder.appendingPathComponent(n), encoding: .utf8) }
            guard let s = read("started").flatMap(Double.init) else { try? fm.removeItem(at: folder); continue }
            let start = Date(timeIntervalSince1970: s)
            let end = read("ended").flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
                ?? ((try? fm.attributesOfItem(atPath: folder.appendingPathComponent("system.caf").path)[.modificationDate]) as? Date ?? start)
            enqueue { await self.process(folder: folder, start: start, end: end) }
        }
    }

    // MARK: Other actions

    @objc func transcribeFile() {
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel()
        p.allowedContentTypes = [.audio, .movie]
        p.allowsMultipleSelection = true
        p.message = "Choose a recording (for example a Voice Memo or phone call) to transcribe"
        guard p.runModal() == .OK else { return }
        for src in p.urls {
            let created = (try? src.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let title: String? = src.deletingPathExtension().lastPathComponent
            enqueue {
                self.setWorking("Transcribing \(src.lastPathComponent)…")
                let wav = Settings.workFolder.appendingPathComponent("file-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: wav) }
                do {
                    let url: URL = try await Task.detached {
                        try toWhisperWav(src, wav)
                        let segs = try await Transcriber.transcribe(wav)
                        let dur = segs.last?.end ?? 0
                        let body = TranscriptWriter.body(segs, system: nil, mic: nil)
                        return try TranscriptWriter.save(title: title, start: created, end: created.addingTimeInterval(dur),
                                                         participants: [], body: body, labeled: false)
                    }.value
                    self.notify("Transcript saved", url.deletingPathExtension().lastPathComponent, file: url)
                } catch {
                    self.notify("Transcription didn't finish", error.localizedDescription)
                }
            }
        }
    }

    func recentTranscripts() -> [URL] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: Settings.outputFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items.filter { $0.pathExtension == "txt" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    @objc func openFile(_ sender: NSMenuItem) {
        if let u = sender.representedObject as? URL { NSWorkspace.shared.open(u) }
    }

    @objc func openFolder() {
        try? FileManager.default.createDirectory(at: Settings.outputFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Settings.outputFolder)
    }

    @objc func chooseFolder() {
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.directoryURL = Settings.googleDriveFolder() ?? Settings.outputFolder
        p.message = "Choose where transcripts are saved (for example Google Drive > My Drive > Meeting Notes)"
        if p.runModal() == .OK, let u = p.url { Settings.outputFolder = u }
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { alert("Couldn't change Open at Login", error.localizedDescription) }
    }

    @objc func quit() {
        if case .recording = state {
            let a = NSAlert()
            a.messageText = "A recording is in progress"
            a.informativeText = "Stop and transcribe it before quitting?"
            a.addButton(withTitle: "Stop and Transcribe"); a.addButton(withTitle: "Keep Recording")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn { stopRecording() }
            return
        }
        if busy {
            let a = NSAlert()
            a.messageText = "Still transcribing"
            a.informativeText = "If you quit now, it will finish next time Meeting Recorder opens."
            a.addButton(withTitle: "Quit Anyway"); a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() != .alertFirstButtonReturn { return }
        }
        NSApp.terminate(nil)
    }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }

    func notify(_ title: String, _ body: String, file: URL? = nil) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        if let f = file { c.userInfo = ["file": f.path] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

final class NotificationHandler: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler h: @escaping (UNNotificationPresentationOptions) -> Void) {
        h([.banner, .sound])
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler h: @escaping () -> Void) {
        if let p = r.notification.request.content.userInfo["file"] as? String {
            NSWorkspace.shared.open(URL(fileURLWithPath: p))
        }
        h()
    }
}

// MARK: - Command-line test mode (used to check the pipeline without the menu)
// MeetingRecorder --test-transcribe <system-audio> <mic-audio> <out-folder>

let args = CommandLine.arguments
if args.count >= 5, args[1] == "--test-transcribe" {
    let sys = URL(fileURLWithPath: args[2]), mic = URL(fileURLWithPath: args[3])
    Settings.testOverrideFolder = URL(fileURLWithPath: args[4])
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    let s16 = tmp.appendingPathComponent("s.wav"), m16 = tmp.appendingPathComponent("m.wav"), mix = tmp.appendingPathComponent("x.wav")
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        do {
            try toWhisperWav(sys, s16); try toWhisperWav(mic, m16)
            let t0 = Date()
            let r = try await Transcriber.transcribe([s16, m16])
            print("transcribed in \(Int(Date().timeIntervalSince(t0)))s")
            let body = TranscriptWriter.twoTrackBody(system: r[0], mic: r[1], systemLevel: Envelope(wav: s16), micLevel: Envelope(wav: m16))
            let url = try TranscriptWriter.save(title: "Pipeline test", start: Date(), end: Date().addingTimeInterval(60),
                                                participants: [], body: body, labeled: true)
            print(url.path)
        } catch { print("ERROR: \(error.localizedDescription)") }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

let app = NSApplication.shared
let notificationHandler = NotificationHandler()
UNUserNotificationCenter.current().delegate = notificationHandler
MainActor.assumeIsolated {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
