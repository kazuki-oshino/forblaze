import ForblazeCore
import ForblazeApplication
/// 本番とテストで同じ初期化経路にサービスを渡す。
@MainActor final class AppComposition {
    let session:SessionCoordinator
    let settings:SettingsCoordinator
    let model:DictationViewModel
    private var initialSetupProcessed=false
    private var recordingSession:SessionID?
    private var pendingSilence:SessionID?
    private let outputVolume:(any OutputVolumeControl)?
    func shouldPresentInitialSetup(for availability:Availability) -> Bool {
        guard !initialSetupProcessed else {return false}
        if availability.model == .preparing,availability.blockers == ["model"] {return false}
        initialSetupProcessed=true
        return !availability.canStart
    }
    var onChange:(()->Void)?
    var onSoundCue:((RecordingSoundCue,@escaping ()->Void)->Void)?
    init(speech:any SpeechService,clock:any SessionClock,trigger:any TriggerService,store:any SettingsStore,canStart:@escaping ()->Bool={true},input:LiveInputSession?=nil,diagnostics:DiagnosticRecorder?=nil,outputVolume:(any OutputVolumeControl)?=nil,voice:VoiceSession?=nil) {
        self.outputVolume=outputVolume
        session=SessionCoordinator(speech:speech,clock:clock,canStart:{ [weak voice] in (voice?.phase ?? .idle) == .idle && canStart() },input:input,diagnostics:diagnostics)
        settings=SettingsCoordinator(trigger:trigger,store:store)
        let settings=self.settings
        input?.punctuationEnabled={ [weak settings] in
            guard let preferences=settings?.current else {return false}
            return preferences.speechEngine == .apple && preferences.punctuationCorrection
        }
        let usesFinalTranscript = { [weak settings] in (settings?.current?.speechEngine ?? .apple) != .apple }
        input?.defersPublicationUntilStop = usesFinalTranscript
        input?.rexPreviewEnabled = { [weak settings] in
            guard let engine = settings?.current?.speechEngine else { return false }
            return engine.usesSpeechCPP || engine == .haas
        }
        input?.copyToClipboardEnabled={ [weak settings] in settings?.current?.copyToClipboard ?? false }
        input?.balancedInputEnabled={ [weak settings] in
            guard let preferences=settings?.current else {return false}
            return preferences.speechEngine == .apple && preferences.balancedInput
        }
        let session=self.session
        model=DictationViewModel(toggle:{ [weak session] in session?.toggle() },
                                copyRecovery:{ [weak input] in input?.copyRecoveryText() ?? false })
        session.onChange={ [weak self] state in
            guard let self else {return}
            if state.phase == .idle {self.restoreOutputVolume()}
            let showPreview = usesFinalTranscript() && input?.previewsInField != true && state.phase != .preparing
            self.model.update(state:state,preview:showPreview ? self.session.preview:nil,canCopyRecovery:input?.hasRecoveryText ?? false)
            self.onChange?()
        }
        session.onStarted={ [weak self] id in
            guard let self,self.session.state.session==id,self.session.state.phase == .listening,
                  self.recordingSession != id else {return}
            self.recordingSession=id
            if self.settings.current?.muteOutputDuringDictation == true {self.pendingSilence=id}
            let completed={ [weak self] in
                guard let self,self.pendingSilence==id,self.recordingSession==id,
                      self.session.state.session==id,self.session.state.phase == .listening else {return}
                self.pendingSilence=nil
                self.outputVolume?.silence()
            }
            if self.settings.current?.sounds ?? true,let play=self.onSoundCue {play(.start,completed)}
            else {completed()}
        }
        session.onStopped={ [weak self] id in
            guard let self,self.recordingSession==id,self.session.state.session==id,
                  self.session.state.phase == .finishing || self.session.state.phase == .stopping else {return}
            self.recordingSession=nil
            self.restoreOutputVolume()
            if self.settings.current?.sounds ?? true {self.onSoundCue?(.stop,{})}
        }
        trigger.onToggle={ [weak self] revision in
            guard let self,revision==self.settings.revision,!self.settings.capturing else {return}
            self.session.toggle()
        }
        voice?.canStart = { [weak session, weak settings] in
            session?.state.phase == .idle && settings?.capturing == false
        }
        trigger.onVoice = { [weak settings, weak voice] revision in
            guard revision == settings?.revision, settings?.capturing == false else { return }
            voice?.toggleVoice()
        }
        trigger.onSpeak = { [weak settings, weak voice] revision in
            guard revision == settings?.revision, settings?.capturing == false else { return }
            voice?.toggleSpeak()
        }
        trigger.onKeyInput={ [weak settings] in settings?.receive($0) }
        trigger.onEditingKey={ [weak session, weak input] in
            if session?.state.phase == .idle { input?.manualEdit() }
        }
        trigger.onManualInput={ [weak session] in
            guard session?.state.phase != .idle else { return }
            session?.send(usesFinalTranscript() ? .finishForRecovery(nil) : .manualInput)
        }
        settings.restoreAtStartup()
    }
    func configureLearning(input: LiveInputSession, dictionary: DictionaryEditorModel,
                           propose: @escaping (CorrectionCandidate) -> Void) {
        guard settings.current?.learnCorrections == true, settings.current?.speechEngine != .apple else {
            input.onCorrection = nil
            return
        }
        input.onCorrection = { [weak self, weak dictionary] id, original, edited in
            Task { @MainActor in
                guard let self, let dictionary, self.settings.current?.learnCorrections == true,
                      let proposal = await dictionary.recordCorrection(id, from: original, to: edited),
                      self.settings.current?.learnCorrections == true, self.session.state.phase == .idle else { return }
                propose(proposal)
            }
        }
    }

    func restoreOutputVolume() {
        pendingSilence=nil
        outputVolume?.restore()
    }
}
