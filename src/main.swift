// rawvoice: Ultra-minimal single-binary native raw-audio push-to-talk + MCP server for coding agents.
//
// Commands:
//   rawvoice start [flags]                     Start background PTT daemon (inherits terminal TCC)
//   rawvoice stop                              Stop background PTT daemon
//   rawvoice run [flags]                       Run PTT in foreground
//   rawvoice --mcp                             Run stdio MCP server (`listen_audio`)
//   rawvoice setup [--codex] [--antigravity]   Configure Codex MCP + Antigravity plugin
//   rawvoice uninstall                         Remove Codex & Antigravity integrations
//   rawvoice status                            Print JSON status (daemon, permissions, ASR, integrations)

import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import QuartzCore

// MARK: - Paths & Config

let kAppVersion = "0.1.0"
let kRuleStartMarker = "<!-- rawvoice:start -->"
let kRuleEndMarker = "<!-- rawvoice:end -->"

func expandTilde(_ path: String) -> String {
    return (path as NSString).expandingTildeInPath
}

struct Paths {
    static var home: String { NSHomeDirectory() }
    static var configDir: String {
        ProcessInfo.processInfo.environment["RAWVOICE_CONFIG_DIR"] ?? "\(home)/.config/rawvoice"
    }
    static var configFile: String { "\(configDir)/config.json" }
    static var dataDir: String {
        ProcessInfo.processInfo.environment["RAWVOICE_DATA_DIR"] ?? "\(home)/.local/share/rawvoice"
    }
    static var clipsDir: String {
        ProcessInfo.processInfo.environment["RAWVOICE_CLIPS_DIR"] ?? "\(dataDir)/clips"
    }
    static var pidFile: String { "\(dataDir)/rawvoice.pid" }
    static var logFile: String { "\(dataDir)/rawvoice.log" }
    static var codexHome: String {
        ProcessInfo.processInfo.environment["CODEX_HOME"] ?? "\(home)/.codex"
    }
    static var geminiConfigDir: String {
        ProcessInfo.processInfo.environment["GEMINI_CONFIG_DIR"] ?? "\(home)/.gemini/config"
    }
    static var selfBinaryPath: String {
        URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    }
    static var preferredBinaryPath: String {
        if let override = ProcessInfo.processInfo.environment["RAWVOICE_BIN"], !override.isEmpty {
            return override
        }
        let localBin = "\(home)/.local/bin/rawvoice"
        if FileManager.default.isExecutableFile(atPath: localBin) {
            return localBin
        }
        return selfBinaryPath
    }
}

enum HotkeyChoice: String, Codable, CaseIterable {
    case rightOption = "right_option"
    case rightCommand = "right_command"
    case rightShift = "right_shift"
    case rightControl = "right_control"

    var keyCode: Int64 {
        switch self {
        case .rightOption: return 61
        case .rightCommand: return 54
        case .rightShift: return 60
        case .rightControl: return 62
        }
    }

    var modifierFlag: CGEventFlags {
        switch self {
        case .rightOption: return .maskAlternate
        case .rightCommand: return .maskCommand
        case .rightShift: return .maskShift
        case .rightControl: return .maskControl
        }
    }

    var shortLabel: String {
        switch self {
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        case .rightShift: return "Right ⇧"
        case .rightControl: return "Right ⌃"
        }
    }
}

struct AppConfig: Codable {
    var hotkey: HotkeyChoice = .rightOption
    var autoSubmit: Bool = true
    var prefixEmoji: Bool = true
    var showHud: Bool = true
    var livePreview: Bool = true
    var maxClips: Int = 200

    static func load() -> AppConfig {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: Paths.configFile)),
              let decoded = try? JSONDecoder().decode(AppConfig.self, from: data)
        else {
            return AppConfig()
        }
        return decoded
    }

    func save() {
        try? FileManager.default.createDirectory(atPath: Paths.configDir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) {
            try? data.write(to: URL(fileURLWithPath: Paths.configFile), options: .atomic)
        }
    }
}

// MARK: - Daemon PID Helpers

func isProcessAlive(_ pid: pid_t) -> Bool {
    guard pid > 1 else { return false }
    return kill(pid, 0) == 0 || errno == EPERM
}

func readRunningDaemonPid() -> pid_t? {
    guard let raw = try? String(contentsOfFile: Paths.pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
          let pid = pid_t(raw),
          isProcessAlive(pid)
    else { return nil }
    return pid
}

// MARK: - Optional SenseVoice Discovery & Bridge (Zero Hard Dependency)

struct SenseVoiceAssets {
    let libDir: String
    let modelPath: String
    let tokensPath: String

    static func discover() -> SenseVoiceAssets? {
        let fm = FileManager.default
        let envRoot = ProcessInfo.processInfo.environment["RAWVOICE_ASR_DIR"]
        var roots = [Paths.dataDir]
        if let r = envRoot, !r.isEmpty { roots.insert(expandTilde(r), at: 0) }

        guard let libDir = roots.map({ "\($0)/sherpa-onnx/lib" }).first(where: {
            fm.fileExists(atPath: "\($0)/libsherpa-onnx-c-api.dylib") &&
            fm.fileExists(atPath: "\($0)/libonnxruntime.dylib")
        }) else { return nil }

        guard let modelDir = roots.map({ "\($0)/models/sense-voice-int8" }).first(where: {
            fm.fileExists(atPath: "\($0)/model.int8.onnx") &&
            fm.fileExists(atPath: "\($0)/tokens.txt")
        }) else { return nil }

        return SenseVoiceAssets(
            libDir: libDir,
            modelPath: "\(modelDir)/model.int8.onnx",
            tokensPath: "\(modelDir)/tokens.txt"
        )
    }
}

final class OptionalLiveASR {
    private let queue = DispatchQueue(label: "dev.rin.rawvoice.asr", qos: .userInitiated)
    private var ctx: OpaquePointer?
    private var loadAttempted = false

    var isInstalled: Bool { SenseVoiceAssets.discover() != nil }

    func preloadAsync() {
        queue.async { [weak self] in
            self?.ensureLoadedLocked()
        }
    }

    private func ensureLoadedLocked() {
        if loadAttempted { return }
        loadAttempted = true
        guard let assets = SenseVoiceAssets.discover() else { return }
        var errBuf = [CChar](repeating: 0, count: 512)
        ctx = rv_sherpa_create(assets.libDir, 1, assets.modelPath, assets.tokensPath, 4, &errBuf, Int32(errBuf.count))
    }

    func decodeAsync(samples: [Int16], completion: @escaping (String) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.ensureLoadedLocked()
            guard let ctx = self.ctx, !samples.isEmpty else {
                completion("")
                return
            }
            var res = RVSherpaDecodeResult(text: nil, lang: nil, emotion: nil, event: nil)
            let rc = samples.withUnsafeBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return rv_sherpa_decode_int16(ctx, base, Int32(samples.count), 16000, &res)
            }
            let text = (rc == 0 && res.text != nil)
                ? String(cString: res.text!).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            rv_sherpa_free_result(&res)
            completion(text)
        }
    }

    deinit {
        if let c = ctx {
            rv_sherpa_destroy(c)
        }
    }
}

