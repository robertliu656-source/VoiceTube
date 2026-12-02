import Cocoa
import AVFoundation
import Foundation
import MediaPlayer
import UniformTypeIdentifiers

// MARK: - Text Cleaning & Chunking

enum TextChunker {
    static let maxCharacters = 120_000

    static func cleanForSpeech(_ rawText: String) -> String {
        var text = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let rules: [(pattern: String, replacement: String)] = [
            // Markdown links [label](url) -> label
            (#"\[([^\]]+)\]\(\s*(?:https?://|www\.)[^)]+\)"#, "$1"),
            // Full URLs (http://, https://, ftp://)
            (#"(?:https?|ftp)://[^\s\u4E00-\u9FFF，。！？；：、（）《》【】“”‘’\"'<>]+"#, " "),
            // www. URLs
            (#"\bwww\.[^\s\u4E00-\u9FFF，。！？；：、（）《》【】“”‘’\"'<>]+"#, " "),
            // Bare domain + path URLs like example.com/foo/bar
            (#"\b[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/[^\s\u4E00-\u9FFF，。！？；：、（）《》【】“”‘’\"'<>]*"#, " "),
            // HTML tags
            (#"<[^>]{1,120}>"#, " "),
            // Markdown heading markers, blockquotes, list markers at start of lines
            (#"(?m)^\s{0,3}(?:#{1,6}\s+|>\s*|[-*+]\s+)"#, ""),
            // Markdown table separator rows like | --- | :---: |
            (#"(?m)^\s*\|?(?:\s*:?-{2,}:?\s*\|)+\s*:?-{2,}:?\s*\|?\s*$"#, ""),
            // Pipe characters in tables
            (#"\s*\|\s*"#, " "),
            // Markdown bold/italic/code markers
            (#"(\*{1,3}|_{2,3}|`{1,3}|~~)"#, ""),
            // Long decorative / repeated symbol runs (3+ of -, =, _, *, ~, #, /, \, +, ^, ·, •, —, ─, ═, etc.)
            (#"[-=_*~#/\\+^·•—─━═│┃┌┐└┘├┤┬┴┼★☆●○◆◇■□▲△►▶◀◁→←↑↓※]{3,}"#, " "),
            // Standalone decorative bullets / geometric symbols / arrows
            (#"[★☆●○◆◇■□▲△►▶◀◁→←↑↓※•·─━│┃┌┐└┘├┤┬┴┼═║╔╗╚╝]+"#, " "),
            // Collapse excessive spaces on a line
            (#"[ \t]{2,}"#, " "),
        ]

        for rule in rules {
            if let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: rule.replacement)
            }
        }

        return text
    }

    private static func hasSpeakableContent(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                return true
            }
            // CJK Unified Ideographs and extensions
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                return true
            }
        }
        return false
    }

    static func split(_ rawText: String) -> [String] {
        let cleaned = cleanForSpeech(rawText)
        let paragraphs = cleaned.components(separatedBy: "\n")
        var chunks: [String] = []

        for rawPara in paragraphs {
            let para = rawPara.trimmingCharacters(in: .whitespacesAndNewlines)
            if para.isEmpty || !hasSpeakableContent(para) { continue }

            // First chunk is kept shorter (~150 chars) for fast first-byte playback;
            // subsequent chunks are ~360 chars for natural Yunxi prosody.
            var remaining = para[...]
            while !remaining.isEmpty {
                let targetLimit = chunks.isEmpty ? 150 : 360
                if remaining.count <= targetLimit {
                    let piece = String(remaining).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !piece.isEmpty && hasSpeakableContent(piece) { chunks.append(piece) }
                    break
                }

                let splitIdx = findSplitIndex(in: remaining, limit: targetLimit)
                let piece = String(remaining[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty && hasSpeakableContent(piece) {
                    chunks.append(piece)
                }
                remaining = remaining[splitIdx...].drop(while: { $0.isWhitespace })
            }
        }
        return chunks
    }

    private static func findSplitIndex(in text: Substring, limit: Int) -> Substring.Index {
        let endIdx = text.index(text.startIndex, offsetBy: min(limit, text.count))
        let window = text[..<endIdx]

        let sentenceEnds: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "…"]
        if let lastSentence = window.lastIndex(where: { sentenceEnds.contains($0) }) {
            let after = text.index(after: lastSentence)
            if text.distance(from: text.startIndex, to: after) >= max(30, limit / 4) {
                return after
            }
        }

        let clauseEnds: Set<Character> = ["，", ",", "、", "：", ":", "”", "」", "）", ")"]
        if let lastClause = window.lastIndex(where: { clauseEnds.contains($0) }) {
            let after = text.index(after: lastClause)
            if text.distance(from: text.startIndex, to: after) >= max(30, limit / 3) {
                return after
            }
        }

        if let lastSpace = window.lastIndex(where: { $0.isWhitespace }) {
            let after = text.index(after: lastSpace)
            if text.distance(from: text.startIndex, to: after) >= max(30, limit / 3) {
                return after
            }
        }

        return endIdx
    }
}

// MARK: - TTS Worker Process

final class TTSWorker {
    private let pythonPath: String
    private let scriptPath: String
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutPipe: Pipe?
    private var readBuffer = Data()
    private let queue = DispatchQueue(label: "narrator.ttsworker")
    private var nextReqID = 1

    var onChunkReady: ((Int, Int, String) -> Void)?
    var onChunkError: ((Int, Int, String) -> Void)?
    var onExportProgress: ((Int, Int, Int) -> Void)?
    var onExportMerging: ((Int) -> Void)?
    var onExportDone: ((Int, Bool, Bool, String) -> Void)?

    init(pythonPath: String, scriptPath: String) {
        self.pythonPath = pythonPath
        self.scriptPath = scriptPath
    }

    func startIfNeeded() {
        queue.sync {
            if let proc = process, proc.isRunning { return }
            launchProcess()
        }
    }

    private func launchProcess() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = ["-u", scriptPath]

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutPipe = outPipe
        self.readBuffer = Data()

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.queue.async {
                self?.handleStdoutData(data)
            }
        }

        proc.terminationHandler = { [weak self] _ in
            self?.queue.async {
                self?.process = nil
                self?.stdinHandle = nil
            }
        }

        do {
            try proc.run()
            self.process = proc
        } catch {
            NSLog("Narrator: Failed to start tts_worker: \(error)")
        }
    }

    private func handleStdoutData(_ data: Data) {
        readBuffer.append(data)
        while let newlineRange = readBuffer.range(of: Data([0x0A])) {
            let lineData = readBuffer.subdata(in: 0..<newlineRange.lowerBound)
            readBuffer.removeSubrange(0...newlineRange.lowerBound)
            guard !lineData.isEmpty else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            if obj["ready"] != nil { continue }
            if let msgType = obj["type"] as? String {
                let exportID = (obj["export_id"] as? Int) ?? 0
                if msgType == "export_progress" {
                    let done = (obj["done"] as? Int) ?? 0
                    let total = (obj["total"] as? Int) ?? 1
                    DispatchQueue.main.async { [weak self] in
                        self?.onExportProgress?(exportID, done, total)
                    }
                } else if msgType == "export_merging" {
                    DispatchQueue.main.async { [weak self] in
                        self?.onExportMerging?(exportID)
                    }
                } else if msgType == "export_done" {
                    let ok = (obj["ok"] as? Bool) ?? false
                    let cancelled = (obj["cancelled"] as? Bool) ?? false
                    let detail = ok ? ((obj["out"] as? String) ?? "") : ((obj["error"] as? String) ?? "导出失败")
                    DispatchQueue.main.async { [weak self] in
                        self?.onExportDone?(exportID, ok, cancelled, detail)
                    }
                }
                continue
            }
            guard let session = obj["session"] as? Int,
                  let index = obj["index"] as? Int else {
                continue
            }
            let ok = (obj["ok"] as? Bool) ?? false
            if ok, let outPath = obj["out"] as? String {
                DispatchQueue.main.async { [weak self] in
                    self?.onChunkReady?(session, index, outPath)
                }
            } else {
                let err = (obj["error"] as? String) ?? "语音合成失败"
                DispatchQueue.main.async { [weak self] in
                    self?.onChunkError?(session, index, err)
                }
            }
        }
    }

    func requestSynthesis(session: Int, index: Int, text: String, voice: String, rateString: String, outPath: String) {
        let payload: [String: Any] = [
            "id": nextReqID,
            "session": session,
            "index": index,
            "text": text,
            "voice": voice,
            "rate": rateString,
            "out": outPath,
        ]
        sendPayload(payload)
    }

    func requestExport(exportID: Int, chunks: [String], voice: String, rateString: String, bitrate: String, outPath: String) {
        let payload: [String: Any] = [
            "cmd": "export",
            "export_id": exportID,
            "chunks": chunks,
            "voice": voice,
            "rate": rateString,
            "bitrate": bitrate,
            "out": outPath,
        ]
        sendPayload(payload)
    }

    func cancelPlayback() {
        sendPayload(["cmd": "cancel_playback"])
    }

    func cancelExport() {
        sendPayload(["cmd": "cancel_export"])
    }

    private func sendPayload(_ payload: [String: Any]) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.process == nil || !(self.process?.isRunning ?? false) {
                self.launchProcess()
            }
            guard let handle = self.stdinHandle else { return }
            self.nextReqID += 1
            guard var json = try? JSONSerialization.data(withJSONObject: payload) else { return }
            json.append(0x0A)
            do {
                try handle.write(contentsOf: json)
            } catch {
                NSLog("Narrator: Failed writing to tts_worker: \(error)")
            }
        }
    }

    func shutdown() {
        queue.sync {
            if let handle = stdinHandle {
                if var quitData = try? JSONSerialization.data(withJSONObject: ["cmd": "quit"]) {
                    quitData.append(0x0A)
                    try? handle.write(contentsOf: quitData)
                }
                try? handle.close()
            }
            process?.terminate()
            process = nil
            stdinHandle = nil
        }
    }
}

// MARK: - YouTube Converter Process

final class YouTubeConverter {
    private let pythonPath: String
    private let scriptPath: String
    private var process: Process?
    private var readBuffer = Data()
    private let queue = DispatchQueue(label: "voicetube.ytconverter")

    var onStatus: ((String) -> Void)?
    var onDone: ((Bool, String, String, Int, Int) -> Void)? // (ok, pathOrError, filename, chars, elapsed)

    init(pythonPath: String, scriptPath: String) {
        self.pythonPath = pythonPath
        self.scriptPath = scriptPath
    }

    func start(inputText: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelLocked()

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: self.pythonPath)
            proc.arguments = ["-u", self.scriptPath, inputText]

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            self.readBuffer = Data()

            var deliveredDone = false

            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                self?.queue.async {
                    guard let self = self else { return }
                    self.readBuffer.append(data)
                    while let nl = self.readBuffer.range(of: Data([0x0A])) {
                        let lineData = self.readBuffer.subdata(in: 0..<nl.lowerBound)
                        self.readBuffer.removeSubrange(0...nl.lowerBound)
                        guard !lineData.isEmpty,
                              let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                            continue
                        }
                        let stage = (obj["stage"] as? String) ?? ""
                        if stage == "done" {
                            deliveredDone = true
                            let ok = (obj["ok"] as? Bool) ?? false
                            let pathOrErr = ok
                                ? ((obj["txt_path"] as? String) ?? "")
                                : ((obj["error"] as? String) ?? "转换失败")
                            let filename = (obj["filename"] as? String) ?? ""
                            let chars = (obj["chars"] as? Int) ?? 0
                            let elapsed = (obj["elapsed_seconds"] as? Int) ?? 0
                            DispatchQueue.main.async { [weak self] in
                                self?.onDone?(ok, pathOrErr, filename, chars, elapsed)
                            }
                        } else if let msg = obj["message"] as? String {
                            DispatchQueue.main.async { [weak self] in
                                self?.onStatus?(msg)
                            }
                        }
                    }
                }
            }

            proc.terminationHandler = { [weak self] finishedProc in
                self?.queue.async {
                    guard let self = self else { return }
                    if self.process === finishedProc {
                        self.process = nil
                    }
                    if !deliveredDone {
                        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        let errStr = String(data: errData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let msg = errStr.isEmpty ? "转换已中止" : errStr
                        DispatchQueue.main.async { [weak self] in
                            self?.onDone?(false, msg, "", 0, 0)
                        }
                    }
                }
            }

            do {
                try proc.run()
                self.process = proc
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.onDone?(false, "无法启动 YouTube 转换脚本：\(error.localizedDescription)", "", 0, 0)
                }
            }
        }
    }

