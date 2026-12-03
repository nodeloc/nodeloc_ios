//
//  AudioModule.swift
//  nodeloc
//
//  `game.audio` (docs/game-container-design.md §5.2, §6.4): low-latency sound
//  effects from buffers decoded ahead of time, played on a pool of 16
//  `AVAudioPlayerNode`s, plus one streamed background track. The session is
//  `.ambient` — it respects the silent switch and mixes with other apps'
//  music. Mute is per game and remembered.
//

import AVFoundation
import Foundation

@MainActor
final class GameAudioModule: GameBridgeModule {
    static let voiceCount = 16
    /// Extensions tried when a key names a file without one ("sfx/deal").
    static let extensions = ["mp3", "m4a", "aac", "wav", "caf", "aiff"]

    let methods: Set<String> = [
        "audio.preload", "audio.play", "audio.stop",
        "audio.bgm.play", "audio.bgm.pause", "audio.bgm.resume", "audio.bgm.stop",
        "audio.setMasterVolume", "audio.setMuted",
    ]

    private struct Voice {
        let player = AVAudioPlayerNode()
        let varispeed = AVAudioUnitVarispeed()
        var handle: Int?
        var startedAt: Date = .distantPast
    }

    private let package: GamePackage
    private let engine = AVAudioEngine()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
    private var voices: [Voice] = []
    private var buffers: [String: AVAudioPCMBuffer] = [:]
    private var bgm: AVAudioPlayer?
    private var bgmVolume: Float = 1
    private var masterVolume: Float = 1
    private var nextHandle = 1
    private var isSuspended = false
    private var previousCategory: AVAudioSession.Category?
    private var configurationObserver: NSObjectProtocol?

    private var mutedKey: String { "games.audio.muted.\(package.gameID)" }
    private(set) var isMuted: Bool {
        get { UserDefaults.standard.bool(forKey: mutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: mutedKey) }
    }