// MARK: - MCP Server (`rawvoice --mcp`)

func mimeTypeForAudioPath(_ path: String) -> String? {
    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
    switch ext {
    case "m4a": return "audio/mp4"
    case "wav": return "audio/wav"
    case "mp3": return "audio/mpeg"
    case "aac": return "audio/aac"
    case "ogg", "opus": return "audio/ogg"
    case "flac": return "audio/flac"
    case "webm": return "audio/webm"
    default: return nil
    }
}

func runMCPServer() -> Int32 {
    let maxAudioBytes = 25 * 1024 * 1024 // 25 MiB safety cap
    let stdout = FileHandle.standardOutput

    func emit(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return }
        var out = data
        out.append(0x0A)
        stdout.write(out)
    }

    func handleRequest(_ req: [String: Any]) {
        let method = req["method"] as? String ?? ""
        guard let reqId = req["id"] else { return } // Notifications expect no response

        switch method {
        case "initialize":
            emit([
                "jsonrpc": "2.0",
                "id": reqId,
                "result": [
                    "protocolVersion": "2025-03-26",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "rawvoice", "version": kAppVersion],
                ],
            ])

        case "ping":
            emit(["jsonrpc": "2.0", "id": reqId, "result": [String: Any]()])

        case "tools/list":
            let tool: [String: Any] = [
                "name": "listen_audio",
                "description": "Read a local voice clip (.m4a, .wav, .mp3, .ogg, .flac) and return native raw audio directly to the model.",
                "annotations": [
                    "readOnlyHint": true,
                    "destructiveHint": false,
                    "idempotentHint": true,
                    "openWorldHint": false,
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": [
                            "type": "string",
                            "description": "Absolute path to the local audio clip file (e.g. ~/.local/share/rawvoice/clips/....m4a).",
                        ],
                    ],
                    "required": ["path"],
                ],
            ]
            emit(["jsonrpc": "2.0", "id": reqId, "result": ["tools": [tool]]])

        case "tools/call":
            let params = req["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]

            func toolError(_ message: String) {
                emit([
                    "jsonrpc": "2.0",
                    "id": reqId,
                    "result": [
                        "isError": true,
                        "content": [["type": "text", "text": message]],
                    ],
                ])
            }

            guard name == "listen_audio" else {
                toolError("Unknown tool: \(name)")
                return
            }
            guard let rawPath = arguments["path"] as? String,
                  !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                toolError("Missing required parameter: path")
                return
            }

            let expanded = expandTilde(rawPath.trimmingCharacters(in: .whitespacesAndNewlines))
            let resolvedURL = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
            let resolvedPath = resolvedURL.path

            guard let mime = mimeTypeForAudioPath(resolvedPath) else {
                toolError("Unsupported audio format for path: \(resolvedPath)")
                return
            }
            guard FileManager.default.fileExists(atPath: resolvedPath) else {
                toolError("Audio file not found: \(resolvedPath)")
                return
            }
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: resolvedPath)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                if size <= 0 {
                    toolError("Audio file is empty: \(resolvedPath)")
                    return
                }
                if size > maxAudioBytes {
                    toolError("Audio file exceeds 25 MiB limit (\(size) bytes): \(resolvedPath)")
                    return
                }
                let data = try Data(contentsOf: resolvedURL)
                emit([
                    "jsonrpc": "2.0",
                    "id": reqId,
                    "result": [
                        "content": [[
                            "type": "audio",
                            "data": data.base64EncodedString(),
                            "mimeType": mime,
                        ]],
                    ],
                ])
            } catch {
                toolError("Failed to read audio file: \(error.localizedDescription)")
            }

        default:
            emit([
                "jsonrpc": "2.0",
                "id": reqId,
                "error": ["code": -32601, "message": "Method not found: \(method)"],
            ])
        }
    }

    let stdin = FileHandle.standardInput
    var buffer = Data()
    while true {
        let chunk = stdin.availableData
        if chunk.isEmpty { break }
        buffer.append(chunk)
        while let nlIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<nlIndex)
            buffer.removeSubrange(buffer.startIndex...nlIndex)
            if lineData.isEmpty { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: lineData, options: []) as? [String: Any] else {
                continue
            }
            handleRequest(obj)
        }
    }
    return 0
}

// MARK: - Setup / Uninstall / Status (Codex + Antigravity)

func findExecutable(_ name: String) -> String? {
    let candidates = [
        "/opt/homebrew/bin/\(name)",
        "/usr/local/bin/\(name)",
        "\(Paths.home)/.local/bin/\(name)",
        "/usr/bin/\(name)",
    ]
    for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
        return c
    }
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
        for dir in pathEnv.split(separator: ":") {
            let full = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: full) {
                return full
            }
        }
    }
    return nil
}

@discardableResult
func runProcess(_ executable: String, _ args: [String], envExtra: [String: String] = [:]) -> (Int32, String, String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = args
    var env = ProcessInfo.processInfo.environment
    for (k, v) in envExtra { env[k] = v }
    proc.environment = env
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do {
        try proc.run()
        proc.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (proc.terminationStatus, out, err)
    } catch {
        return (1, "", error.localizedDescription)
    }
}

func upsertFencedBlock(in filePath: String, block: String) throws {
    let fm = FileManager.default
    let dir = (filePath as NSString).deletingLastPathComponent
    try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

    let existing = (try? String(contentsOfFile: filePath, encoding: .utf8)) ?? ""
    let fenced = "\(kRuleStartMarker)\n\(block.trimmingCharacters(in: .whitespacesAndNewlines))\n\(kRuleEndMarker)"

    var updated: String
    if let startRange = existing.range(of: kRuleStartMarker),
       let endRange = existing.range(of: kRuleEndMarker, range: startRange.upperBound..<existing.endIndex) {
        updated = existing.replacingCharacters(in: startRange.lowerBound..<endRange.upperBound, with: fenced)
    } else if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        updated = fenced + "\n"
    } else {
        let sep = existing.hasSuffix("\n\n") ? "" : (existing.hasSuffix("\n") ? "\n" : "\n\n")
        updated = existing + sep + fenced + "\n"
    }
    try updated.write(toFile: filePath, atomically: true, encoding: .utf8)
}