    func cancel() {
        queue.async { [weak self] in
            self?.cancelLocked()
        }
    }

    private func cancelLocked() {
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
    }
}

// MARK: - Accessible Window & TextView (Tab Focus Loop)

final class NarratorWindow: NSWindow {
    var onTabKey: ((Bool) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && event.keyCode == 48 { // Tab key
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            if mods.isEmpty {
                let isShift = event.modifierFlags.contains(.shift)
                if let handler = onTabKey, handler(isShift) {
                    return
                }
            }
        }
        super.sendEvent(event)
    }
}

final class FocusableButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }

    override func keyDown(with event: NSEvent) {
        // Space (49) or Return (36) activates the focused button
        if event.keyCode == 49 || event.keyCode == 36 {
            performClick(nil)
            return
        }
        super.keyDown(with: event)
    }
}

final class FocusablePopUpButton: NSPopUpButton {
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }
}

final class AccessibleTextView: NSTextView {
    override func insertTab(_ sender: Any?) {
        // Never insert tab whitespace; focus cycling is handled by NarratorWindow
        if let win = self.window as? NarratorWindow {
            _ = win.onTabKey?(false)
        }
    }

    override func insertBacktab(_ sender: Any?) {
        if let win = self.window as? NarratorWindow {
            _ = win.onTabKey?(true)
        }
    }
}

// MARK: - Voice Catalog

struct VoiceEntry {
    let shortName: String
    let locale: String
    let gender: String
    let displayName: String
}

struct LanguageGroup {
    let locale: String
    let displayName: String
    let voices: [VoiceEntry]
}

enum VoiceCatalog {
    static let defaultLocale = "zh-CN"
    static let defaultVoice = "zh-CN-YunxiNeural"

    private static let priorityLocales = [
        "zh-CN", "zh-HK", "zh-TW",
        "en-US", "en-GB", "en-AU",
        "ja-JP", "ko-KR",
        "fr-FR", "de-DE", "es-ES", "ru-RU", "pt-BR", "it-IT", "ar-SA",
    ]

