// Meeting Notes: a small menu bar app that records a call (your mic + the
// sound coming out of your Mac), transcribes it locally with the Whisper engine
// that ships inside Vibe, and saves a plain-text transcript to a folder
// (normally Google Drive > My Drive > Meeting Notes).

import AppKit
import AVFoundation
import CoreAudio
import EventKit
import ServiceManagement
import UserNotifications
import ScriptingBridge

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
        if let m = ProcessInfo.processInfo.environment["MEETINGNOTES_MODEL"] { return m }  // testing
        if let m = d.string(forKey: "modelPath") { return m }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/github.com.thewh1teagle.vibe")
        let preferred = dir.appendingPathComponent("ggml-large-v3-turbo.bin")
        if FileManager.default.fileExists(atPath: preferred.path) { return preferred.path }
        let any = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
            .filter { $0.hasSuffix(".bin") }.sorted().last
        return dir.appendingPathComponent(any ?? "ggml-large-v3-turbo.bin").path
    }

    /// Silero voice-activity model for whisper.cpp (ggml-silero-*.bin), if one is in
    /// ~/Library/Application Support/Meeting Notes/models. Optional.
    static var vadModelPath: String? {
        if let m = d.string(forKey: "vadModelPath"), FileManager.default.fileExists(atPath: m) { return m }
        let dir = workFolder.appendingPathComponent("models")
        let found = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
            .filter { $0.hasPrefix("ggml-silero") && $0.hasSuffix(".bin") }.sorted().last
        return found.map { dir.appendingPathComponent($0).path }
    }

    /// Debug: keep each recording's audio (in "Kept Audio" in the working folder) instead of
    /// deleting it after transcription. `defaults write com.erin.meetingnotes keepAudio -bool true`
    static var keepAudio: Bool { d.bool(forKey: "keepAudio") }

    static var workFolder: URL {
        let u = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Meeting Notes")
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
        desc.name = "Meeting Notes"
        try check(AudioHardwareCreateProcessTap(desc, &tapID), "Creating the system audio tap")

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Meeting Notes Tap",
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

// MARK: - Transcription (Vibe's bundled "sona" whisper.cpp server)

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
            let boundary = "MeetingNotes-\(UUID().uuidString)"
            let bodyURL = Settings.workFolder.appendingPathComponent("upload-\(UUID().uuidString).tmp")
            FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: bodyURL) }
            let fh = try FileHandle(forWritingTo: bodyURL)
            func field(_ name: String, _ value: String) {
                fh.write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
            }
            field("response_format", "verbose_json")
            field("language", "en")
            // One token per segment, so each word has its own time (needed to tell speaker
            // bleed from your own voice mid-sentence). Words are rebuilt in Cleanup.
            field("word_timestamps", "true")
            field("max_segment_len", "1")
            // Feeding earlier text back in as context is what makes Whisper loop ("So you can do
            // a lot of things." x 40). With the Silero voice-activity model, only stretches with
            // speech are transcribed, each on its own, so a little context (64 tokens) plus a
            // punctuated example prompt keeps punctuation and capitals without looping. Without
            // it, context is off (1 token is the minimum sona passes on). Tested on real calls.
            if let vad = Settings.vadModelPath {
                field("vad_model", vad)
                field("stable_timestamps", "true")
                field("max_text_ctx", "64")
                field("prompt", "Hi, how are you? I'm good, thanks. So, let's get started.")
            } else {
                field("max_text_ctx", "1")
            }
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

    static func format(_ lines: [Cleanup.Line]) -> String {
        lines.map { "[\(timestamp($0.start))] " + ($0.speaker.isEmpty ? "" : "\($0.speaker): ") + $0.text }
            .joined(separator: "\n\n")
    }

    /// One track with no speaker labels (an imported file, or a call where only one side recorded).
    static func body(_ tokens: [Segment]) -> String { format(Cleanup.oneTrack(tokens)) }

    /// The mic and the computer's sound are transcribed separately, so each line is labeled by
    /// where it came from. Whisper repeat loops, filler and speaker bleed are cleaned up in Cleanup.
    static func twoTrackBody(system: [Segment], mic: [Segment], systemLevel: Envelope, micLevel: Envelope,
                             report: ((String) -> Void)? = nil) -> String {
        format(Cleanup.twoTrack(system: system, mic: mic, systemLevel: systemLevel, micLevel: micLevel,
                                me: Settings.speakerName, report: report))
    }

    static func safeFileName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        return s.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces).prefix(80).description
    }

    static func save(title: String?, start: Date, end: Date, participants: [String],
                     body: String, labeled: Bool, cleanedByClaude: Bool = false, rawBody: String? = nil) throws -> URL {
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
        let model = (Settings.modelPath as NSString).lastPathComponent
            .replacingOccurrences(of: "ggml-", with: "").replacingOccurrences(of: ".bin", with: "")
        header += "Transcribed locally with Whisper (\(model)). Automatic transcript, may contain errors.\n"
        let cleanedNote = "Cleaned up by Claude (mis-heard words, names and punctuation). The uncleaned version is kept on the Mac that recorded it.\n"
        let text = header + (cleanedByClaude ? cleanedNote : "") + "\n---\n\n" + body + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        if let raw = rawBody {  // keep the uncleaned version locally, under the same name
            let dir = Settings.workFolder.appendingPathComponent("Raw Transcripts")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? (header + "\n---\n\n" + raw + "\n").write(to: dir.appendingPathComponent(url.lastPathComponent), atomically: true, encoding: .utf8)
        }
        return url
    }
}