    init(package: GamePackage) {
        self.package = package
        for _ in 0..<Self.voiceCount {
            let voice = Voice()
            engine.attach(voice.player)
            engine.attach(voice.varispeed)
            engine.connect(voice.player, to: voice.varispeed, format: format)
            engine.connect(voice.varispeed, to: engine.mainMixerNode, format: format)
            voices.append(voice)
        }
        applyVolume()
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.startEngineIfNeeded() }
        }
    }

    /// Called once when the container opens: the session, then the manifest's
    /// preload list in the background.
    func activate() {
        let session = AVAudioSession.sharedInstance()
        previousCategory = session.category
        let exclusive = package.manifest.audio?.session == "playback"
        try? session.setCategory(exclusive ? .playback : .ambient, mode: .default, options: exclusive ? [] : [.mixWithOthers])
        try? session.setActive(true)
        if let keys = package.manifest.audio?.preload, !keys.isEmpty {
            Task { await preload(keys) }
        }
    }

    func handle(_ method: String, params: GameBridgeParams) async throws -> Any? {
        switch method {
        case "audio.preload":
            await preload(try params.strings("keys"))
            return nil
        case "audio.play":
            let key = try params.string("key")
            let handle = params.int("handle") ?? allocateHandle()
            try await play(
                key: key, handle: handle,
                volume: Float(params.double("volume") ?? 1),
                loop: params.bool("loop") ?? false,
                rate: Float(params.double("rate") ?? 1)
            )
            return handle
        case "audio.stop":
            guard let handle = params.int("handle") else { throw GameBridgeError.invalid("handle") }
            stop(handle: handle)
            return nil
        case "audio.bgm.play":
            try playBGM(
                key: try params.string("key"),
                volume: Float(params.double("volume") ?? 1),
                fade: (params.double("fadeMs") ?? 0) / 1000
            )
            return nil
        case "audio.bgm.pause":
            bgm?.pause()
            return nil
        case "audio.bgm.resume":
            if !isSuspended { bgm?.play() }
            return nil
        case "audio.bgm.stop":
            bgm?.stop()
            bgm = nil
            return nil
        case "audio.setMasterVolume":
            guard let value = params.double("v") ?? params.double("volume") else { throw GameBridgeError.invalid("v") }
            masterVolume = Float(min(max(value, 0), 1))
            applyVolume()
            return nil
        case "audio.setMuted":
            setMuted(params.bool("muted") ?? false)
            return nil
        default:
            throw GameBridgeError(.notSupported, method)
        }
    }

    // MARK: Effects

    private func allocateHandle() -> Int {
        defer { nextHandle += 1 }
        return nextHandle
    }

    private func preload(_ keys: [String]) async {
        let wanted = keys.compactMap { key -> (String, URL)? in
            guard buffers[key] == nil, let url = resolve(key) else { return nil }
            return (key, url)
        }
        guard !wanted.isEmpty else { return }
        let format = self.format
        let loaded = await Task.detached(priority: .userInitiated) {
            wanted.compactMap { key, url in Self.decode(url, to: format).map { (key, $0) } }
        }.value
        for (key, box) in loaded { buffers[key] = box.buffer }
    }

    private func play(key: String, handle: Int, volume: Float, loop: Bool, rate: Float) async throws {
        if buffers[key] == nil { await preload([key]) }
        guard let buffer = buffers[key] else { throw GameBridgeError.invalid("no sound \(key)") }
        guard !isSuspended else { return }
        startEngineIfNeeded()
        guard engine.isRunning else { return }
        startVoice(buffer: buffer, handle: handle, volume: volume, loop: loop, rate: rate)
    }

    /// Synchronous on purpose: scheduling must not wait for the buffer to
    /// finish playing.
    private func startVoice(buffer: AVAudioPCMBuffer, handle: Int, volume: Float, loop: Bool, rate: Float) {
        // A free voice, else the one playing longest.
        let index = voices.indices.first { !voices[$0].player.isPlaying }
            ?? voices.indices.min { voices[$0].startedAt < voices[$1].startedAt }!
        let voice = voices[index]
        voice.player.stop()
        voice.player.volume = min(max(volume, 0), 1)
        voice.varispeed.rate = min(max(rate, 0.25), 4)
        voice.player.scheduleBuffer(buffer, at: nil, options: loop ? .loops : [], completionHandler: nil)
        voice.player.play()
        voices[index].handle = handle
        voices[index].startedAt = Date()
    }

    private func stop(handle: Int) {
        for index in voices.indices where voices[index].handle == handle {
            voices[index].player.stop()
            voices[index].handle = nil
        }
    }

    private func startEngineIfNeeded() {
        guard !engine.isRunning, !isSuspended else { return }
        engine.prepare()
        try? engine.start()
    }

    // MARK: Background music

    private func playBGM(key: String, volume: Float, fade: Double) throws {
        guard let url = resolve(key) else { throw GameBridgeError.invalid("no music \(key)") }
        bgm?.stop()
        let player: AVAudioPlayer
        do { player = try AVAudioPlayer(contentsOf: url) } catch { throw GameBridgeError.invalid("unreadable \(key)") }
        player.numberOfLoops = -1
        bgmVolume = min(max(volume, 0), 1)
        player.volume = 0
        player.prepareToPlay()
        bgm = player
        if !isSuspended { player.play() }
        player.setVolume(effectiveBGMVolume, fadeDuration: max(fade, 0))
    }

    private var effectiveBGMVolume: Float { isMuted ? 0 : bgmVolume * masterVolume }

    // MARK: Volume

    func setMuted(_ muted: Bool) {
        isMuted = muted
        applyVolume()
    }

    private func applyVolume() {
        engine.mainMixerNode.outputVolume = isMuted ? 0 : masterVolume
        bgm?.volume = effectiveBGMVolume
    }

    // MARK: Lifecycle

    /// The app went to the background: everything stops making sound.
    func suspend() {
        isSuspended = true
        bgm?.pause()
        for voice in voices { voice.player.stop() }
        engine.pause()
    }

    func resume() {
        isSuspended = false
        startEngineIfNeeded()
        bgm?.play()
    }

    /// Releases decoded audio when memory is tight; it is decoded again on
    /// next use.
    func releaseBuffers() {
        buffers.removeAll()
    }

    func reset() {
        for index in voices.indices {
            voices[index].player.stop()
            voices[index].handle = nil
        }
        bgm?.stop()
        bgm = nil
    }

    func teardown() {
        reset()
        engine.stop()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        if let previousCategory { try? session.setCategory(previousCategory) }
    }

    // MARK: Files

    /// A key relative to the package root, with or without its extension.
    private func resolve(_ key: String) -> URL? {
        if let url = package.resolve(key) { return url }
        for ext in Self.extensions {
            if let url = package.resolve("\(key).\(ext)") { return url }
        }
        return nil
    }

    /// Decoded buffers cross from the decoding task to the main actor once
    /// and are never touched there again until played.
    private struct BufferBox: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    nonisolated private static func decode(_ url: URL, to format: AVAudioFormat) -> BufferBox? {
        guard let file = try? AVAudioFile(forReading: url),
              let source = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: source)) != nil
        else { return nil }
        if source.format == format { return BufferBox(buffer: source) }
        guard let converter = AVAudioConverter(from: source.format, to: format) else { return nil }
        let ratio = format.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount(Double(source.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return source
        }
        guard status != .error, error == nil else { return nil }
        return BufferBox(buffer: output)
    }
}
