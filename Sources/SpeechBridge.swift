// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import Foundation
import Speech
import AVFoundation

/* 2026-12-05: Skopo voice bubble. The page (mtλapp.html, skopoVoiceListen) posts
   "start" | "stop" | "cancel" to the "speech" bridge. This uses Apple's Speech
   framework (free; on-device when the phone supports it) and calls back:
     window.__skopoSpeechPartial(text)  while you talk
     window.__skopoSpeechFinal(text)    once, when done (text may be empty)
     window.__skopoSpeechError(code)    "denied" | "unavailable"
   The mic runs only between start and stop/cancel. The audio session goes back to
   the app's normal .playback + mixWithOthers setting (see WebViewStore.init) after. */
final class SpeechBridge {
    static let shared = SpeechBridge()

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var tapInstalled = false
    private var running = false
    private var lastText = ""

    func handle(_ command: String) {
        switch command {
        case "start": start()
        case "stop": finish()
        default: cancel()
        }
    }

    private static func jsString(_ s: String) -> String {
        // JSON-encode inside an array so every quote, newline and unicode line break is escaped.
        if let data = try? JSONSerialization.data(withJSONObject: [s]),
           let arr = String(data: data, encoding: .utf8), arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }

    private func call(_ js: String) {
        DispatchQueue.main.async {
            AppDelegate.shared?.webView?.evaluateJavaScript(js)
        }
    }

    private func fail(_ code: String) {
        call("window.__skopoSpeechError && window.__skopoSpeechError('\(code)')")
    }

    private func start() {
        cancel()
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else { self.fail("denied"); return }
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                DispatchQueue.main.async {
                    guard granted else { self.fail("denied"); return }
                    self.begin()
                }
            }
        }
    }

    private func begin() {
        guard let recognizer = recognizer, recognizer.isAvailable else { fail("unavailable"); return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            restoreSession()
            fail("unavailable")
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        lastText = ""

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            req.append(buffer)
        }
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            teardown()
            fail("unavailable")
            return
        }
        running = true
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, self.running else { return }
                if let result = result {
                    self.lastText = result.bestTranscription.formattedString
                    if result.isFinal { self.finish(); return }
                    self.call("window.__skopoSpeechPartial && window.__skopoSpeechPartial(\(SpeechBridge.jsString(self.lastText)))")
                } else if error != nil {
                    self.finish()
                }
            }
        }
    }

    /// Stop listening and hand the page what was heard (once).
    private func finish() {
        guard running else { return }
        running = false
        let text = lastText
        teardown()
        call("window.__skopoSpeechFinal && window.__skopoSpeechFinal(\(SpeechBridge.jsString(text)))")
    }

    /// Stop listening and send nothing (the bubble was closed).
    private func cancel() {
        running = false
        teardown()
    }

    private func teardown() {
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        let hadSession = request != nil
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        if hadSession { restoreSession() }
    }

    private func restoreSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.mixWithOthers])
        try? session.setActive(true)
    }
}