// MARK: - Call detection (which app is using the microphone)

/// Watches which apps are using the microphone (Core Audio process objects, macOS 14+).
/// A call is "on" when Zoom uses the mic, or a browser uses the mic while a Google Meet
/// tab is open. It's "over" once that has stopped for a short while.
@MainActor
final class CallDetector {
    var onCallStarted: (String) -> Void = { _ in }
    var onCallEnded: () -> Void = {}
    private(set) var activeCall: String?
    private var lastActive = Date.distantPast
    private var timer: Timer?
    private var meetCache: (Date, Bool?) = (.distantPast, nil)

    static let browsers = ["com.google.Chrome", "company.thebrowser.Browser", "com.microsoft.edgemac",
                           "com.brave.Browser", "com.apple.Safari"]
    static let browserAudioPrefixes = ["com.google.Chrome", "company.thebrowser", "com.microsoft.edgemac",
                                       "com.brave.Browser", "com.apple.WebKit", "org.mozilla.firefox"]

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }
    func stop() { timer?.invalidate(); timer = nil; activeCall = nil }

    static func micUsers() -> [String] {
        func get<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ v: inout T) -> Bool {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr
        }
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                           mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }
        let me = Bundle.main.bundleIdentifier ?? ""
        return ids.compactMap { id in
            var running: UInt32 = 0
            guard get(id, kAudioProcessPropertyIsRunningInput, &running), running != 0 else { return nil }
            var bid: Unmanaged<CFString>?
            guard get(id, kAudioProcessPropertyBundleID, &bid), let b = bid?.takeRetainedValue() as String?,
                  b != me else { return nil }
            return b
        }
    }

    /// true/false if we could check the browsers' tabs, nil if macOS didn't let us look.
    func meetTabOpen() -> Bool? {
        if Date().timeIntervalSince(meetCache.0) < 8 { return meetCache.1 }
        var result: Bool? = false
        // Ask each visible browser window for its tab addresses. Target each app by process, and skip
        // background (headless) copies of a browser, which other tools sometimes leave running.
        for bundle in Self.browsers {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            where app.activationPolicy == .regular {
                let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
                let perm = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, true)
                if perm != noErr {
                    Self.log("not allowed to read \(bundle) tabs (\(perm))")
                    if result == false { result = nil }
                    continue
                }
                guard let sb = SBApplication(processIdentifier: app.processIdentifier) else { continue }
                var urls: [String] = []
                for w in (sb.value(forKey: "windows") as? SBElementArray) ?? [] {
                    let tabs = ((w as AnyObject).value(forKey: "tabs") as? SBElementArray) ?? []
                    urls += (tabs.value(forKey: "URL") as? [Any])?.compactMap { $0 as? String } ?? []
                }
                let found = urls.contains { $0.range(of: #"meet\.google\.com/[a-z]{3,4}-[a-z]{4}-[a-z]{3,4}"#, options: .regularExpression) != nil }
                Self.log("\(bundle) (pid \(app.processIdentifier)): \(urls.count) tabs, Meet call tab: \(found)")
                if found { result = true; break }
            }
            if result == true { break }
        }
        meetCache = (Date(), result)
        return result
    }

    static func flatten(_ d: NSAppleEventDescriptor) -> String {
        guard d.descriptorType == typeAEList, d.numberOfItems > 0 else { return d.stringValue ?? "" }
        return (1...d.numberOfItems).compactMap { d.atIndex($0).map(flatten) }.joined(separator: " ")
    }

    private var lastUsers: [String] = []
    private var callWindows = Set<Int>()

    /// Every window Zoom owns (open, hidden or minimized), by number. Needs no permission.
    static func zoomWindowIDs() -> Set<Int> {
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "us.zoom.xos").map { $0.processIdentifier })
        guard !pids.isEmpty, let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return Set(list.compactMap { w -> Int? in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  (w[kCGWindowLayer as String] as? Int) == 0 else { return nil }
            return w[kCGWindowNumber as String] as? Int
        })
    }
    static func log(_ msg: String) {
        let url = Settings.workFolder.appendingPathComponent("call-log.txt")
        let line = "\(Date()) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    func poll() {
        let users = Self.micUsers()
        if users != lastUsers { Self.log("apps using the mic: \(users)"); lastUsers = users }
        let zoom = users.contains { $0.hasPrefix("us.zoom") }
        let browserMic = users.contains { u in Self.browserAudioPrefixes.contains { u.hasPrefix($0) } }
        var call: String? = nil
        if zoom { call = "Zoom" }
        else if browserMic {
            switch meetTabOpen() {
            case .some(true): call = "Google Meet"
            case .none: call = "your browser"  // couldn't check tabs; assume it may be a call
            case .some(false): call = nil
            }
        }
        // Zoom: remember the windows Zoom has open during the call. Leaving closes the meeting window.
        let zoomWindows = Self.zoomWindowIDs()
        if zoom { callWindows.formUnion(zoomWindows) }

        // Zoom keeps the mic open while you're muted, so it letting go means the call is over.
        // Ending: right away when the mic is released AND a call window closed (you clicked Leave);
        // otherwise after 6 seconds without the mic, as a backup (Zoom and Meet keep the mic open
        // while you're muted, so a short gap never ends a call).
        let windowClosed = activeCall == "Zoom" && !callWindows.isSubset(of: zoomWindows)
        let grace: TimeInterval = windowClosed ? 0 : 6
        if let c = call {
            lastActive = Date()
            if activeCall == nil { activeCall = c; Self.log("call started: \(c)"); onCallStarted(c) }
        } else if let c = activeCall, Date().timeIntervalSince(lastActive) > grace {
            activeCall = nil
            callWindows = []
            Self.log("call ended: \(c)" + (windowClosed ? " (meeting window closed)" : " (mic released)"))
            onCallEnded()
        }
    }
}

