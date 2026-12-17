import Foundation
import SwiftUI

/// The microphone, and the filter between what you say and what reaches the agent.
extension AppModel {
    /// Prepares the voice engine ahead of a session (asking for the microphone only if it was
    /// already granted), so the first session starts listening at once.
    func prepareVoice() async {
        if voice == nil, Permissions.microphone { _ = await ensureVoice() }
        AppLog.write("sensors: voice \(voice != nil ? "ready" : "off") · ax \(Permissions.accessibility) · screen \(Permissions.screenRecording) · mic \(Permissions.microphone)")
    }

    /// Creates the voice engine on demand (asking for the microphone if needed).
    private func ensureVoice() async -> Bool {
        if voice != nil { return true }
        if !Permissions.microphone {
            guard await Permissions.requestMicrophone() else {
                report("Microphone access is off. Allow it in System Settings › Privacy › Microphone")
                return false
            }
        }
        do {
            let v = try VoiceFactory.make()
            v.onPartial = { [weak self] text in
                guard let self, self.overlay.micActive else { return }
                self.overlay.transcript = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            v.onFinal = { [weak self] text in self?.finalTranscript(text) }
            v.onLevel = { [weak self] level in
                guard let self, self.overlay.micActive else { return }
                self.overlay.pushLevel(level)
            }
            v.isComplete = { [weak self] text in await self?.decider?.isCompleteCommand(text) ?? false }
            voice = v
            AppLog.write("voice: engine ready")
            return true
        } catch {
            report("Voice unavailable: \(error.localizedDescription)")
            return false
        }
    }

    /// Starts the microphone for the current session and reports any failure on screen.
    func startListening() {
        Task {
            guard await ensureVoice(), let voice else { return }
            do {
                try voice.start()
                AppLog.write("voice: listening")
            } catch {
                report("Couldn’t start the microphone: \(error.localizedDescription)")
            }
        }
    }

    /// The mic button mutes and unmutes without ending the session.
    func toggleVoice() {
        if overlay.micActive {
            voice?.stop()
            overlay.micActive = false
            overlay.transcript = ""
            overlay.levels = Array(repeating: 0, count: overlay.levels.count)
            AppLog.write("voice: muted")
        } else {
            overlay.micActive = true
            startListening()
        }
    }

    /// Speech recognition changed (local or cloud, service, key): the next listen uses it.
    func applySpeechSettings() async {
        let wasListening = voice?.isRunning ?? false
        voice?.stop()
        voice = nil
        AppLog.write("voice: \(SpeechSettings.backend.rawValue)")
        if wasListening { startListening() } else if Permissions.microphone { _ = await ensureVoice() }
    }

    /// A finished utterance. "Stop" and its kin stop the agent locally; half sentences wait for
    /// the rest; small talk is ignored; neither interrupts a task in progress. The checks model
    /// (about 0.1 s, on device) helps decide.
    private func finalTranscript(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let lower = t.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if replies.speaking {
            // Parachute's own spoken reply, picked up by the microphone; "stop" still stops it.
            if ["stop", "stop it", "be quiet", "quiet"].contains(lower) { replies.stop() }
            return
        }
        // "Stop" and "wait" never go to the model.
        let firstWord = lower.split(whereSeparator: { !$0.isLetter }).first.map(String.init) ?? ""
        let shortStop = ["stop", "wait", "cancel"].contains(firstWord) && lower.split(separator: " ").count <= 6
        if shortStop || ["never mind", "nevermind", "hold on"].contains(lower) {
            heldSpeech = ""
            stopAgent()
            return
        }
        let utterance = heldSpeech.isEmpty ? t : heldSpeech + " " + t
        heldExpiry?.cancel()
        // "Continue" resumes a paused or interrupted task (and would otherwise read as small talk).
        if engine.hasOpenTask, ["continue", "keep going", "go on", "carry on", "resume", "go ahead", "yes continue"].contains(lower) {
            heldSpeech = ""
            overlay.transcript = ""
            engine.userSaid(t)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let verdict = await self.decider?.classify(utterance)
            let words = utterance.split(whereSeparator: { $0.isWhitespace }).count
            // Speech cut off mid-sentence: the transcriber ends it with "…".
            let trailing = utterance.trimmingCharacters(in: .whitespaces)
            let cutOff = trailing.hasSuffix("...") || trailing.hasSuffix("…")
            // Right after Parachute asked something, any answer goes through.
            if !self.engine.awaitingAnswer {
                if let v = verdict, v.intent == "chitchat", words <= 4 {
                    AppLog.write("voice: ignored (small talk): \(utterance)")
                    self.heldSpeech = ""
                    withAnimation { self.overlay.transcript = "" }
                    return
                }
                // The completeness score is only trusted when it is clearly low (real requests
                // scored 0.36 to 0.76, cut-off fragments 0.23 to 0.52).
                if cutOff || (verdict?.complete ?? 1) < 0.3 {
                    self.hold(utterance)
                    return
                }
            }
            self.heldSpeech = ""
            self.overlay.transcript = ""
            self.engine.userSaid(utterance)
        }
    }

    /// Keeps an unfinished utterance for up to 4 s, to be joined with what follows.
    private func hold(_ utterance: String) {
        AppLog.write("voice: holding unfinished: \(utterance)")
        heldSpeech = utterance
        overlay.transcript = utterance
        heldExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.heldSpeech == utterance else { return }
            AppLog.write("voice: dropped unfinished: \(utterance)")
            self.heldSpeech = ""
            withAnimation { self.overlay.transcript = "" }
        }
    }
}