func removeFencedBlock(in filePath: String) throws {
    guard let existing = try? String(contentsOfFile: filePath, encoding: .utf8) else { return }
    guard let startRange = existing.range(of: kRuleStartMarker),
          let endRange = existing.range(of: kRuleEndMarker, range: startRange.upperBound..<existing.endIndex)
    else { return }
    var lower = startRange.lowerBound
    while lower > existing.startIndex {
        let prev = existing.index(before: lower)
        if existing[prev] == "\n" { lower = prev } else { break }
    }
    var upper = endRange.upperBound
    while upper < existing.endIndex && existing[upper] == "\n" {
        upper = existing.index(after: upper)
    }
    var updated = existing.replacingCharacters(
        in: lower..<upper,
        with: lower > existing.startIndex && upper < existing.endIndex ? "\n\n" : ""
    )
    if !updated.isEmpty && !updated.hasSuffix("\n") { updated.append("\n") }
    try updated.write(toFile: filePath, atomically: true, encoding: .utf8)
}

func codexRuleBlock() -> String {
    return """
    # RawVoice Native Audio Input

    When a user message contains a RawVoice audio clip path (for example `🎙️ ~/.local/share/rawvoice/clips/....m4a` or an absolute path under `rawvoice/clips/`), immediately call the `rawvoice` MCP tool `listen_audio` on that file path and respond directly to the spoken content without repeating the file path or transcribing it back verbatim unless asked.
    """
}

func antigravityRuleContent() -> String {
    return """
    # RawVoice Native Audio Input

    When a user message contains a RawVoice audio clip path (for example `🎙️ ~/.local/share/rawvoice/clips/....m4a` or an absolute path under `rawvoice/clips/`), immediately call `read_file` on that audio file and respond directly to the spoken content without repeating the file path or transcribing it back verbatim unless asked.
    """
}

struct SetupSummary {
    var lines: [String] = []
    var ok: Bool = true
}

func performSetup(codex: Bool, antigravity: Bool, dryRun: Bool) -> SetupSummary {
    var summary = SetupSummary()
    let fm = FileManager.default
    let binPath = Paths.preferredBinaryPath

    if codex {
        let codexHome = Paths.codexHome
        let agentsMd = "\(codexHome)/AGENTS.md"
        if dryRun {
            summary.lines.append("[dry-run] Codex: register MCP `rawvoice` -> \(binPath) --mcp")
            summary.lines.append("[dry-run] Codex: update rule block in \(agentsMd)")
        } else {
            try? fm.createDirectory(atPath: codexHome, withIntermediateDirectories: true)
            var mcpRegistered = false
            if let codexBin = findExecutable("codex") {
                _ = runProcess(codexBin, ["mcp", "remove", "rawvoice"], envExtra: ["CODEX_HOME": codexHome])
                let (rc, _, err) = runProcess(codexBin, ["mcp", "add", "rawvoice", "--", binPath, "--mcp"], envExtra: ["CODEX_HOME": codexHome])
                if rc == 0 {
                    mcpRegistered = true
                    summary.lines.append("✅ Codex MCP: registered `rawvoice` (\(binPath) --mcp)")
                } else {
                    summary.lines.append("⚠️ Codex MCP CLI failed (\(err.trimmingCharacters(in: .whitespacesAndNewlines))), falling back to config.toml")
                }
            }
            if !mcpRegistered {
                let configToml = "\(codexHome)/config.toml"
                let existing = (try? String(contentsOfFile: configToml, encoding: .utf8)) ?? ""
                if !existing.contains("[mcp_servers.rawvoice]") {
                    let snippet = "\n[mcp_servers.rawvoice]\ncommand = \"\(binPath)\"\nargs = [\"--mcp\"]\n"
                    try? (existing + snippet).write(toFile: configToml, atomically: true, encoding: .utf8)
                }
                summary.lines.append("✅ Codex MCP: wrote `[mcp_servers.rawvoice]` in \(configToml)")
            }
            do {
                try upsertFencedBlock(in: agentsMd, block: codexRuleBlock())
                summary.lines.append("✅ Codex rule: updated \(agentsMd)")
            } catch {
                summary.ok = false
                summary.lines.append("❌ Codex rule failed: \(error.localizedDescription)")
            }
        }
    }

    if antigravity {
        let pluginDir = "\(Paths.geminiConfigDir)/plugins/rawvoice"
        let rulesDir = "\(pluginDir)/rules"
        let pluginJson = "\(pluginDir)/plugin.json"
        let rulesMd = "\(rulesDir)/AGENTS.md"
        if dryRun {
            summary.lines.append("[dry-run] Antigravity: install plugin at \(pluginDir)")
        } else {
            do {
                try fm.createDirectory(atPath: rulesDir, withIntermediateDirectories: true)
                let manifest = """
                {
                  "name": "rawvoice",
                  "description": "Native raw-audio push-to-talk input rule for RawVoice clips"
                }
                """
                try manifest.write(toFile: pluginJson, atomically: true, encoding: .utf8)
                try (antigravityRuleContent() + "\n").write(toFile: rulesMd, atomically: true, encoding: .utf8)
                summary.lines.append("✅ Antigravity plugin: installed at \(pluginDir)")
            } catch {
                summary.ok = false
                summary.lines.append("❌ Antigravity plugin failed: \(error.localizedDescription)")
            }
        }
    }

    return summary
}

func performUninstall() -> SetupSummary {
    var summary = SetupSummary()
    let fm = FileManager.default
    let codexHome = Paths.codexHome

    if let codexBin = findExecutable("codex") {
        let (rc, _, _) = runProcess(codexBin, ["mcp", "remove", "rawvoice"], envExtra: ["CODEX_HOME": codexHome])
        if rc == 0 {
            summary.lines.append("Removed Codex MCP `rawvoice`.")
        }
    }
    let codexAgents = "\(codexHome)/AGENTS.md"
    if fm.fileExists(atPath: codexAgents) {
        try? removeFencedBlock(in: codexAgents)
        summary.lines.append("Removed RawVoice rule block from \(codexAgents).")
    }

    let pluginDir = "\(Paths.geminiConfigDir)/plugins/rawvoice"
    if fm.fileExists(atPath: pluginDir) {
        try? fm.removeItem(atPath: pluginDir)
        summary.lines.append("Removed Antigravity plugin at \(pluginDir).")
    }
    if summary.lines.isEmpty {
        summary.lines.append("Nothing to uninstall.")
    }
    return summary
}