// MARK: - "Record this meeting?" prompt

@MainActor
final class RecordPrompt {
    private var panel: NSPanel?
    var onRecord: () -> Void = {}

    static let size = NSSize(width: 300, height: 92)

    func show(app: String) {
        dismiss()
        let w = Self.size.width, h = Self.size.height
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.level = .floating
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.contentView = makeContent(app: app)
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.maxX - w - 12, y: f.maxY - h - 12))
        }
        p.orderFrontRegardless()
        p.invalidateShadow()
        panel = p
        NSSound(named: "Blow")?.play()
    }

    /// The prompt's contents (also used by the screenshot preview mode).
    func makeContent(app: String) -> NSView {
        let w = Self.size.width, h = Self.size.height
        let bg = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        bg.material = .hudWindow
        bg.state = .active
        // A mask image (not a layer corner radius) so the window's edge and shadow follow the
        // rounded shape. With a layer radius macOS still draws a square border and shadow.
        bg.maskImage = Self.roundedMask(radius: 12)

        let title = NSTextField(labelWithString: "Record this meeting?")
        title.font = .boldSystemFont(ofSize: 13)
        title.frame = NSRect(x: 16, y: h - 32, width: w - 32, height: 18)
        let sub = NSTextField(labelWithString: "A call started in \(app).")
        sub.font = .systemFont(ofSize: 12)
        sub.textColor = .secondaryLabelColor
        sub.frame = NSRect(x: 16, y: h - 50, width: w - 32, height: 16)

        let record = NSButton(title: "Record", target: self, action: #selector(recordTapped))
        record.bezelStyle = .rounded
        record.keyEquivalent = "\r"
        record.frame = NSRect(x: w - 16 - 90, y: 10, width: 90, height: 28)
        // The prompt never takes focus from the call, so macOS would draw the default button gray
        // like an inactive window's. Draw it as a filled accent-color button instead.
        record.isBordered = false
        record.wantsLayer = true
        record.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        record.layer?.cornerRadius = 6
        record.attributedTitle = NSAttributedString(string: "Record", attributes: [
            .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 13, weight: .medium)])
        record.frame = NSRect(x: w - 16 - 84, y: 13, width: 78, height: 22)  // same visible size as Not Now
        let later = NSButton(title: "Not Now", target: self, action: #selector(laterTapped))
        later.bezelStyle = .rounded
        later.frame = NSRect(x: w - 16 - 90 - 90, y: 10, width: 90, height: 28)

        [title, sub, record, later].forEach { bg.addSubview($0) }
        return bg
    }

    static func roundedMask(radius r: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }

    func dismiss() { panel?.orderOut(nil); panel = nil }
    var isShowing: Bool { panel != nil }

    @objc private func recordTapped() { dismiss(); onRecord() }
    @objc private func laterTapped() { dismiss() }
}

// MARK: - Dialog and notification wording (one place, used by the app and the screenshot preview)

enum Copy {
    static let callEnded = ("Call ended", "Meeting Notes stopped recording and is making the transcript.")
    static func noMic(_ detail: String) -> (String, String) {
        ("Recording without your microphone", "Meeting Notes can't use the mic (\(detail)). Only the other side of the call will be captured.")
    }
    static func saved(_ name: String) -> (String, String) { ("Transcript saved", name) }
    static func failedRecording(_ detail: String) -> (String, String) {
        ("Transcription didn't finish", "\(detail) The audio was kept and will be retried next time Meeting Notes opens.")
    }
    static func failedFile(_ detail: String) -> (String, String) { ("Transcription didn't finish", detail) }
    static let setAside = ("A recording couldn't be transcribed", "Meeting Notes kept the audio in its Needs Attention folder so it won't keep retrying.")
    static func systemAudioError(_ detail: String) -> (String, String) {
        ("Couldn't record the computer's sound", "\(detail)\n\nCheck System Settings > Privacy & Security > Screen & System Audio Recording, and make sure Meeting Notes is allowed under \"System Audio Recording Only\".")
    }
    static func loginError(_ detail: String) -> (String, String) { ("Couldn't change Open at Login", detail) }