    private static let zhVoiceNames: [String: String] = [
        "zh-CN-YunxiNeural": "云希",
        "zh-CN-XiaoxiaoNeural": "晓晓",
        "zh-CN-XiaoyiNeural": "晓伊",
        "zh-CN-YunjianNeural": "云健",
        "zh-CN-YunxiaNeural": "云夏",
        "zh-CN-YunyangNeural": "云扬",
        "zh-CN-liaoning-XiaobeiNeural": "晓北（东北）",
        "zh-CN-shaanxi-XiaoniNeural": "晓妮（陕西）",
        "zh-HK-HiuGaaiNeural": "晓佳（粤语）",
        "zh-HK-HiuMaanNeural": "晓曼（粤语）",
        "zh-HK-WanLungNeural": "云龙（粤语）",
        "zh-TW-HsiaoChenNeural": "晓臻（台湾）",
        "zh-TW-HsiaoYuNeural": "晓雨（台湾）",
        "zh-TW-YunJheNeural": "云哲（台湾）",
    ]

    private static let localeOverrides: [String: String] = [
        "zh-CN": "中文（普通话）",
        "zh-HK": "中文（粤语·香港）",
        "zh-TW": "中文（台湾）",
        "en-US": "英语（美国）",
        "en-GB": "英语（英国）",
        "en-AU": "英语（澳大利亚）",
        "ja-JP": "日语（日本）",
        "ko-KR": "韩语（韩国）",
    ]

    static func load(from jsonPath: String) -> [LanguageGroup] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: jsonPath)),
              let rawList = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            let fallback = VoiceEntry(
                shortName: defaultVoice,
                locale: defaultLocale,
                gender: "Male",
                displayName: "云希（男声）"
            )
            return [LanguageGroup(locale: defaultLocale, displayName: "中文（普通话）", voices: [fallback])]
        }

        let zhLocale = Locale(identifier: "zh_Hans")
        var grouped: [String: [VoiceEntry]] = [:]

        for item in rawList {
            guard let shortName = item["ShortName"] as? String,
                  let locale = item["Locale"] as? String else { continue }
            let gender = (item["Gender"] as? String) ?? ""
            let genderLabel = gender == "Male" ? "男声" : (gender == "Female" ? "女声" : "")

            let baseName: String
            if let mapped = zhVoiceNames[shortName] {
                baseName = mapped
            } else {
                let parts = shortName.components(separatedBy: "-")
                var rawName = parts.last ?? shortName
                rawName = rawName.replacingOccurrences(of: "MultilingualNeural", with: " 多语言")
                rawName = rawName.replacingOccurrences(of: "Neural", with: "")
                baseName = rawName
            }

            let display = genderLabel.isEmpty ? baseName : "\(baseName)（\(genderLabel)）"
            let entry = VoiceEntry(shortName: shortName, locale: locale, gender: gender, displayName: display)
            grouped[locale, default: []].append(entry)
        }

        var groups: [LanguageGroup] = []
        for (locale, var list) in grouped {
            // Put Yunxi first in zh-CN; otherwise sort alphabetically
            list.sort { a, b in
                if a.shortName == defaultVoice { return true }
                if b.shortName == defaultVoice { return false }
                return a.displayName < b.displayName
            }
            let locName: String
            if let custom = localeOverrides[locale] {
                locName = custom
            } else if let localized = zhLocale.localizedString(forIdentifier: locale), !localized.isEmpty {
                locName = localized
            } else {
                locName = locale
            }
            groups.append(LanguageGroup(locale: locale, displayName: locName, voices: list))
        }

        groups.sort { a, b in
            let ia = priorityLocales.firstIndex(of: a.locale)
            let ib = priorityLocales.firstIndex(of: b.locale)
            switch (ia, ib) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.displayName.localizedCompare(b.displayName) == .orderedAscending
            }
        }
        return groups
    }
}

// MARK: - Playback Controller

struct SpeedOption {
    let label: String
    let value: Float
    let edgeRate: String
}

final class NarratorController: NSObject, NSWindowDelegate, AVAudioPlayerDelegate, NSTextViewDelegate {
    let speedOptions: [SpeedOption] = [
        SpeedOption(label: "0.75 倍速", value: 0.75, edgeRate: "-25%"),
        SpeedOption(label: "1.0 倍速（标准）", value: 1.0, edgeRate: "+0%"),
        SpeedOption(label: "1.15 倍速", value: 1.15, edgeRate: "+15%"),
        SpeedOption(label: "1.25 倍速", value: 1.25, edgeRate: "+25%"),
        SpeedOption(label: "1.5 倍速", value: 1.5, edgeRate: "+50%"),
        SpeedOption(label: "1.75 倍速", value: 1.75, edgeRate: "+75%"),
        SpeedOption(label: "2.0 倍速", value: 2.0, edgeRate: "+100%"),
    ]

    private var window: NarratorWindow!
    private var playPauseButton: NSButton!
    private var rewindButton: NSButton!
    private var forwardButton: NSButton!
    private var stopButton: NSButton!
    private var languagePopup: NSPopUpButton!
    private var voicePopup: NSPopUpButton!
    private var speedPopup: NSPopUpButton!
    private var convertButton: NSButton!
    private var exportButton: NSButton!
    private var clearButton: NSButton!
    private var statusLabel: NSTextField!
    private var countLabel: NSTextField!
    private var textView: AccessibleTextView!

    private let worker: TTSWorker
    private let converter: YouTubeConverter
    private let tempDir: URL
    private let languageGroups: [LanguageGroup]
    private var selectedLanguageIndex: Int = 0
    private var selectedVoiceIndex: Int = 0

    private var sessionID: Int = 0
    private var exportID: Int = 0
    private var isExporting: Bool = false
    private var isConverting: Bool = false
    private var chunks: [String] = []
    private var currentIndex: Int = 0
    private var readyFiles: [Int: (path: String, speed: Float)] = [:]
    private var inFlightIndices: Set<Int> = []
    private var inFlightSpeeds: [Int: Float] = [:]
    private var audioPlayer: AVAudioPlayer?
    private var currentChunkSynthesizedSpeed: Float = 1.5
    private var selectedSpeedIndex: Int = 4 // 1.5x default
    private var isPlaying: Bool = false
    private var isPaused: Bool = false
    private var lastPlayedText: String = ""
    private var pendingSeekWorkItem: DispatchWorkItem?

    private let prefetchAhead = 2