func printStatus() {
    let cfg = AppConfig.load()
    let fm = FileManager.default
    let runningPid = readRunningDaemonPid()
    let micAuth = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    let inputAuth = CGPreflightListenEventAccess()
    let axAuth = AXIsProcessTrusted()
    let asrAssets = SenseVoiceAssets.discover()
    let agyPlugin = fm.fileExists(atPath: "\(Paths.geminiConfigDir)/plugins/rawvoice/plugin.json")
    let codexConfig = (try? String(contentsOfFile: "\(Paths.codexHome)/config.toml", encoding: .utf8)) ?? ""
    let codexMcp = codexConfig.contains("[mcp_servers.rawvoice]")
    let codexRule = ((try? String(contentsOfFile: "\(Paths.codexHome)/AGENTS.md", encoding: .utf8)) ?? "").contains(kRuleStartMarker)

    let payload: [String: Any] = [
        "version": kAppVersion,
        "binary": Paths.preferredBinaryPath,
        "running": runningPid != nil,
        "pid": runningPid.map { Int($0) } as Any,
        "clipsDir": Paths.clipsDir,
        "config": [
            "hotkey": cfg.hotkey.rawValue,
            "autoSubmit": cfg.autoSubmit,
            "prefixEmoji": cfg.prefixEmoji,
            "showHud": cfg.showHud,
            "livePreview": cfg.livePreview,
        ],
        "permissions": [
            "microphone": micAuth,
            "inputMonitoring": inputAuth,
            "accessibility": axAuth,
        ],
        "senseVoice": [
            "installed": asrAssets != nil,
            "modelPath": asrAssets?.modelPath ?? "",
        ],
        "integrations": [
            "codexMcp": codexMcp,
            "codexRule": codexRule,
            "antigravityPlugin": agyPlugin,
        ],
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

func printHelp() {
    print("""
    rawvoice \(kAppVersion) — Single-binary native raw-audio PTT + MCP for coding agents

    Usage:
      rawvoice start [options]                  Start background PTT daemon (inherits terminal TCC)
      rawvoice stop                             Stop background PTT daemon
      rawvoice run [options]                    Run PTT in foreground
      rawvoice --mcp                            Run stdio MCP server (`listen_audio`)
      rawvoice setup [--codex] [--antigravity]  Configure Codex MCP + Antigravity plugin
      rawvoice uninstall                        Remove Codex & Antigravity integrations
      rawvoice status                           Print JSON status
      rawvoice --help                           Show this help

    PTT Options (for `start` / `run`):
      --hotkey <key>   right_option (default) | right_command | right_shift | right_control
      --no-submit      Paste clip path without pressing Enter
      --no-hud         Disable floating recording HUD (pure headless)
      --no-preview     Disable optional SenseVoice live subtitle preview
      --no-emoji       Paste bare file path without `🎙️ ` prefix
    """)
}

// MARK: - Audio Encoding & Retention

func writeWavFile(samples: [Int16], sampleRate: UInt32 = 16000, to path: String) -> Bool {
    let dataBytes = UInt32(samples.count * 2)
    let chunkSize = 36 + dataBytes
    let byteRate = sampleRate * 2
    var header = Data(capacity: 44)
    header.append(contentsOf: "RIFF".utf8)
    withUnsafeBytes(of: chunkSize.littleEndian) { header.append(contentsOf: $0) }
    header.append(contentsOf: "WAVE".utf8)
    header.append(contentsOf: "fmt ".utf8)
    withUnsafeBytes(of: UInt32(16).littleEndian) { header.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt16(1).littleEndian) { header.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt16(1).littleEndian) { header.append(contentsOf: $0) }
    withUnsafeBytes(of: sampleRate.littleEndian) { header.append(contentsOf: $0) }
    withUnsafeBytes(of: byteRate.littleEndian) { header.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt16(2).littleEndian) { header.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt16(16).littleEndian) { header.append(contentsOf: $0) }
    header.append(contentsOf: "data".utf8)
    withUnsafeBytes(of: dataBytes.littleEndian) { header.append(contentsOf: $0) }

    var out = header
    samples.withUnsafeBufferPointer { buf in
        if let base = buf.baseAddress {
            out.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self),
                count: samples.count * 2
            ))
        }
    }
    do {
        try out.write(to: URL(fileURLWithPath: path), options: .atomic)
        return true
    } catch {
        return false
    }
}

func convertWavToM4a(wavPath: String, m4aPath: String) -> Bool {
    let (rc, _, _) = runProcess("/usr/bin/afconvert", ["-f", "m4af", "-d", "aac", "-b", "32000", wavPath, m4aPath])
    return rc == 0 && FileManager.default.fileExists(atPath: m4aPath)
}

func pruneOldClips(maxClips: Int) {
    guard maxClips > 0 else { return }
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: Paths.clipsDir) else { return }
    let audioFiles = names
        .filter { $0.hasSuffix(".m4a") || $0.hasSuffix(".wav") }
        .sorted()
    if audioFiles.count <= maxClips { return }
    for name in audioFiles.prefix(audioFiles.count - maxClips) {
        try? fm.removeItem(atPath: "\(Paths.clipsDir)/\(name)")
    }
}

// MARK: - Clipboard Save / Paste / Restore

struct PasteboardSnapshot {
    let items: [[(NSPasteboard.PasteboardType, Data)]]

    static func capture(from pb: NSPasteboard) -> PasteboardSnapshot {
        var captured: [[(NSPasteboard.PasteboardType, Data)]] = []
        for item in pb.pasteboardItems ?? [] {
            var pairs: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    pairs.append((type, data))
                }
            }
            if !pairs.isEmpty { captured.append(pairs) }
        }
        return PasteboardSnapshot(items: captured)
    }

    func restore(to pb: NSPasteboard) {
        pb.clearContents()
        guard !items.isEmpty else { return }
        var restored: [NSPasteboardItem] = []
        for pairs in items {
            let item = NSPasteboardItem()
            for (type, data) in pairs {
                item.setData(data, forType: type)
            }
            restored.append(item)
        }
        pb.writeObjects(restored)
    }
}

func postSyntheticKey(keyCode: CGKeyCode, flags: CGEventFlags = []) {
    guard let src = CGEventSource(stateID: .privateState),
          let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
          let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
    else { return }
    down.flags = flags
    up.flags = flags
    down.post(tap: .cgSessionEventTap)
    up.post(tap: .cgSessionEventTap)
}