    static func errorAlert(_ t: (String, String)) -> NSAlert {
        let a = NSAlert(); a.messageText = t.0; a.informativeText = t.1; return a
    }
    static func quitWhileRecording() -> NSAlert {
        let a = NSAlert()
        a.messageText = "A recording is in progress"
        a.informativeText = "Stop and transcribe it before quitting?"
        a.addButton(withTitle: "Stop and Transcribe"); a.addButton(withTitle: "Keep Recording")
        return a
    }
    static func quitWhileTranscribing() -> NSAlert {
        let a = NSAlert()
        a.messageText = "Still transcribing"
        a.informativeText = "If you quit now, it will finish next time Meeting Notes opens."
        a.addButton(withTitle: "Quit Anyway"); a.addButton(withTitle: "Cancel")
        return a
    }
    static func chooseMeeting(_ options: [MeetingInfo]) -> (NSAlert, NSPopUpButton) {
        let a = NSAlert()
        a.messageText = "Which meeting was this?"
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
        popup.addItems(withTitles: meetingChoices(options))
        a.accessoryView = popup
        a.addButton(withTitle: "OK")
        return (a, popup)
    }
    static func meetingChoices(_ options: [MeetingInfo]) -> [String] {
        options.map { $0.title ?? "Untitled event" } + ["None of these (name by date and time)"]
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
    let detector = CallDetector()
    let prompt = RecordPrompt()
    /// True when the current recording belongs to a detected call, so it stops when the call ends.
    var recordingFollowsCall = false

    static var askToRecordCalls: Bool {
        get { UserDefaults.standard.object(forKey: "askToRecordCalls") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "askToRecordCalls") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu(); menu.delegate = self
        statusItem.menu = menu
        refresh()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        recoverLeftovers()
        prompt.onRecord = { [weak self] in self?.startRecording() }
        detector.onCallStarted = { [weak self] app in self?.callStarted(app) }
        detector.onCallEnded = { [weak self] in self?.callEnded() }
        if Self.askToRecordCalls { detector.start() }
    }

    func callStarted(_ app: String) {
        if case .recording = state { recordingFollowsCall = true; return }
        prompt.show(app: app)
    }

    func callEnded() {
        prompt.dismiss()
        if case .recording = state, recordingFollowsCall {
            notify(Copy.callEnded)
            stopRecording()
        }
    }

    @objc func toggleAskToRecord() {
        Self.askToRecordCalls.toggle()
        if Self.askToRecordCalls { detector.start() } else { detector.stop(); prompt.dismiss() }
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
        let ask = add(menu, "Ask to Record Zoom and Meet Calls", #selector(toggleAskToRecord), "")
        ask.state = Self.askToRecordCalls ? .on : .off
        let login = add(menu, "Open at Login", #selector(toggleLogin), "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        add(menu, "Quit Meeting Notes", #selector(quit), "q")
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
        prompt.dismiss()
        recordingFollowsCall = detector.activeCall != nil
        let folder = Settings.workFolder.appendingPathComponent("Recording-\(Int(Date().timeIntervalSince1970))")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let sys = SystemAudioRecorder()
            try sys.start(to: folder.appendingPathComponent("system.caf"))
            system = sys
        } catch {
            system?.stop(); system = nil
            alert(Copy.systemAudioError(error.localizedDescription))
            try? FileManager.default.removeItem(at: folder)
            return
        }
        let m = MicRecorder()
        do { try m.start(to: folder.appendingPathComponent("mic.caf")); mic = m }
        catch {
            mic = nil
            notify(Copy.noMic(error.localizedDescription))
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
        recordingFollowsCall = false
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
        let (a, popup) = Copy.chooseMeeting(options)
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
                    let sysEnv = Envelope(wav: sysWav), micEnv = Envelope(wav: micWav)
                    // Don't transcribe a side that's silent (e.g. a solo test call): Whisper invents words there.
                    let sysSilent = sysEnv.activeFraction < 0.005, micSilent = micEnv.activeFraction < 0.005
                    let files = [sysSilent ? nil : sysWav, micSilent ? nil : micWav].compactMap { $0 }
                    let r = files.isEmpty ? [] : try await Transcriber.transcribe(files)
                    var i = 0
                    func next(_ silent: Bool) -> [Segment] { if silent { return [] }; defer { i += 1 }; return r[i] }
                    let sysSegs = next(sysSilent), micSegs = next(micSilent)
                    body = TranscriptWriter.twoTrackBody(system: sysSegs, mic: micSegs, systemLevel: sysEnv, micLevel: micEnv)
                } else if hasSys || hasMic {
                    body = TranscriptWriter.body(try await Transcriber.transcribe(hasSys ? sysWav : micWav))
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
            setWorking("Cleaning up with Claude…")
            let people = info?.participants ?? [], title = info?.title
            let cleaned = await Task.detached {
                ClaudeCleanup.clean(body: result.0, title: title, people: people, me: Settings.speakerName,
                                    log: { CalendarLookup.log($0) })
            }.value
            let url = try TranscriptWriter.save(title: info?.title, start: start, end: end,
                                                participants: info?.participants ?? [], body: cleaned?.0 ?? result.0, labeled: result.1,
                                                cleanedByClaude: cleaned != nil, rawBody: cleaned == nil ? nil : result.0)
            if Settings.keepAudio {  // debug: keep the audio next to a copy of the transcript
                let kept = Settings.workFolder.appendingPathComponent("Kept Audio")
                try? FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
                let dest = kept.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
                for f in [sysWav, micWav, mixWav] { try? FileManager.default.removeItem(at: f) }
                if (try? FileManager.default.moveItem(at: folder, to: dest)) != nil {
                    try? FileManager.default.copyItem(at: url, to: dest.appendingPathComponent("transcript.txt"))
                }
            } else {
                try? FileManager.default.removeItem(at: folder)  // delete the audio
            }
            notify(Copy.saved(url.deletingPathExtension().lastPathComponent), file: url)
        } catch {
            for f in [sysWav, micWav, mixWav] { try? FileManager.default.removeItem(at: f) }
            notify(Copy.failedRecording(error.localizedDescription))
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
            // Crash-loop guard: a recording that took the app down three times is set aside (not deleted)
            // instead of being retried on every launch.
            let attempts = read("attempts").flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
            if attempts >= 3 {
                let aside = Settings.workFolder.appendingPathComponent("Needs Attention")
                try? fm.createDirectory(at: aside, withIntermediateDirectories: true)
                if (try? fm.moveItem(at: folder, to: aside.appendingPathComponent(folder.lastPathComponent))) != nil {
                    notify(Copy.setAside)
                }
                continue
            }
            try? "\(attempts + 1)".write(to: folder.appendingPathComponent("attempts"), atomically: true, encoding: .utf8)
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
                        let body = TranscriptWriter.body(segs)
                        let cleaned = ClaudeCleanup.clean(body: body, title: title, people: [], me: Settings.speakerName,
                                                          log: { CalendarLookup.log($0) })
                        return try TranscriptWriter.save(title: title, start: created, end: created.addingTimeInterval(dur),
                                                         participants: [], body: cleaned?.0 ?? body, labeled: false,
                                                         cleanedByClaude: cleaned != nil, rawBody: cleaned == nil ? nil : body)
                    }.value
                    self.notify(Copy.saved(url.deletingPathExtension().lastPathComponent), file: url)
                } catch {
                    self.notify(Copy.failedFile(error.localizedDescription))
                }
            }
        }
    }

    var previewRecent: [URL]?
    func recentTranscripts() -> [URL] {
        if let p = previewRecent { return p }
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
        } catch { alert(Copy.loginError(error.localizedDescription)) }
    }

    @objc func quit() {
        if case .recording = state {
            let a = Copy.quitWhileRecording()
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn { stopRecording() }
            return
        }
        if busy {
            let a = Copy.quitWhileTranscribing()
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() != .alertFirstButtonReturn { return }
        }
        NSApp.terminate(nil)
    }

    func alert(_ t: (String, String)) {
        NSApp.activate(ignoringOtherApps: true)
        Copy.errorAlert(t).runModal()
    }

    func notify(_ t: (String, String), file: URL? = nil) {
        let c = UNMutableNotificationContent()
        c.title = t.0; c.body = t.1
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
// MeetingNotes --test-transcribe <system-audio> <mic-audio> <out-folder>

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
            // Whisper's raw output is saved next to the transcript; with MEETINGNOTES_REUSE=1 it's
            // reused, so cleanup changes can be checked without transcribing again.
            let out = URL(fileURLWithPath: args[4])
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let rawSys = out.appendingPathComponent("raw-system.json"), rawMic = out.appendingPathComponent("raw-mic.json")
            var r: [[Segment]]
            if ProcessInfo.processInfo.environment["MEETINGNOTES_REUSE"] == "1",
               let a = try? Data(contentsOf: rawSys), let b = try? Data(contentsOf: rawMic) {
                r = [try JSONDecoder().decode([Segment].self, from: a), try JSONDecoder().decode([Segment].self, from: b)]
            } else {
                let t0 = Date()
                r = try await Transcriber.transcribe([s16, m16])
                print("transcribed in \(Int(Date().timeIntervalSince(t0)))s (VAD: \(Settings.vadModelPath == nil ? "off" : "on"))")
                try JSONEncoder().encode(r[0]).write(to: rawSys); try JSONEncoder().encode(r[1]).write(to: rawMic)
            }
            let body = TranscriptWriter.twoTrackBody(system: r[0], mic: r[1], systemLevel: Envelope(wav: s16), micLevel: Envelope(wav: m16),
                                                     report: { print("  " + $0) })
            var cleaned: (String, Int, Int)? = nil
            if ProcessInfo.processInfo.environment["MEETINGNOTES_CLAUDE"] == "1" {
                let t0 = Date()
                cleaned = ClaudeCleanup.clean(body: body, title: ProcessInfo.processInfo.environment["MEETINGNOTES_TITLE"],
                                              people: [], me: Settings.speakerName, log: { print("  " + $0) })
                print("Claude cleanup: \(cleaned.map { "\($0.1) of \($0.2) chunks" } ?? "failed") in \(Int(Date().timeIntervalSince(t0)))s")
            }
            let url = try TranscriptWriter.save(title: "Pipeline test", start: Date(), end: Date().addingTimeInterval(60),
                                                participants: [], body: cleaned?.0 ?? body, labeled: true,
                                                cleanedByClaude: cleaned != nil, rawBody: nil)
            print(url.path)
        } catch { print("ERROR: \(error.localizedDescription)") }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