    init(pythonPath: String, scriptPath: String, voicesPath: String, ytPythonPath: String, ytScriptPath: String) {
        self.worker = TTSWorker(pythonPath: pythonPath, scriptPath: scriptPath)
        self.converter = YouTubeConverter(pythonPath: ytPythonPath, scriptPath: ytScriptPath)
        self.languageGroups = VoiceCatalog.load(from: voicesPath)
        if let zhIdx = self.languageGroups.firstIndex(where: { $0.locale == VoiceCatalog.defaultLocale }) {
            self.selectedLanguageIndex = zhIdx
            if let yunxiIdx = self.languageGroups[zhIdx].voices.firstIndex(where: { $0.shortName == VoiceCatalog.defaultVoice }) {
                self.selectedVoiceIndex = yunxiIdx
            }
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        self.tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("VoiceTube-\(pid)", isDirectory: true)
        super.init()
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        worker.onChunkReady = { [weak self] session, index, path in
            self?.handleChunkReady(session: session, index: index, path: path)
        }
        worker.onChunkError = { [weak self] session, index, err in
            self?.handleChunkError(session: session, index: index, err: err)
        }
        worker.onExportProgress = { [weak self] expID, done, total in
            self?.handleExportProgress(exportID: expID, done: done, total: total)
        }
        worker.onExportMerging = { [weak self] expID in
            self?.handleExportMerging(exportID: expID)
        }
        worker.onExportDone = { [weak self] expID, ok, cancelled, detail in
            self?.handleExportDone(exportID: expID, ok: ok, cancelled: cancelled, detail: detail)
        }
        converter.onStatus = { [weak self] msg in
            guard let self = self, self.isConverting else { return }
            self.statusLabel.stringValue = msg
        }
        converter.onDone = { [weak self] ok, pathOrErr, filename, chars, elapsed in
            self?.handleConvertDone(ok: ok, pathOrError: pathOrErr, filename: filename, chars: chars, elapsed: elapsed)
        }
        worker.startIfNeeded()
        setupRemoteMediaControls()
        buildUI()
    }

    // MARK: - macOS Media Key (F8 Play/Pause)

    private func setupRemoteMediaControls() {
        let center = MPRemoteCommandCenter.shared()

        // Attach Play/Pause (F8) and Rewind/Forward (F7 / F9)
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                self.rewindOneMinute()
            }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                self.forwardOneMinute()
            }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [60]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                self.rewindOneMinute()
            }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [60]
        center.skipForwardCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                self.forwardOneMinute()
            }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                self.togglePlayPause()
            }
            return .success
        }

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                if !self.isPlaying {
                    self.togglePlayPause()
                }
            }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                if self.isPlaying {
                    self.pausePlayback()
                }
            }
            return .success
        }
    }

    private func updateNowPlayingState() {
        let infoCenter = MPNowPlayingInfoCenter.default()
        if isPlaying {
            var info: [String: Any] = [
                MPMediaItemPropertyTitle: "VoiceTube",
                MPMediaItemPropertyArtist: currentVoice.displayName,
                MPNowPlayingInfoPropertyPlaybackRate: Double(currentSpeed.value),
            ]
            if let player = audioPlayer {
                info[MPMediaItemPropertyPlaybackDuration] = player.duration
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
            }
            infoCenter.nowPlayingInfo = info
            infoCenter.playbackState = .playing
        } else if isPaused {
            var info = infoCenter.nowPlayingInfo ?? [
                MPMediaItemPropertyTitle: "VoiceTube",
                MPMediaItemPropertyArtist: currentVoice.displayName,
            ]
            info[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
            if let player = audioPlayer {
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
            }
            infoCenter.nowPlayingInfo = info
            infoCenter.playbackState = .paused
        } else {
            infoCenter.nowPlayingInfo = nil
            infoCenter.playbackState = .stopped
        }
    }

    private var currentSpeed: SpeedOption {
        speedOptions[selectedSpeedIndex]
    }

    private var currentLanguage: LanguageGroup {
        languageGroups[selectedLanguageIndex]
    }

    private var currentVoice: VoiceEntry {
        let voices = currentLanguage.voices
        return voices[min(selectedVoiceIndex, max(0, voices.count - 1))]
    }

    // MARK: - UI Setup

    private func buildUI() {
        let frame = NSRect(x: 0, y: 0, width: 880, height: 580)
        window = NarratorWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "VoiceTube"
        window.minSize = NSSize(width: 760, height: 400)
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.onTabKey = { [weak self] reverse in
            self?.cycleFocus(reverse: reverse) ?? false
        }

        let contentView = NSView(frame: frame)
        contentView.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = contentView

        // Controls Row
        playPauseButton = FocusableButton(title: "播放", target: self, action: #selector(togglePlayPause))
        playPauseButton.bezelStyle = .rounded
        playPauseButton.keyEquivalent = ""
        playPauseButton.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        playPauseButton.setAccessibilityLabel("播放")
        playPauseButton.setAccessibilityHelp("开始或暂停朗读文本框中的内容，快捷键 Command 加回车")
        playPauseButton.translatesAutoresizingMaskIntoConstraints = false

        rewindButton = FocusableButton(title: "快退", target: self, action: #selector(rewindOneMinute))
        rewindButton.bezelStyle = .rounded
        rewindButton.font = NSFont.systemFont(ofSize: 14)
        rewindButton.isEnabled = false
        rewindButton.setAccessibilityLabel("快退 1 分钟")
        rewindButton.setAccessibilityHelp("向后快退约 1 分钟，快捷键 Command 加左中括号")
        rewindButton.translatesAutoresizingMaskIntoConstraints = false

        forwardButton = FocusableButton(title: "快进", target: self, action: #selector(forwardOneMinute))
        forwardButton.bezelStyle = .rounded
        forwardButton.font = NSFont.systemFont(ofSize: 14)
        forwardButton.isEnabled = false
        forwardButton.setAccessibilityLabel("快进 1 分钟")
        forwardButton.setAccessibilityHelp("向前快进约 1 分钟，快捷键 Command 加右中括号")
        forwardButton.translatesAutoresizingMaskIntoConstraints = false

        stopButton = FocusableButton(title: "停止", target: self, action: #selector(stopPlayback))
        stopButton.bezelStyle = .rounded
        stopButton.font = NSFont.systemFont(ofSize: 14)
        stopButton.isEnabled = false
        stopButton.setAccessibilityLabel("停止")
        stopButton.setAccessibilityHelp("停止朗读并回到开头，快捷键 Command 加句号")
        stopButton.translatesAutoresizingMaskIntoConstraints = false

        let langTitle = NSTextField(labelWithString: "语言：")
        langTitle.font = NSFont.systemFont(ofSize: 14)
        langTitle.translatesAutoresizingMaskIntoConstraints = false

        languagePopup = FocusablePopUpButton(frame: .zero, pullsDown: false)
        for group in languageGroups {
            languagePopup.addItem(withTitle: group.displayName)
        }
        languagePopup.selectItem(at: selectedLanguageIndex)
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged)
        languagePopup.setAccessibilityLabel("语言")
        languagePopup.setAccessibilityHelp("选择朗读语言，共有 100 多种语言可选")
        languagePopup.translatesAutoresizingMaskIntoConstraints = false

        let voiceTitle = NSTextField(labelWithString: "语音：")
        voiceTitle.font = NSFont.systemFont(ofSize: 14)
        voiceTitle.translatesAutoresizingMaskIntoConstraints = false

        voicePopup = FocusablePopUpButton(frame: .zero, pullsDown: false)
        voicePopup.target = self
        voicePopup.action = #selector(voiceChanged)
        voicePopup.setAccessibilityLabel("语音")
        voicePopup.setAccessibilityHelp("选择当前语言下的微软语音朗读角色")
        voicePopup.translatesAutoresizingMaskIntoConstraints = false
        reloadVoicePopup()

        let speedTitle = NSTextField(labelWithString: "语速：")
        speedTitle.font = NSFont.systemFont(ofSize: 14)
        speedTitle.translatesAutoresizingMaskIntoConstraints = false

        speedPopup = FocusablePopUpButton(frame: .zero, pullsDown: false)
        for opt in speedOptions {
            speedPopup.addItem(withTitle: opt.label)
        }
        speedPopup.selectItem(at: selectedSpeedIndex)
        speedPopup.target = self
        speedPopup.action = #selector(speedChanged)
        speedPopup.setAccessibilityLabel("语速")
        speedPopup.setAccessibilityHelp("选择朗读语速，快捷键 Command 加加号或减号")
        speedPopup.translatesAutoresizingMaskIntoConstraints = false

        convertButton = FocusableButton(title: "Convert", target: self, action: #selector(convertOrCancelYouTube))
        convertButton.bezelStyle = .rounded
        convertButton.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        convertButton.setAccessibilityLabel("Convert")
        convertButton.setAccessibilityHelp("将文本框中的 YouTube 链接提取完整字幕并翻译成中文文稿，保存到文稿的 VoiceTube 文件夹，快捷键 Command 加 T")
        convertButton.translatesAutoresizingMaskIntoConstraints = false

        exportButton = FocusableButton(title: "导出 MP3", target: self, action: #selector(exportOrCancelMP3))
        exportButton.bezelStyle = .rounded
        exportButton.font = NSFont.systemFont(ofSize: 14)
        exportButton.setAccessibilityLabel("导出 MP3")
        exportButton.setAccessibilityHelp("将文本框内容导出为 128k 码率的 MP3 文件，默认 1.5 倍速，快捷键 Command 加 E")
        exportButton.translatesAutoresizingMaskIntoConstraints = false

        clearButton = FocusableButton(title: "清空", target: self, action: #selector(clearText))
        clearButton.bezelStyle = .rounded
        clearButton.font = NSFont.systemFont(ofSize: 14)
        clearButton.setAccessibilityLabel("清空文本")
        clearButton.setAccessibilityHelp("停止朗读并清空文本框中的所有文字，快捷键 Command Shift K")
        clearButton.translatesAutoresizingMaskIntoConstraints = false

        // Status Row
        statusLabel = NSTextField(labelWithString: "就绪，粘贴文字按播放收听，或粘贴 YouTube 链接按 Convert 转中文文稿")
        statusLabel.font = NSFont.systemFont(ofSize: 13)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setAccessibilityLabel("当前状态")
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        countLabel = NSTextField(labelWithString: "0 字")
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .right
        countLabel.setAccessibilityLabel("字数统计")
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        // Text Area
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        textView = AccessibleTextView()
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = NSFont.systemFont(ofSize: 16)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.setAccessibilityLabel("朗读文本框")
        textView.setAccessibilityHelp("在此粘贴需要朗读的文字，最多支持约十万字")

        scrollView.documentView = textView

        let topBar = NSStackView(views: [playPauseButton, rewindButton, forwardButton, stopButton, NSView(), convertButton, exportButton, clearButton])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let voiceBar = NSStackView(views: [langTitle, languagePopup, voiceTitle, voicePopup, speedTitle, speedPopup, NSView()])
        voiceBar.orientation = .horizontal
        voiceBar.alignment = .centerY
        voiceBar.spacing = 8
        voiceBar.translatesAutoresizingMaskIntoConstraints = false

        let statusBar = NSStackView(views: [statusLabel, countLabel])
        statusBar.orientation = .horizontal
        statusBar.alignment = .centerY
        statusBar.spacing = 12
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        contentView.addSubview(topBar)
        contentView.addSubview(voiceBar)
        contentView.addSubview(scrollView)
        contentView.addSubview(statusBar)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 14),
            topBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            topBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),

            voiceBar.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            voiceBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            voiceBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),

            playPauseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 78),
            rewindButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            forwardButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            stopButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            convertButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 86),
            exportButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 86),
            clearButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            languagePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 160),
            voicePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),

            scrollView.topAnchor.constraint(equalTo: voiceBar.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            scrollView.bottomAnchor.constraint(equalTo: statusBar.topAnchor, constant: -10),

            statusBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            statusBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            statusBar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
        ])

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
    }

    private func cycleFocus(reverse: Bool) -> Bool {
        let allControls: [NSView] = [
            playPauseButton, rewindButton, forwardButton, stopButton,
            convertButton, exportButton, clearButton,
            languagePopup, voicePopup, speedPopup,
            textView,
        ]
        let focusable = allControls.filter { view in
            if let ctrl = view as? NSControl {
                return ctrl.isEnabled
            }
            return true
        }
        guard !focusable.isEmpty else { return false }

        let current = window.firstResponder
        let currentIdx = focusable.firstIndex { view in
            if current === view { return true }
            if let respView = current as? NSView, respView.isDescendant(of: view) {
                return true
            }
            return false
        }

        let nextIdx: Int
        if let idx = currentIdx {
            nextIdx = reverse
                ? (idx - 1 + focusable.count) % focusable.count
                : (idx + 1) % focusable.count
        } else {
            nextIdx = reverse ? focusable.count - 1 : 0
        }

        let target = focusable[nextIdx]
        window.makeFirstResponder(target)
        return true
    }

    func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Actions

    @objc func togglePlayPause() {
        if isPlaying {
            pausePlayback()
        } else if isPaused {
            let currentText = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if currentText == lastPlayedText && !chunks.isEmpty {
                resumePlayback()
            } else {
                startNewPlayback()
            }
        } else {
            startNewPlayback()
        }
    }

    private func startNewPlayback() {
        let rawText = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawText.isEmpty else {
            statusLabel.stringValue = "文本框为空，请先粘贴需要朗读的文字"
            NSSound.beep()
            return
        }

        if rawText.count > TextChunker.maxCharacters {
            statusLabel.stringValue = "文本超过 12 万字上限，请精简后再试"
            NSSound.beep()
            return
        }

        stopInternal(resetStatus: false)
        lastPlayedText = rawText
        sessionID += 1
        let activeSession = sessionID
        statusLabel.stringValue = "正在分段并连接 \(currentVoice.displayName)..."
        playPauseButton.title = "暂停"
        playPauseButton.setAccessibilityLabel("暂停")
        rewindButton.isEnabled = true
        forwardButton.isEnabled = true
        stopButton.isEnabled = true
        isPlaying = true
        isPaused = false
        updateNowPlayingState()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let splitChunks = TextChunker.split(rawText)
            DispatchQueue.main.async {
                guard let self = self, self.sessionID == activeSession else { return }
                guard !splitChunks.isEmpty else {
                    self.stopInternal(resetStatus: false)
                    self.statusLabel.stringValue = "未找到可朗读的文字"
                    return
                }
                self.chunks = splitChunks
                self.currentIndex = 0
                self.schedulePrefetch()
                self.playCurrentChunkIfReady()
            }
        }
    }

    private func pausePlayback() {
        isPlaying = false
        isPaused = true
        audioPlayer?.pause()
        playPauseButton.title = "继续"
        playPauseButton.setAccessibilityLabel("继续播放")
        statusLabel.stringValue = "已暂停（第 \(currentIndex + 1) / \(max(chunks.count, 1)) 段）"
        updateNowPlayingState()
    }

    private func resumePlayback() {
        isPlaying = true
        isPaused = false
        updateNowPlayingState()
        playPauseButton.title = "暂停"
        playPauseButton.setAccessibilityLabel("暂停")
        if let player = audioPlayer {
            applyLiveRateIfNeeded(to: player)
            player.play()
            statusLabel.stringValue = "正在朗读 第 \(currentIndex + 1) / \(chunks.count) 段（\(currentVoice.displayName) · \(currentSpeed.label)）"
        } else {
            schedulePrefetch()
            playCurrentChunkIfReady()
        }
    }

    @objc func stopPlayback() {
        stopInternal(resetStatus: true)
    }

    private func stopInternal(resetStatus: Bool) {
        pendingSeekWorkItem?.cancel()
        pendingSeekWorkItem = nil
        sessionID += 1
        worker.cancelPlayback()
        isPlaying = false
        isPaused = false
        audioPlayer?.stop()
        audioPlayer = nil
        chunks.removeAll()
        currentIndex = 0
        inFlightIndices.removeAll()
        inFlightSpeeds.removeAll()
        cleanupReadyFiles()
        playPauseButton.title = "播放"
        playPauseButton.setAccessibilityLabel("播放")
        rewindButton.isEnabled = false
        forwardButton.isEnabled = false
        stopButton.isEnabled = false
        updateNowPlayingState()
        if resetStatus {
            statusLabel.stringValue = "已停止"
        }
    }

    @objc func rewindOneMinute() {
        seekByChars(deltaChars: -360)
    }

    @objc func forwardOneMinute() {
        seekByChars(deltaChars: 360)
    }

    private func seekByChars(deltaChars: Int) {
        guard !chunks.isEmpty else { return }

        // Pure character-based jump in memory: instant even on rapid repeated presses
        let stepTarget = abs(deltaChars)
        var target = currentIndex

        if deltaChars < 0 {
            if currentIndex == 0 {
                if let player = audioPlayer {
                    player.currentTime = 0
                }
                updateSeekStatus(label: "已回到开头")
                return
            }
            var accumulated = 0
            target = currentIndex - 1
            while target > 0 {
                accumulated += chunks[target].count
                if accumulated >= stepTarget {
                    break
                }
                target -= 1
            }
            jumpToChunkDebounced(target, actionNote: "已快退约 1 分钟")
        } else {
            if currentIndex >= chunks.count - 1 {
                stopInternal(resetStatus: false)
                statusLabel.stringValue = "已到达末尾，朗读完成"
                return
            }
            var accumulated = 0
            target = currentIndex + 1
            while target < chunks.count - 1 {
                accumulated += chunks[target].count
                if accumulated >= stepTarget {
                    break
                }
                target += 1
            }
            jumpToChunkDebounced(target, actionNote: "已快进约 1 分钟")
        }
    }

    private func updateSeekStatus(label: String) {
        if isPlaying {
            statusLabel.stringValue = "\(label) · 正在朗读 第 \(currentIndex + 1) / \(chunks.count) 段（\(currentVoice.displayName) · \(currentSpeed.label)）"
        } else if isPaused {
            statusLabel.stringValue = "\(label) · 已暂停（第 \(currentIndex + 1) / \(chunks.count) 段）"
        }
    }

    private func jumpToChunkDebounced(_ targetIndex: Int, actionNote: String) {
        let clamped = max(0, min(chunks.count - 1, targetIndex))
        pendingSeekWorkItem?.cancel()
        pendingSeekWorkItem = nil

        sessionID += 1
        let activeSession = sessionID
        worker.cancelPlayback()
        audioPlayer?.stop()
        audioPlayer = nil
        inFlightIndices.removeAll()
        inFlightSpeeds.removeAll()
        cleanupReadyFiles()
        currentIndex = clamped

        if isPlaying {
            statusLabel.stringValue = "\(actionNote) · 跳至第 \(currentIndex + 1) / \(chunks.count) 段..."
            // Short 250ms debounce so rapid multi-presses (e.g. 10x fast-forward) only synthesize the final landing spot
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.isPlaying, self.sessionID == activeSession else { return }
                self.requestCurrentChunkOnly()
            }
            pendingSeekWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        } else if isPaused {
            statusLabel.stringValue = "\(actionNote) · 已暂停（第 \(currentIndex + 1) / \(chunks.count) 段）"
        }
    }

    private func requestCurrentChunkOnly() {
        guard !chunks.isEmpty, currentIndex < chunks.count else { return }
        let idx = currentIndex
        if readyFiles[idx] != nil {
            playCurrentChunkIfReady()
            return
        }
        if !inFlightIndices.contains(idx) {
            inFlightIndices.insert(idx)
            inFlightSpeeds[idx] = currentSpeed.value
            let fileURL = tempDir.appendingPathComponent("s\(sessionID)_c\(idx)_\(Int(currentSpeed.value * 100)).mp3")
            worker.requestSynthesis(
                session: sessionID,
                index: idx,
                text: chunks[idx],
                voice: currentVoice.shortName,
                rateString: currentSpeed.edgeRate,
                outPath: fileURL.path
            )
        }
    }

    private func reloadVoicePopup() {
        voicePopup.removeAllItems()
        for v in currentLanguage.voices {
            voicePopup.addItem(withTitle: v.displayName)
        }
        selectedVoiceIndex = min(selectedVoiceIndex, max(0, currentLanguage.voices.count - 1))
        voicePopup.selectItem(at: selectedVoiceIndex)
    }

    @objc func languageChanged() {
        selectedLanguageIndex = max(0, languagePopup.indexOfSelectedItem)
        selectedVoiceIndex = 0
        reloadVoicePopup()
        handleVoiceUpdate()
    }

    @objc func voiceChanged() {
        selectedVoiceIndex = max(0, voicePopup.indexOfSelectedItem)
        handleVoiceUpdate()
    }

    private func handleVoiceUpdate() {
        // Discard prefetched future chunks synthesized with the old voice
        if !chunks.isEmpty {
            let futureKeys = readyFiles.keys.filter { $0 > currentIndex }
            for k in futureKeys {
                if let entry = readyFiles.removeValue(forKey: k) {
                    try? FileManager.default.removeItem(atPath: entry.path)
                }
            }
            if isPlaying {
                statusLabel.stringValue = "正在朗读 第 \(currentIndex + 1) / \(chunks.count) 段（\(currentVoice.displayName) · \(currentSpeed.label)）"
                schedulePrefetch()
            } else if isPaused {
                statusLabel.stringValue = "已切换为 \(currentVoice.displayName) · 已暂停（第 \(currentIndex + 1) / \(chunks.count) 段）"
            }
        } else {
            statusLabel.stringValue = "已选择：\(currentLanguage.displayName) · \(currentVoice.displayName)"
        }
    }

    @objc func speedChanged() {
        selectedSpeedIndex = speedPopup.indexOfSelectedItem
        handleSpeedUpdate()
    }

    @objc func increaseSpeed() {
        if selectedSpeedIndex < speedOptions.count - 1 {
            selectedSpeedIndex += 1
            speedPopup.selectItem(at: selectedSpeedIndex)
            handleSpeedUpdate()
        }
    }

    @objc func decreaseSpeed() {
        if selectedSpeedIndex > 0 {
            selectedSpeedIndex -= 1
            speedPopup.selectItem(at: selectedSpeedIndex)
            handleSpeedUpdate()
        }
    }

    private func handleSpeedUpdate() {
        // Immediately adjust currently playing chunk's rate smoothly
        if let player = audioPlayer {
            applyLiveRateIfNeeded(to: player)
        }
        // Discard prefetched future chunks synthesized at the old speed so upcoming chunks use native Neural rate
        if !chunks.isEmpty {
            let futureKeys = readyFiles.keys.filter { $0 > currentIndex }
            for k in futureKeys {
                if let entry = readyFiles.removeValue(forKey: k) {
                    try? FileManager.default.removeItem(atPath: entry.path)
                }
            }
            if isPlaying {
                statusLabel.stringValue = "正在朗读 第 \(currentIndex + 1) / \(chunks.count) 段（\(currentVoice.displayName) · \(currentSpeed.label)）"
                schedulePrefetch()
            }
        }
    }

    private func applyLiveRateIfNeeded(to player: AVAudioPlayer) {
        player.enableRate = true
        let ratio = currentSpeed.value / max(currentChunkSynthesizedSpeed, 0.5)
        player.rate = max(0.5, min(2.0, ratio))
    }

    @objc func clearText() {
        stopInternal(resetStatus: false)
        textView.string = ""
        lastPlayedText = ""
        updateCharCount()
        statusLabel.stringValue = "已清空，请粘贴文字"
        window.makeFirstResponder(textView)
    }

    // MARK: - MP3 Export

    private func suggestedFilename(from rawText: String) -> String {
        let lines = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let firstNonEmpty = lines.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        var cleanedTitle = TextChunker.cleanForSpeech(firstNonEmpty)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Replace characters forbidden in macOS filenames
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        cleanedTitle = cleanedTitle.components(separatedBy: forbidden).joined(separator: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if cleanedTitle.isEmpty {
            cleanedTitle = "VoiceTube朗读"
        } else if cleanedTitle.count > 40 {
            cleanedTitle = String(cleanedTitle.prefix(40)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleanedTitle + ".mp3"
    }

    @objc func exportOrCancelMP3() {
        if isExporting {
            worker.cancelExport()
            statusLabel.stringValue = "正在取消导出..."
            return
        }

        let rawText = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawText.isEmpty else {
            statusLabel.stringValue = "文本框为空，请先粘贴需要导出的文字"
            NSSound.beep()
            return
        }
        if rawText.count > TextChunker.maxCharacters {
            statusLabel.stringValue = "文本超过 12 万字上限，请精简后再导出"
            NSSound.beep()
            return
        }

        let panel = NSSavePanel()
        panel.title = "导出为 MP3"
        panel.prompt = "导出"
        panel.nameFieldLabel = "文件名："
        panel.nameFieldStringValue = suggestedFilename(from: rawText)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [UTType.mp3]
        } else {
            panel.allowedFileTypes = ["mp3"]
        }

        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .OK, let targetURL = panel.url else { return }
            self.startExport(rawText: rawText, to: targetURL)
        }
    }

    private func startExport(rawText: String, to targetURL: URL) {
        exportID += 1
        let activeExportID = exportID
        let rateStr = currentSpeed.edgeRate
        let speedLabel = currentSpeed.label

        isExporting = true
        exportButton.title = "取消导出"
        exportButton.setAccessibilityLabel("取消导出")
        statusLabel.stringValue = "正在分段准备导出 MP3（\(currentVoice.displayName) · \(speedLabel) · 128k）..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let exportChunks = TextChunker.split(rawText)
            DispatchQueue.main.async {
                guard let self = self, self.isExporting, self.exportID == activeExportID else { return }
                guard !exportChunks.isEmpty else {
                    self.finishExportUI()
                    self.statusLabel.stringValue = "未找到可导出的正文文字"
                    return
                }
                self.statusLabel.stringValue = "正在导出 MP3：第 0 / \(exportChunks.count) 段（\(self.currentVoice.displayName) · \(speedLabel) · 128k）"
                self.worker.requestExport(
                    exportID: activeExportID,
                    chunks: exportChunks,
                    voice: self.currentVoice.shortName,
                    rateString: rateStr,
                    bitrate: "128k",
                    outPath: targetURL.path
                )
            }
        }
    }

    private func handleExportProgress(exportID: Int, done: Int, total: Int) {
        guard isExporting && exportID == self.exportID else { return }
        let pct = Int((Double(done) / Double(max(total, 1))) * 100.0)
        statusLabel.stringValue = "正在导出 MP3：第 \(done) / \(total) 段（\(pct)%）"
    }

    private func handleExportMerging(exportID: Int) {
        guard isExporting && exportID == self.exportID else { return }
        statusLabel.stringValue = "语音合成完成，正在合并编码为 128k MP3..."
    }

    private func handleExportDone(exportID: Int, ok: Bool, cancelled: Bool, detail: String) {
        guard exportID == self.exportID else { return }
        finishExportUI()
        if ok {
            let filename = URL(fileURLWithPath: detail).lastPathComponent
            statusLabel.stringValue = "导出完成：\(filename)（128k MP3）"
            NSSound(named: NSSound.Name("Glass"))?.play()
        } else if cancelled {
            statusLabel.stringValue = "已取消导出"
        } else {
            statusLabel.stringValue = "导出失败：\(detail)"
            NSSound.beep()
        }
    }

    private func finishExportUI() {
        isExporting = false
        exportButton.title = "导出 MP3"
        exportButton.setAccessibilityLabel("导出 MP3")
    }

    // MARK: - YouTube Convert

    @objc func convertOrCancelYouTube() {
        if isConverting {
            converter.cancel()
            finishConvertUI()
            statusLabel.stringValue = "已取消 YouTube 转换"
            return
        }

        let rawText = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawText.isEmpty else {
            statusLabel.stringValue = "文本框为空，请先粘贴 YouTube 视频链接"
            NSSound.beep()
            return
        }

        isConverting = true
        convertButton.title = "取消转换"
        convertButton.setAccessibilityLabel("取消转换")
        statusLabel.stringValue = "正在启动 YouTube 字幕提取与中文翻译..."
        converter.start(inputText: rawText)
    }

    private func handleConvertDone(ok: Bool, pathOrError: String, filename: String, chars: Int, elapsed: Int) {
        guard isConverting else { return }
        finishConvertUI()
        if ok {
            if let content = try? String(contentsOfFile: pathOrError, encoding: .utf8) {
                stopInternal(resetStatus: false)
                textView.string = content
                updateCharCount()
            }
            statusLabel.stringValue = "转换完成：已保存到 文稿/VoiceTube/\(filename)（\(chars) 字，耗时 \(elapsed) 秒），可直接按播放收听"
            NSSound(named: NSSound.Name("Glass"))?.play()
        } else {
            statusLabel.stringValue = "转换失败：\(pathOrError)"
            NSSound.beep()
        }
    }

    private func finishConvertUI() {
        isConverting = false
        convertButton.title = "Convert"
        convertButton.setAccessibilityLabel("Convert")
    }

    // MARK: - Chunk Prefetch & Playback

    private func schedulePrefetch() {
        guard !chunks.isEmpty else { return }
        let end = min(chunks.count - 1, currentIndex + prefetchAhead)
        guard currentIndex <= end else { return }

        for idx in currentIndex...end {
            if readyFiles[idx] != nil || inFlightIndices.contains(idx) {
                continue
            }
            inFlightIndices.insert(idx)
            inFlightSpeeds[idx] = currentSpeed.value
            let fileURL = tempDir.appendingPathComponent("s\(sessionID)_c\(idx)_\(Int(currentSpeed.value * 100)).mp3")
            worker.requestSynthesis(
                session: sessionID,
                index: idx,
                text: chunks[idx],
                voice: currentVoice.shortName,
                rateString: currentSpeed.edgeRate,
                outPath: fileURL.path
            )
        }
    }

    private func handleChunkReady(session: Int, index: Int, path: String) {
        guard session == sessionID else {
            try? FileManager.default.removeItem(atPath: path)
            return
        }
        inFlightIndices.remove(index)
        let synthSpeed = inFlightSpeeds.removeValue(forKey: index) ?? currentSpeed.value
        if index < currentIndex {
            try? FileManager.default.removeItem(atPath: path)
            return
        }
        readyFiles[index] = (path: path, speed: synthSpeed)
        if isPlaying && audioPlayer == nil && index == currentIndex {
            playCurrentChunkIfReady()
        }
    }

    private func handleChunkError(session: Int, index: Int, err: String) {
        guard session == sessionID else { return }
        inFlightIndices.remove(index)
        if index == currentIndex && isPlaying {
            statusLabel.stringValue = "第 \(index + 1) 段合成失败：\(err)"
            isPlaying = false
            isPaused = true
            playPauseButton.title = "重试"
            playPauseButton.setAccessibilityLabel("重试播放")
        }
    }

    private func playCurrentChunkIfReady() {
        guard isPlaying else { return }
        guard currentIndex < chunks.count else {
            stopInternal(resetStatus: false)
            statusLabel.stringValue = "朗读完成"
            return
        }

        guard let entry = readyFiles[currentIndex] else {
            statusLabel.stringValue = "正在缓冲 第 \(currentIndex + 1) / \(chunks.count) 段..."
            schedulePrefetch()
            return
        }

        do {
            let url = URL(fileURLWithPath: entry.path)
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            currentChunkSynthesizedSpeed = entry.speed
            applyLiveRateIfNeeded(to: player)
            player.prepareToPlay()
            audioPlayer = player
            player.play()
            updateNowPlayingState()
            statusLabel.stringValue = "正在朗读 第 \(currentIndex + 1) / \(chunks.count) 段（\(currentVoice.displayName) · \(currentSpeed.label)）"
            schedulePrefetch()
        } catch {
            statusLabel.stringValue = "音频播放出错，正在跳到下一段..."
            advanceToNextChunk()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard isPlaying else { return }
        advanceToNextChunk()
    }

    private func advanceToNextChunk() {
        audioPlayer = nil
        if let finished = readyFiles.removeValue(forKey: currentIndex) {
            try? FileManager.default.removeItem(atPath: finished.path)
        }
        currentIndex += 1
        if currentIndex >= chunks.count {
            stopInternal(resetStatus: false)
            statusLabel.stringValue = "朗读完成"
            return
        }
        schedulePrefetch()
        playCurrentChunkIfReady()
    }

    private func cleanupReadyFiles() {
        for (_, entry) in readyFiles {
            try? FileManager.default.removeItem(atPath: entry.path)
        }
        readyFiles.removeAll()
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        updateCharCount()
    }

    private func updateCharCount() {
        let count = textView.string.count
        countLabel.stringValue = "\(count) 字"
    }

    // MARK: - Lifecycle

    func cleanupOnQuit() {
        stopInternal(resetStatus: false)
        converter.cancel()
        worker.shutdown()
        try? FileManager.default.removeItem(at: tempDir)
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: NarratorController!

    private func resolvePythonPath() -> String {
        let fm = FileManager.default
        if let envPy = ProcessInfo.processInfo.environment["VOICETUBE_PYTHON"],
           !envPy.isEmpty, fm.isExecutableFile(atPath: envPy) {
            return envPy
        }
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/Library/Application Support/OpenClose/VoiceTube/.venv/bin/python",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return "/usr/bin/python3"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bundleResources = Bundle.main.resourcePath ?? ""
        let pythonPath = resolvePythonPath()
        let scriptPath = (bundleResources as NSString).appendingPathComponent("tts_worker.py")
        let voicesPath = (bundleResources as NSString).appendingPathComponent("voices.json")
        let ytScriptPath = (bundleResources as NSString).appendingPathComponent("youtube_convert.py")

        setupMenuBar()
        controller = NarratorController(
            pythonPath: pythonPath,
            scriptPath: scriptPath,
            voicesPath: voicesPath,
            ytPythonPath: pythonPath,
            ytScriptPath: ytScriptPath
        )
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller?.showWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.cleanupOnQuit()
    }

    private func setupMenuBar() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 VoiceTube", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "隐藏 VoiceTube", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 VoiceTube", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        // Edit Menu (essential for Cmd+V, Cmd+A, Cmd+C, Cmd+X, Cmd+Z)
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        // Playback Menu (keyboard shortcuts work from anywhere, even inside NSTextView)
        let playMenuItem = NSMenuItem()
        mainMenu.addItem(playMenuItem)
        let playMenu = NSMenu(title: "朗读")

        let toggleItem = NSMenuItem(title: "播放 / 暂停", action: #selector(menuTogglePlayPause), keyEquivalent: "\r")
        toggleItem.keyEquivalentModifierMask = [.command]
        playMenu.addItem(toggleItem)

        let toggleAlt = NSMenuItem(title: "播放 / 暂停（备用）", action: #selector(menuTogglePlayPause), keyEquivalent: "p")
        toggleAlt.keyEquivalentModifierMask = [.command]
        playMenu.addItem(toggleAlt)

        let stopItem = NSMenuItem(title: "停止", action: #selector(menuStop), keyEquivalent: ".")
        stopItem.keyEquivalentModifierMask = [.command]
        playMenu.addItem(stopItem)

        playMenu.addItem(NSMenuItem.separator())

        let rewindItem = NSMenuItem(title: "快退 1 分钟", action: #selector(menuRewind), keyEquivalent: "[")
        rewindItem.keyEquivalentModifierMask = [.command]
        playMenu.addItem(rewindItem)

        let forwardItem = NSMenuItem(title: "快进 1 分钟", action: #selector(menuForward), keyEquivalent: "]")
        forwardItem.keyEquivalentModifierMask = [.command]
        playMenu.addItem(forwardItem)

        playMenu.addItem(NSMenuItem.separator())

        let fasterItem = NSMenuItem(title: "加快语速", action: #selector(menuIncreaseSpeed), keyEquivalent: "=")
        fasterItem.keyEquivalentModifierMask = [.command]
        playMenu.addItem(fasterItem)

        let slowerItem = NSMenuItem(title: "减慢语速", action: #selector(menuDecreaseSpeed), keyEquivalent: "-")
        slowerItem.keyEquivalentModifierMask = [.command]
        playMenu.addItem(slowerItem)

        playMenu.addItem(NSMenuItem.separator())

        let clearItem = NSMenuItem(title: "清空文本", action: #selector(menuClear), keyEquivalent: "k")
        clearItem.keyEquivalentModifierMask = [.command, .shift]
        playMenu.addItem(clearItem)

        let convertItem = NSMenuItem(title: "Convert（YouTube 转中文文稿）", action: #selector(menuConvert), keyEquivalent: "t")
        convertItem.keyEquivalentModifierMask = [.command]
        playMenu.addItem(convertItem)

        let exportItem = NSMenuItem(title: "导出为 MP3...", action: #selector(menuExport), keyEquivalent: "e")
        exportItem.keyEquivalentModifierMask = [.command]
        playMenu.addItem(exportItem)

        playMenuItem.submenu = playMenu

        // Window Menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func menuTogglePlayPause() { controller?.togglePlayPause() }
    @objc private func menuStop() { controller?.stopPlayback() }
    @objc private func menuRewind() { controller?.rewindOneMinute() }
    @objc private func menuForward() { controller?.forwardOneMinute() }
    @objc private func menuIncreaseSpeed() { controller?.increaseSpeed() }
    @objc private func menuDecreaseSpeed() { controller?.decreaseSpeed() }
    @objc private func menuClear() { controller?.clearText() }
    @objc private func menuConvert() { controller?.convertOrCancelYouTube() }
    @objc private func menuExport() { controller?.exportOrCancelMP3() }
}

// MARK: - Main Entry

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