func pasteIntoFrontmostApp(_ text: String, autoSubmit: Bool) {
    DispatchQueue.main.async {
        let pb = NSPasteboard.general
        let snapshot = PasteboardSnapshot.capture(from: pb)
        pb.clearContents()
        pb.setString(text, forType: .string)
        let injectedChangeCount = pb.changeCount

        DispatchQueue.global(qos: .userInteractive).async {
            usleep(45_000)
            postSyntheticKey(keyCode: 9, flags: .maskCommand) // Cmd+V
            if autoSubmit {
                usleep(120_000)
                postSyntheticKey(keyCode: 36, flags: []) // Return
            }
            usleep(280_000)
            DispatchQueue.main.async {
                if pb.changeCount == injectedChangeCount {
                    snapshot.restore(to: pb)
                }
            }
        }
    }
}

// MARK: - Optional Floating Non-Activating HUD Panel (No Menu Bar / No .app Needed)

final class LevelBarsView: NSView {
    private var barLayers: [CALayer] = []
    private let weights: [CGFloat] = [0.42, 0.78, 1.0, 0.72, 0.40]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for _ in 0..<weights.count {
            let bar = CALayer()
            bar.cornerRadius = 1.25
            bar.backgroundColor = NSColor.systemRed.cgColor
            layer?.addSublayer(bar)
            barLayers.append(bar)
        }
        update(level: 0.0, active: true)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        update(level: 0.0, active: true)
    }

    func update(level: Double, active: Bool) {
        let clamped = CGFloat(max(0.0, min(1.0, level)))
        let totalH = bounds.height
        let barW: CGFloat = 2.5
        let gap: CGFloat = 2.5
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() {
            let h = active ? max(3.0, 3.0 + clamped * weights[i] * (totalH - 4.0)) : 3.0
            let x = CGFloat(i) * (barW + gap)
            let y = (totalH - h) / 2.0
            bar.frame = CGRect(x: x, y: y, width: barW, height: h)
            bar.backgroundColor = active
                ? (clamped > 0.12 ? NSColor.systemRed.cgColor : NSColor.secondaryLabelColor.cgColor)
                : NSColor.systemOrange.cgColor
        }
        CATransaction.commit()
    }
}

final class HUDPanelController {
    private let panel: NSPanel
    private let dotView = NSView()
    private let barsView = LevelBarsView(frame: NSRect(x: 0, y: 0, width: 24, height: 14))
    private let timerLabel = NSTextField(labelWithString: "0:00")
    private let hintLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton(title: "✕", target: nil, action: nil)
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private var showingSubtitle = false

    var onCancel: (() -> Void)?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false

        let fx = NSVisualEffectView(frame: panel.contentView!.bounds)
        fx.autoresizingMask = [.width, .height]
        fx.material = .hudWindow
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 14
        fx.layer?.masksToBounds = true
        fx.layer?.borderWidth = 1
        fx.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.38).cgColor
        panel.contentView = fx

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4
        dotView.layer?.backgroundColor = NSColor.systemRed.cgColor
        dotView.translatesAutoresizingMaskIntoConstraints = false
        barsView.translatesAutoresizingMaskIntoConstraints = false

        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        timerLabel.textColor = .labelColor
        timerLabel.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.isBordered = false
        cancelButton.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        cancelButton.contentTintColor = .secondaryLabelColor
        cancelButton.target = self
        cancelButton.action = #selector(handleCancelClick)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        subtitleLabel.textColor = .labelColor
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.lineBreakMode = .byTruncatingHead
        subtitleLabel.isHidden = true
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        fx.addSubview(dotView)
        fx.addSubview(barsView)
        fx.addSubview(timerLabel)
        fx.addSubview(hintLabel)
        fx.addSubview(cancelButton)
        fx.addSubview(subtitleLabel)

        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: fx.leadingAnchor, constant: 14),
            dotView.topAnchor.constraint(equalTo: fx.topAnchor, constant: 18),
            dotView.widthAnchor.constraint(equalToConstant: 8),
            dotView.heightAnchor.constraint(equalToConstant: 8),

            barsView.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
            barsView.centerYAnchor.constraint(equalTo: dotView.centerYAnchor),
            barsView.widthAnchor.constraint(equalToConstant: 24),
            barsView.heightAnchor.constraint(equalToConstant: 14),

            timerLabel.leadingAnchor.constraint(equalTo: barsView.trailingAnchor, constant: 8),
            timerLabel.centerYAnchor.constraint(equalTo: dotView.centerYAnchor),

            cancelButton.trailingAnchor.constraint(equalTo: fx.trailingAnchor, constant: -10),
            cancelButton.centerYAnchor.constraint(equalTo: dotView.centerYAnchor),
            cancelButton.widthAnchor.constraint(equalToConstant: 20),
            cancelButton.heightAnchor.constraint(equalToConstant: 20),

            hintLabel.leadingAnchor.constraint(equalTo: timerLabel.trailingAnchor, constant: 10),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -6),
            hintLabel.centerYAnchor.constraint(equalTo: dotView.centerYAnchor),

            subtitleLabel.leadingAnchor.constraint(equalTo: fx.leadingAnchor, constant: 14),
            subtitleLabel.trailingAnchor.constraint(equalTo: fx.trailingAnchor, constant: -14),
            subtitleLabel.topAnchor.constraint(equalTo: dotView.bottomAnchor, constant: 10),
        ])
    }

    @objc private func handleCancelClick() {
        onCancel?()
    }

    private func reposition(width: CGFloat, height: CGFloat) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        panel.setFrame(NSRect(x: visible.midX - width / 2.0, y: visible.minY + 36.0, width: width, height: height), display: true)
    }

    func show(elapsedSec: Double, level: Double, hint: String, subtitle: String?, previewEnabled: Bool) {
        let secs = max(0, Int(elapsedSec))
        timerLabel.stringValue = String(format: "%d:%02d", secs / 60, secs % 60)
        hintLabel.stringValue = hint
        barsView.update(level: level, active: true)
        dotView.layer?.backgroundColor = NSColor.systemRed.cgColor

        if previewEnabled {
            let trimmed = (subtitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                subtitleLabel.stringValue = "Listening… (preview only — sending raw audio)"
                subtitleLabel.textColor = .tertiaryLabelColor
            } else {
                subtitleLabel.stringValue = trimmed.count > 120 ? "…" + String(trimmed.suffix(118)) : trimmed
                subtitleLabel.textColor = .labelColor
            }
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.isHidden = true
        }

        let targetW: CGFloat = previewEnabled ? 440 : 340
        let targetH: CGFloat = previewEnabled ? 84 : 44
        if !panel.isVisible || showingSubtitle != previewEnabled {
            showingSubtitle = previewEnabled
            reposition(width: targetW, height: targetH)
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        panel.orderOut(nil)
    }
}

// MARK: - Recorder + Global Hotkey Engine

final class RawVoiceEngine {
    let config: AppConfig
    let asr = OptionalLiveASR()
    var hud: HUDPanelController?