// MARK: - Screenshot preview mode
// MeetingNotes --screenshots <folder>
// Draws every dialog, prompt, notification and menu state with sample data and saves PNGs
// (Light and Dark) into <folder>. Nothing is recorded and nothing appears on screen.

@MainActor
enum Preview {
    static var folder = URL(fileURLWithPath: ".")

    static func png(_ view: NSView, _ name: String, pad: CGFloat = 24, radius: CGFloat = 0) {
        view.layoutSubtreeIfNeeded()
        let size = view.bounds.size
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        // Put it on a plain backdrop so rounded corners and light/dark read clearly.
        let out = NSImage(size: NSSize(width: size.width + pad * 2, height: size.height + pad * 2))
        out.lockFocus()
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.9, alpha: 1)).setFill()
        NSRect(origin: .zero, size: out.size).fill()
        let dest = NSRect(x: pad, y: pad, width: size.width, height: size.height)
        NSGraphicsContext.saveGraphicsState()
        if radius > 0 { NSBezierPath(roundedRect: dest, xRadius: radius, yRadius: radius).addClip() }
        rep.draw(in: dest)
        NSGraphicsContext.restoreGraphicsState()
        out.unlockFocus()
        guard let tiff = out.tiffRepresentation, let bmp = NSBitmapImageRep(data: tiff),
              let data = bmp.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: folder.appendingPathComponent(name + ".png"))
    }

    /// Captures one of this app's own windows as macOS draws it (no screen recording permission is
    /// needed for your own windows). The window sits off screen, so nothing flashes.
    static func capture(_ w: NSWindow, _ name: String) -> Bool {
        typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return false }
        let f = unsafeBitCast(sym, to: Fn.self)
        // optionIncludingWindow = 8, imageOption bestResolution = 8 (shadow included)
        guard let img = f(.null, 8, UInt32(w.windowNumber), 8)?.takeRetainedValue(), img.width > 4 else { return false }
        let size = NSSize(width: CGFloat(img.width) / 2, height: CGFloat(img.height) / 2), pad: CGFloat = 12
        let out = NSImage(size: NSSize(width: size.width + pad * 2, height: size.height + pad * 2))
        out.lockFocus()
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.9, alpha: 1)).setFill()
        NSRect(origin: .zero, size: out.size).fill()
        NSImage(cgImage: img, size: size).draw(in: NSRect(x: pad, y: pad, width: size.width, height: size.height))
        out.unlockFocus()
        guard let tiff = out.tiffRepresentation, let bmp = NSBitmapImageRep(data: tiff),
              let data = bmp.representation(using: .png, properties: [:]) else { return false }
        try? data.write(to: folder.appendingPathComponent(name + ".png"))
        return true
    }

    static func offscreen(_ w: NSWindow) async {
        NSApp.activate(ignoringOtherApps: true)
        w.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        w.makeKeyAndOrderFront(nil)
        w.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        try? await Task.sleep(nanoseconds: 500_000_000)
    }

    static func png(radius: CGFloat, _ view: NSView, _ name: String) { png(view, name, radius: radius) }

    static func alertPNG(_ a: NSAlert, _ name: String) async {
        a.layout()
        // Show it invisibly as the active window so buttons draw in their normal (not dimmed) state.
        let w = a.window
        await offscreen(w)
        if !capture(w, name), let frame = w.contentView?.superview { png(frame, name, radius: 12) }
        w.orderOut(nil)
    }

    /// A drawn copy of a menu, built from the app's real menu items.
    final class MenuMock: NSView {
        var items: [NSMenuItem] = []
        let rowH: CGFloat = 22, sepH: CGFloat = 11, inset: CGFloat = 5
        override var isFlipped: Bool { true }
        static func fit(_ items: [NSMenuItem]) -> MenuMock {
            let font = NSFont.menuFont(ofSize: 0)
            let w = max(220, items.map { ($0.title as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0) + 80
            let h = items.reduce(CGFloat(10)) { $0 + ($1.isSeparatorItem ? 11 : 22) }
            let v = MenuMock(frame: NSRect(x: 0, y: 0, width: w, height: h)); v.items = items; return v
        }
        override func draw(_ r: NSRect) {
            let path = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
            NSColor.windowBackgroundColor.setFill(); path.fill()
            NSColor.separatorColor.setStroke(); path.stroke()
            let font = NSFont.menuFont(ofSize: 0)
            var y: CGFloat = 5
            for i in items {
                if i.isSeparatorItem {
                    NSColor.separatorColor.setFill()
                    NSRect(x: 14, y: y + 5, width: bounds.width - 28, height: 1).fill(); y += sepH; continue
                }
                let color: NSColor = i.isEnabled && (i.action != nil || i.submenu != nil) ? .labelColor : .tertiaryLabelColor
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                if i.state == .on { ("✓" as NSString).draw(at: NSPoint(x: 10, y: y + 3), withAttributes: attrs) }
                (i.title as NSString).draw(at: NSPoint(x: 26, y: y + 3), withAttributes: attrs)
                var right = ""
                if i.submenu != nil { right = "›" }
                else if !i.keyEquivalent.isEmpty { right = "⌘" + i.keyEquivalent.uppercased() }
                let rs = (right as NSString).size(withAttributes: attrs)
                (right as NSString).draw(at: NSPoint(x: bounds.width - 14 - rs.width, y: y + 3), withAttributes: attrs)
                y += rowH
            }
        }
    }

    /// A drawn copy of a macOS notification banner (the real one is drawn by macOS).
    final class BannerMock: NSView {
        var title = "", body = ""
        override var isFlipped: Bool { true }
        override func draw(_ r: NSRect) {
            let path = NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14)
            NSColor.windowBackgroundColor.setFill(); path.fill()
            NSColor.separatorColor.setStroke(); path.stroke()
            // The app icon, as macOS shows it in the banner.
            let iconRect = NSRect(x: 8, y: (bounds.height - 44) / 2, width: 44, height: 44)
            NSApp.applicationIconImage?.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1,
                                             respectFlipped: true, hints: nil)
            let x: CGFloat = 60, w = bounds.width - x - 14
            let t: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
            let b: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
            let s: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
            (title as NSString).draw(in: NSRect(x: x, y: 10, width: w - 30, height: 18), withAttributes: t)
            ("now" as NSString).draw(at: NSPoint(x: bounds.width - 34, y: 11), withAttributes: s)
            (body as NSString).draw(with: NSRect(x: x, y: 28, width: w, height: bounds.height - 34),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: b)
        }
        static func make(_ t: (String, String)) -> BannerMock {
            let w: CGFloat = 344
            let bodyH = (t.1 as NSString).boundingRect(with: NSSize(width: w - 74, height: 60), options: [.usesLineFragmentOrigin],
                                                       attributes: [.font: NSFont.systemFont(ofSize: 13)]).height
            let v = BannerMock(frame: NSRect(x: 0, y: 0, width: w, height: max(64, ceil(min(bodyH, 48)) + 40)))
            v.title = t.0; v.body = t.1; return v
        }
    }

    /// The menu bar icon in each state, on a strip of menu bar.
    final class BarMock: NSView {
        var image: NSImage?; var text = ""
        override func draw(_ r: NSRect) {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill(); bounds.fill()
            let fg: NSColor = dark ? .white : .black
            var x: CGFloat = 12
            if let img = image {
                let tinted = NSImage(size: img.size, flipped: false) { rect in
                    img.draw(in: rect); fg.set(); rect.fill(using: .sourceAtop); return true }
                tinted.draw(in: NSRect(x: x, y: (bounds.height - 18) / 2, width: 18, height: 18)); x += 22
            }
            (text as NSString).draw(at: NSPoint(x: x, y: (bounds.height - 16) / 2),
                                    withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular), .foregroundColor: fg])
        }
        static func make(_ img: NSImage?, _ text: String) -> BarMock {
            let v = BarMock(frame: NSRect(x: 0, y: 0, width: text.isEmpty ? 42 : 90, height: 24)); v.image = img; v.text = text; return v
        }
    }

    static func run(into root: URL) async {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        func at(_ h: Int, _ m: Int) -> Date { cal.date(bySettingHour: h, minute: m, second: 0, of: today)! }
        let meetings = [MeetingInfo(title: "AI & Design Systems", participants: ["Sam", "Priya"], start: at(10, 0), end: at(11, 0)),
                        MeetingInfo(title: "Weekly sync with Jordan", participants: ["Jordan"], start: at(10, 30), end: at(11, 0))]
        let sampleRecent = ["2026-12-04 1000 - AI & Design Systems", "2026-12-03 1430 - Portfolio review",
                            "2026-12-03 0900 - 2026-12-03 0900"].map { Settings.outputFolder.appendingPathComponent($0 + ".txt") }

        for (mode, appearance) in [("Light", NSAppearance(named: .aqua)!), ("Dark", NSAppearance(named: .darkAqua)!)] {
            NSApp.appearance = appearance
            folder = root.appendingPathComponent(mode)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                // Prompt
                let rp = RecordPrompt()
                for app in ["Zoom", "Google Meet"] {
                    let v = rp.makeContent(app: app)
                    let p = NSPanel(contentRect: NSRect(origin: .zero, size: RecordPrompt.size),
                                    styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
                    p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = true; p.appearance = appearance
                    p.contentView = v
                    await offscreen(p)
                    p.invalidateShadow()
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    if !capture(p, "01 Record prompt - \(app)") { png(v, "01 Record prompt - \(app)", radius: 12) }
                    p.orderOut(nil)
                }
                // Dialogs
                await alertPNG(Copy.chooseMeeting(meetings).0, "02 Which meeting was this")
                let list = NSMenu(); Copy.meetingChoices(meetings).forEach { list.addItem(withTitle: $0, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "") }
                list.items.first?.state = .on
                png(radius: 8, MenuMock.fit(list.items), "02b Which meeting was this - drop-down open")
                await alertPNG(Copy.quitWhileRecording(), "03 Quit while recording")
                await alertPNG(Copy.quitWhileTranscribing(), "04 Quit while transcribing")
                await alertPNG(Copy.errorAlert(Copy.systemAudioError("The operation couldn't be completed. (OSStatus error 560947818.)")), "05 Error - can't record computer sound")
                await alertPNG(Copy.errorAlert(Copy.loginError("Operation not permitted")), "06 Error - can't change Open at Login")
                // Notifications (drawn copies)
                png(radius: 14, BannerMock.make(Copy.callEnded), "07 Notification - Call ended")
                png(radius: 14, BannerMock.make(Copy.saved("2026-12-04 1000 - AI & Design Systems")), "08 Notification - Transcript saved")
                png(radius: 14, BannerMock.make(Copy.noMic("Microphone access was denied")), "09 Notification - Recording without mic")
                png(radius: 14, BannerMock.make(Copy.failedRecording("The transcription engine stopped unexpectedly.")), "10 Notification - Transcription failed (call)")
                png(radius: 14, BannerMock.make(Copy.failedFile("The file couldn't be read.")), "11 Notification - Transcription failed (audio file)")
                // Menus (drawn copies of the real items)
                let d = AppDelegate(); d.previewRecent = sampleRecent
                for (label, state) in [("idle", AppDelegate.State.idle), ("recording", .recording), ("transcribing", .working("Transcribing…"))] {
                    d.startedAt = state.isRecording ? Date().addingTimeInterval(-754) : nil
                    d.state = state
                    let m = NSMenu(); d.menuNeedsUpdate(m)
                    png(radius: 8, MenuMock.fit(m.items), "12 Menu - \(label)")
                    if label == "idle", let sub = m.items.first(where: { $0.submenu != nil })?.submenu {
                        png(radius: 8, MenuMock.fit(sub.items), "12b Menu - Recent Transcripts submenu")
                    }
                }
                // Menu bar icon
                png(BarMock.make(d.idleIcon, ""), "13 Menu bar - idle", pad: 8)
                for (i, f) in d.recordingFrames.enumerated() { png(BarMock.make(f, " 12:34"), "14 Menu bar - recording frame \(i + 1)", pad: 8) }
                png(BarMock.make(d.transcribingIcon, ""), "15 Menu bar - transcribing", pad: 8)
                // App icon at the sizes macOS uses (Dock, Finder, notifications, Login Items)
                let sizes: [CGFloat] = [512, 128, 64, 32, 16]
                let strip = NSView(frame: NSRect(x: 0, y: 0, width: sizes.reduce(0, +) + CGFloat(sizes.count + 1) * 24, height: 512))
                var x: CGFloat = 24
                for sz in sizes {
                    let iv = NSImageView(frame: NSRect(x: x, y: (512 - sz) / 2, width: sz, height: sz))
                    iv.image = NSApp.applicationIconImage; iv.imageScaling = .scaleProportionallyUpOrDown
                    strip.addSubview(iv); x += sz + 24
                }
                png(strip, "16 App icon - all sizes")
            }
        }
    }
}

extension AppDelegate.State { var isRecording: Bool { if case .recording = self { return true }; return false } }

final class PreviewDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            await Preview.run(into: URL(fileURLWithPath: args[2]))
            exit(0)
        }
    }
}

if args.count >= 3, args[1] == "--screenshots" {
    let app = NSApplication.shared
    let previewDelegate = PreviewDelegate()
    app.delegate = previewDelegate
    app.setActivationPolicy(.accessory)
    app.run()
}

if args.contains("--test-meet") {
    // Checks the browser tab lookup using the app's own permissions (launch with `open ... --args --test-meet`).
    MainActor.assumeIsolated {
        let r = CallDetector().meetTabOpen()
        CallDetector.log("test-meet result: \(String(describing: r))")
    }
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
