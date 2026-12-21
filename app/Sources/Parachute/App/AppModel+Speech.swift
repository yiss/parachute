import Foundation
import ParachuteCore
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
            v.onStart = { [weak self] in
                guard let self, self.sessionActive, self.overlay.micActive else { return }
                self.speechRevision &+= 1
                self.decider?.newUtterance()
                if let perceiver = self.perceiver { Task { await perceiver.setSpeechActive(true) } }
                self.schedulePrefetch(delay: 0)
            }
            v.onPartial = { [weak self] text in
                guard let self, self.overlay.micActive else { return }
                self.overlay.transcript = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            v.onTooLong = { [weak self] in
                self?.stopListening()
                self?.report("Recording stopped. Hold Option again and try a shorter command.")
            }
            v.onFinal = { [weak self, weak v] u, release in
                guard let self, self.sessionActive, self.voice === v else { return }
                if let perceiver = self.perceiver { Task { await perceiver.setSpeechActive(false) } }
                self.finalTranscript(u.text, timing: CommandTiming(speechEnd: u.speechEndUptime, release: release, final: u.finalUptime))
            }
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
            guard await ensureVoice(), sessionActive, overlay.micActive, !holdActive, let voice else { return }
            do {
                try voice.start()
                AppLog.write("voice: listening")
            } catch {
                report("Couldn’t start the microphone: \(error.localizedDescription)")
            }
        }
    }

    func beginHold() -> Bool {
        guard sessionActive, Defaults.bool(.holdToCommand, default: false), !holdActive,
              !overlay.micActive, !ScreenLock.isLocked else { return false }
        if phase == .acting || phase == .thinking { stopAgent() }
        speechRevision &+= 1
        voice?.discardReleasedCommand()
        holdActive = true
        overlay.micActive = true
        overlay.transcript = ""
        Task { [weak self] in
            guard let self, await self.ensureVoice(), self.holdActive, self.sessionActive, let voice = self.voice else {
                self?.endHold(cancelled: true); return
            }
            do { try voice.start(held: true) }
            catch { self.endHold(cancelled: true); self.report("Couldn’t start the microphone: \(error.localizedDescription)") }
        }
        return true
    }

    func endHold(cancelled: Bool) {
        guard holdActive else { return }
        holdActive = false
        overlay.micActive = false
        overlay.transcript = ""
        if cancelled || !sessionActive || ScreenLock.isLocked { stopListening() }
        else { voice?.finishHold() }
        Task { await perceiver?.setSpeechActive(false) }
    }

    func stopListening() {
        holdActive = false
        hotkeys.cancelHold()
        speechRevision &+= 1
        decider?.newUtterance()
        heldExpiry?.cancel(); heldSpeech = ""
        voice?.stop()
        overlay.micActive = false
        Task { await perceiver?.setSpeechActive(false) }
    }

    func applyHoldMode() {
        stopListening()
        if sessionActive && !Defaults.bool(.holdToCommand, default: false) {
            overlay.micActive = true
            startListening()
        }
    }

    /// The mic button mutes and unmutes without ending the session.
    func toggleVoice() {
        if Defaults.bool(.holdToCommand, default: false) {
            if holdActive { hotkeys.cancelHold() } else { report("Hold the right Option key to speak.") }
            return
        }
        if overlay.micActive {
            stopListening()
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
        let wasListening = voice?.isRunning == true && !holdActive
        stopListening()
        voice = nil
        AppLog.write("voice: \(SpeechSettings.backend.rawValue)")
        if wasListening { overlay.micActive = true; startListening() } else if Permissions.microphone { _ = await ensureVoice() }
    }

    /// A finished utterance. "Stop" and its kin stop the agent locally; half sentences wait for
    /// the rest; small talk is ignored; neither interrupts a task in progress. The checks model
    /// (about 0.1 s, on device) helps decide.
    func finalTranscript(_ text: String, timing: CommandTiming) {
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
            engine.userSaid(t, timing: timing)
            return
        }
        // Releasing the hold explicitly ends the command. Let the model interpret short replies.
        if timing.release != nil, heldSpeech.isEmpty {
            overlay.transcript = ""
            engine.userSaid(utterance, timing: timing)
            return
        }
        let revision = speechRevision
        Task { [weak self] in
            guard let self else { return }
            let verdict = await self.decider?.classify(utterance)
            guard self.sessionActive, self.speechRevision == revision else { return }
            let words = utterance.split(whereSeparator: { $0.isWhitespace }).count
            // Speech cut off mid-sentence: the transcriber ends it with "…".
            let trailing = utterance.trimmingCharacters(in: .whitespaces)
            let cutOff = trailing.hasSuffix("...") || trailing.hasSuffix("…")
            // Right after Parachute asked something, any answer goes through.
            if !self.engine.awaitingAnswer {
                if let v = verdict, v.intent == "chitchat", words <= 4 {
                    AppLog.write("voice: ignored (small talk)")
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
            self.engine.userSaid(utterance, timing: timing)
        }
    }

    /// Keeps an unfinished utterance for up to 4 s, to be joined with what follows.
    private func hold(_ utterance: String) {
        AppLog.write("voice: holding unfinished")
        heldSpeech = utterance
        overlay.transcript = utterance
        heldExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.heldSpeech == utterance else { return }
            AppLog.write("voice: dropped unfinished")
            self.heldSpeech = ""
            withAnimation { self.overlay.transcript = "" }
        }
    }
}