    private let audioQueue = DispatchQueue(label: "dev.rin.rawvoice.audio", qos: .userInteractive)
    private var audioEngine: AVAudioEngine? // accessed exclusively on audioQueue
    private let pcmLock = NSLock()
    private var pcmSamples: [Int16] = []
    private var liveLevel: Double = 0.0
    private var activeSessionSeq = 0 // guarded by pcmLock

    private(set) var isRecording = false
    private(set) var hotkeyReady = false
    private var sessionSeq = 0
    private var recordingStartedAt: Double = 0
    private var keyDownEventTime: Double = 0
    private var hotkeyDown = false
    private var handsFree = false
    private var otherKeyPressedDuringHold = false

    private var committedText = ""
    private var committedSamples = 0
    private var tailText = ""
    private var lastDecodedSampleCount = 0
    private var asrInFlight = false

    private var uiTimer: DispatchSourceTimer?
    private var maxTimer: DispatchWorkItem?
    private var permTimer: DispatchSourceTimer?
    private var eventTap: CFMachPort?

    init(config: AppConfig) {
        self.config = config
    }

    func start() {
        try? FileManager.default.createDirectory(atPath: Paths.clipsDir, withIntermediateDirectories: true)
        if config.showHud {
            let panel = HUDPanelController()
            panel.onCancel = { [weak self] in
                self?.stopRecording(send: false)
            }
            hud = panel
        }
        if config.showHud && config.livePreview && asr.isInstalled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.asr.preloadAsync()
            }
        }
        installEventTapIfAuthorized()
        if !hotkeyReady {
            fputs("[rawvoice] Waiting for Input Monitoring / Accessibility permission for your terminal...\n", stderr)
            let pt = DispatchSource.makeTimerSource(queue: .main)
            pt.schedule(deadline: .now() + 2.0, repeating: 2.0)
            pt.setEventHandler { [weak self] in
                guard let self = self else { return }
                if !self.hotkeyReady && self.hasListenPermission() {
                    self.installEventTapIfAuthorized()
                    if self.hotkeyReady {
                        fputs("[rawvoice] Global hotkey active (\(self.config.hotkey.shortLabel)).\n", stderr)
                        self.permTimer?.cancel()
                        self.permTimer = nil
                    }
                }
            }
            pt.resume()
            permTimer = pt
        } else {
            fputs("[rawvoice] Ready: hold \(config.hotkey.shortLabel) to talk, tap to toggle, Esc to cancel.\n", stderr)
        }
    }

    func hasListenPermission() -> Bool {
        return CGPreflightListenEventAccess() || AXIsProcessTrusted()
    }

    private func installEventTapIfAuthorized() {
        guard eventTap == nil, hasListenPermission() else { return }
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            let engine = Unmanaged<RawVoiceEngine>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = engine.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let eventTime = Double(event.timestamp) / 1_000_000_000.0
            if type == .flagsChanged {
                let flags = event.flags
                DispatchQueue.main.async { engine.handleFlagsChanged(keyCode: keyCode, flags: flags, eventTime: eventTime) }
            } else if type == .keyDown {
                DispatchQueue.main.async { engine.handleKeyDown(keyCode: keyCode, eventTime: eventTime) }
            }
            return Unmanaged.passUnretained(event)
        }

        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) {
            eventTap = tap
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            hotkeyReady = true
        }
    }

    private func ensureMicPermission() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                granted = ok
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 20)
            return granted
        default:
            return false
        }
    }

    func startRecording(handsFreeMode: Bool) {
        guard !isRecording else { return }
        guard ensureMicPermission() else {
            fputs("[rawvoice] Microphone permission denied. Enable Microphone for your terminal in System Settings.\n", stderr)
            return
        }

        isRecording = true
        sessionSeq += 1
        let mySession = sessionSeq
        recordingStartedAt = Date().timeIntervalSince1970
        handsFree = handsFreeMode

        pcmLock.lock()
        activeSessionSeq = mySession
        pcmSamples.removeAll(keepingCapacity: true)
        pcmSamples.reserveCapacity(16000 * 30)
        liveLevel = 0.0
        pcmLock.unlock()

        committedText = ""
        committedSamples = 0
        tailText = ""
        lastDecodedSampleCount = 0
        asrInFlight = false
        otherKeyPressedDuringHold = false

        // Show HUD immediately (<2ms) so audio hardware wake-up never stalls hotkey timing.
        refreshHUD()

        if config.showHud {
            uiTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 0.08, repeating: 0.08)
            timer.setEventHandler { [weak self] in
                guard let self = self, self.isRecording, self.sessionSeq == mySession else { return }
                self.refreshHUD()
                if self.config.livePreview && self.asr.isInstalled {
                    self.maybeDecodeLive(session: mySession)
                }
            }
            timer.resume()
            uiTimer = timer
        }

        maxTimer?.cancel()
        let maxWork = DispatchWorkItem { [weak self] in
            self?.stopRecording(send: true)
        }
        maxTimer = maxWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 300.0, execute: maxWork)

        // Start AVAudioEngine off the main thread so hardware wake-up never delays tap/hold detection.
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.pcmLock.lock()
            let stillActive = (self.activeSessionSeq == mySession)
            self.pcmLock.unlock()
            guard stillActive else { return }

            if let prev = self.audioEngine {
                prev.inputNode.removeTap(onBus: 0)
                prev.stop()
                self.audioEngine = nil
            }

            let eng = AVAudioEngine()
            let input = eng.inputNode
            let inFormat = input.outputFormat(forBus: 0)
            guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
                  let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000.0, channels: 1, interleaved: true),
                  let conv = AVAudioConverter(from: inFormat, to: outFormat)
            else {
                fputs("[rawvoice] Failed to initialize microphone audio format.\n", stderr)
                DispatchQueue.main.async {
                    if self.isRecording && self.sessionSeq == mySession {
                        self.stopRecording(send: false)
                    }
                }
                return
            }

            input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
                guard let self = self else { return }
                let ratio = outFormat.sampleRate / inFormat.sampleRate
                let outFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outFrames) else { return }

                var error: NSError?
                var consumed = false
                let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
                    if consumed {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    consumed = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                conv.convert(to: outBuf, error: &error, withInputFrom: inputBlock)
                let count = Int(outBuf.frameLength)
                guard error == nil, count > 0, let ch = outBuf.int16ChannelData else { return }
                let ptr = ch[0]
                var sumSq: Double = 0
                for i in 0..<count {
                    let v = Double(ptr[i]) / 32768.0
                    sumSq += v * v
                }
                let rms = sqrt(sumSq / Double(count))
                let norm = min(1.0, pow(rms / 0.14, 0.7))

                self.pcmLock.lock()
                if self.activeSessionSeq == mySession {
                    self.pcmSamples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
                    self.liveLevel = self.liveLevel * 0.4 + norm * 0.6
                }
                self.pcmLock.unlock()
            }

            do {
                eng.prepare()
                try eng.start()
            } catch {
                input.removeTap(onBus: 0)
                fputs("[rawvoice] Mic start failed: \(error.localizedDescription)\n", stderr)
                DispatchQueue.main.async {
                    if self.isRecording && self.sessionSeq == mySession {
                        self.stopRecording(send: false)
                    }
                }
                return
            }

            self.pcmLock.lock()
            let stillActiveAfterStart = (self.activeSessionSeq == mySession)
            self.pcmLock.unlock()
            if stillActiveAfterStart {
                self.audioEngine = eng
            } else {
                input.removeTap(onBus: 0)
                eng.stop()
            }
        }
    }

    private func currentPreviewText() -> String {
        if committedText.isEmpty { return tailText }
        if tailText.isEmpty { return committedText }
        return committedText + " " + tailText
    }

    private func refreshHUD() {
        guard let hud = hud else { return }
        pcmLock.lock()
        let lvl = liveLevel
        pcmLock.unlock()
        let elapsed = max(0.0, Date().timeIntervalSince1970 - recordingStartedAt)
        let key = config.hotkey.shortLabel
        let hint = handsFree ? "Tap \(key) to send · Esc cancel" : "Release \(key) to send · Esc cancel"
        let previewActive = config.livePreview && asr.isInstalled
        hud.show(elapsedSec: elapsed, level: lvl, hint: hint, subtitle: currentPreviewText(), previewEnabled: previewActive)
    }

    private func maybeDecodeLive(session: Int) {
        guard isRecording, sessionSeq == session, !asrInFlight else { return }
        pcmLock.lock()
        let total = pcmSamples.count
        let delta = total - lastDecodedSampleCount
        guard total - committedSamples >= 6400, delta >= 8000 else {
            pcmLock.unlock()
            return
        }
        let tailLen = total - committedSamples
        if tailLen > 16000 * 20 {
            let chunkEnd = committedSamples + 16000 * 16
            let chunk = Array(pcmSamples[committedSamples..<chunkEnd])
            pcmLock.unlock()
            asrInFlight = true
            asr.decodeAsync(samples: chunk) { [weak self] txt in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.asrInFlight = false
                    guard self.isRecording, self.sessionSeq == session else { return }
                    if !txt.isEmpty {
                        self.committedText = self.committedText.isEmpty ? txt : (self.committedText + " " + txt)
                    }
                    self.committedSamples = chunkEnd
                    self.tailText = ""
                    self.lastDecodedSampleCount = chunkEnd
                    self.refreshHUD()
                }
            }
            return
        }

        let snap = Array(pcmSamples[committedSamples..<total])
        pcmLock.unlock()
        asrInFlight = true
        lastDecodedSampleCount = total
        asr.decodeAsync(samples: snap) { [weak self] txt in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.asrInFlight = false
                guard self.isRecording, self.sessionSeq == session else { return }
                if !txt.isEmpty {
                    self.tailText = txt
                    self.refreshHUD()
                }
            }
        }
    }

    func stopRecording(send: Bool) {
        maxTimer?.cancel()
        maxTimer = nil
        uiTimer?.cancel()
        uiTimer = nil

        guard isRecording else {
            handsFree = false
            return
        }
        isRecording = false
        sessionSeq += 1
        let dur = max(0.0, Date().timeIntervalSince1970 - recordingStartedAt)
        handsFree = false
        hud?.hide()

        pcmLock.lock()
        activeSessionSeq = 0
        pcmLock.unlock()

        let autoSubmit = config.autoSubmit
        let prefixEmoji = config.prefixEmoji
        let maxClips = config.maxClips

        audioQueue.async { [weak self] in
            guard let self = self else { return }
            if let eng = self.audioEngine {
                eng.inputNode.removeTap(onBus: 0)
                eng.stop()
                self.audioEngine = nil
            }

            self.pcmLock.lock()
            let samples = self.pcmSamples
            self.pcmSamples.removeAll(keepingCapacity: false)
            self.liveLevel = 0.0
            self.pcmLock.unlock()

            guard send else { return }

            // 50ms RMS energy gate: drops accidental taps & pure silence
            let audioDur = Double(samples.count) / 16000.0
            guard max(dur, audioDur) >= 0.28, samples.count >= 4480 else { return }

            let frameLen = 800
            var maxFrameRms = 0.0
            var voicedFrames = 0
            var idx = 0
            while idx + frameLen <= samples.count {
                var sumSq = 0.0
                for j in idx..<(idx + frameLen) {
                    let v = Double(samples[j]) / 32768.0
                    sumSq += v * v
                }
                let rms = sqrt(sumSq / Double(frameLen))
                if rms > maxFrameRms { maxFrameRms = rms }
                if rms >= 0.008 { voicedFrames += 1 }
                idx += frameLen
            }
            guard maxFrameRms >= 0.010, voicedFrames >= 3 else { return }

            DispatchQueue.global(qos: .userInitiated).async {
                try? FileManager.default.createDirectory(atPath: Paths.clipsDir, withIntermediateDirectories: true)
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.dateFormat = "yyyyMMdd-HHmmss-SSS"
                let stem = df.string(from: Date())
                let wavPath = "\(Paths.clipsDir)/\(stem).wav"
                let m4aPath = "\(Paths.clipsDir)/\(stem).m4a"

                guard writeWavFile(samples: samples, sampleRate: 16000, to: wavPath) else { return }
                var finalPath = m4aPath
                if convertWavToM4a(wavPath: wavPath, m4aPath: m4aPath) {
                    try? FileManager.default.removeItem(atPath: wavPath)
                } else {
                    finalPath = wavPath
                }
                pruneOldClips(maxClips: maxClips)

                let payload = prefixEmoji ? "🎙️ \(finalPath)" : finalPath
                pasteIntoFrontmostApp(payload, autoSubmit: autoSubmit)
            }
        }
    }

    private func handleFlagsChanged(keyCode: Int64, flags: CGEventFlags, eventTime: Double) {
        guard keyCode == config.hotkey.keyCode else { return }
        let isDown = flags.contains(config.hotkey.modifierFlag)

        if isDown && !hotkeyDown {
            hotkeyDown = true
            keyDownEventTime = eventTime
            otherKeyPressedDuringHold = false
            if !isRecording {
                startRecording(handsFreeMode: false)
            } else if handsFree {
                stopRecording(send: true)
            }
        } else if !isDown && hotkeyDown {
            hotkeyDown = false
            guard isRecording else { return }
            let held = max(0.0, eventTime - keyDownEventTime)
            if otherKeyPressedDuringHold && held < 0.6 {
                stopRecording(send: false)
                return
            }
            if !handsFree {
                if held < 0.35 {
                    handsFree = true
                    refreshHUD()
                } else {
                    stopRecording(send: true)
                }
            }
        }
    }

    private func handleKeyDown(keyCode: Int64, eventTime: Double) {
        guard isRecording else { return }
        if keyCode == 53 { // Esc cancels recording
            stopRecording(send: false)
            return
        }
        if hotkeyDown && !handsFree {
            otherKeyPressedDuringHold = true
            if max(0.0, eventTime - keyDownEventTime) < 0.45 {
                stopRecording(send: false)
            }
        }
    }
}

// MARK: - CLI Flag Parsing & Daemon Control

func parseConfigOverrides(from args: [String], base: AppConfig) -> AppConfig {
    var cfg = base
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--hotkey":
            if i + 1 < args.count, let choice = HotkeyChoice(rawValue: args[i + 1]) {
                cfg.hotkey = choice
                i += 1
            } else {
                fputs("Invalid --hotkey. Choose: right_option | right_command | right_shift | right_control\n", stderr)
                exit(2)
            }
        case "--no-submit":
            cfg.autoSubmit = false
        case "--no-hud":
            cfg.showHud = false
        case "--no-preview":
            cfg.livePreview = false
        case "--no-emoji":
            cfg.prefixEmoji = false
        default:
            break
        }
        i += 1
    }
    return cfg
}

func runForeground(flags: [String]) -> Never {
    let cfg = parseConfigOverrides(from: flags, base: AppConfig.load())
    try? FileManager.default.createDirectory(atPath: Paths.dataDir, withIntermediateDirectories: true)

    if let existing = readRunningDaemonPid(), existing != getpid() {
        fputs("rawvoice is already running (pid \(existing)). Run `rawvoice stop` first.\n", stderr)
        exit(1)
    }
    try? "\(getpid())\n".write(toFile: Paths.pidFile, atomically: true, encoding: .utf8)

    let cleanupPid: () -> Void = {
        if let cur = try? String(contentsOfFile: Paths.pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           cur == "\(getpid())" {
            try? FileManager.default.removeItem(atPath: Paths.pidFile)
        }
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let engine = RawVoiceEngine(config: cfg)
    engine.start()

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let shutdown: () -> Void = {
        if engine.isRecording { engine.stopRecording(send: false) }
        cleanupPid()
        exit(0)
    }
    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigInt.setEventHandler(handler: shutdown)
    sigInt.resume()
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sigTerm.setEventHandler(handler: shutdown)
    sigTerm.resume()

    app.run()
    cleanupPid()
    exit(0)
}

func startBackground(flags: [String]) -> Int32 {
    if let pid = readRunningDaemonPid() {
        print("rawvoice is already running (pid \(pid)).")
        return 0
    }
    try? FileManager.default.createDirectory(atPath: Paths.dataDir, withIntermediateDirectories: true)
    let logURL = URL(fileURLWithPath: Paths.logFile)
    if !FileManager.default.fileExists(atPath: Paths.logFile) {
        FileManager.default.createFile(atPath: Paths.logFile, contents: nil)
    }
    guard let logHandle = try? FileHandle(forWritingTo: logURL) else {
        fputs("Failed to open log file: \(Paths.logFile)\n", stderr)
        return 1
    }
    logHandle.seekToEndOfFile()

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: Paths.selfBinaryPath)
    proc.arguments = ["run"] + flags
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = logHandle
    proc.standardError = logHandle
    do {
        try proc.run()
    } catch {
        fputs("Failed to spawn rawvoice daemon: \(error.localizedDescription)\n", stderr)
        return 1
    }

    // Wait briefly so pidfile is flushed
    let deadline = Date().timeIntervalSince1970 + 2.0
    while Date().timeIntervalSince1970 < deadline {
        if let pid = readRunningDaemonPid(), pid == proc.processIdentifier {
            print("Started rawvoice (pid \(pid)). Log: \(Paths.logFile)")
            return 0
        }
        usleep(40_000)
    }
    if isProcessAlive(proc.processIdentifier) {
        print("Started rawvoice (pid \(proc.processIdentifier)). Log: \(Paths.logFile)")
        return 0
    }
    fputs("rawvoice exited unexpectedly. Check log: \(Paths.logFile)\n", stderr)
    return 1
}

func stopBackground() -> Int32 {
    guard let pid = readRunningDaemonPid() else {
        try? FileManager.default.removeItem(atPath: Paths.pidFile)
        print("rawvoice is not running.")
        return 0
    }
    _ = kill(pid, SIGTERM)
    let deadline = Date().timeIntervalSince1970 + 2.0
    while Date().timeIntervalSince1970 < deadline {
        if !isProcessAlive(pid) { break }
        usleep(40_000)
    }
    if isProcessAlive(pid) {
        _ = kill(pid, SIGKILL)
    }
    try? FileManager.default.removeItem(atPath: Paths.pidFile)
    print("Stopped rawvoice (pid \(pid)).")
    return 0
}

// MARK: - Entrypoint

setbuf(stdout, nil)
setbuf(stderr, nil)

let cliArgs = Array(CommandLine.arguments.dropFirst())
let cmd = cliArgs.first ?? "help"
let rest = Array(cliArgs.dropFirst())

switch cmd {
case "--mcp", "mcp":
    exit(runMCPServer())
case "start":
    exit(startBackground(flags: rest))
case "stop":
    exit(stopBackground())
case "run":
    runForeground(flags: rest)
case "setup":
    let hasCodexFlag = rest.contains("--codex")
    let hasAgyFlag = rest.contains("--antigravity") || rest.contains("--agy")
    let dryRun = rest.contains("--dry-run")
    let both = !hasCodexFlag && !hasAgyFlag
    let summary = performSetup(codex: both || hasCodexFlag, antigravity: both || hasAgyFlag, dryRun: dryRun)
    for line in summary.lines { print(line) }
    exit(summary.ok ? 0 : 1)
case "uninstall":
    let summary = performUninstall()
    for line in summary.lines { print(line) }
    exit(summary.ok ? 0 : 1)
case "status":
    printStatus()
    exit(0)
case "--version", "-v":
    print("rawvoice \(kAppVersion)")
    exit(0)
case "--help", "-h", "help":
    printHelp()
    exit(0)
default:
    fputs("Unknown command: \(cmd)\nRun `rawvoice --help` for usage.\n", stderr)
    exit(2)
}
