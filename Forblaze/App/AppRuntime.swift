import AppKit
import Foundation
import ForblazeCore
import ForblazeApplication
import ForblazeMacOS
import ForblazeCohere
@MainActor private final class AvailabilityGate {var value=Availability()}
/// 具体サービスを生成して接続する唯一の場所。
@MainActor final class AppRuntime {
    private let eligibility=AvailabilityGate()
    let permissions=ApplePermissionService()
    let trigger=CGEventTriggerMonitor()
    let speech:DictationSpeechService
    private let haasModel=HaasModel()
    private let nanoModel=CohereNanoModel()
    private let fullModel=CohereModel(.full)
    private let speechCPPModel=CohereModel(.speechCPP)
    private let speechCPPNanoModel=CohereModel(.speechCPPNano)
    let clock=MonotonicSessionClock()
    let focus:AXFocusService
    let dictionary=FileDictionaryStore()
    let diagnostics=DiagnosticRecorder(log:BoundedDiagnosticLog())
    let input:LiveInputSession
    let composition:AppComposition
    let interruptions:InterruptionCoordinator
    let system:SystemInterruptionMonitor
    let loginItems=LoginItemCoordinator(service:SMLoginItemService())
    let settings:SettingsCoordinator
    let session:SessionCoordinator
    let model:DictationViewModel
    let presenter:StatusPresenter
    private let voice: VoiceSession
    private let voicePanel: VoicePanelController
    private var suspended = false
    private let sounds=RecordingSoundPlayer()
    let settingsModel:SettingsViewModel
    let settingsWindow:SettingsWindowController
    private let editor: DictionaryEditorModel
    private let proposal = CorrectionProposalController()
    private var settingsTask:Task<Void,Never>?
    private var refreshTask:Task<Void,Never>?
    private var quitTask:Task<Void,Never>?
    init() {
        focus=AXFocusService(diagnostics:diagnostics)
        let nanoModel=self.nanoModel,fullModel=self.fullModel
        let speechCPPModel=self.speechCPPModel,speechCPPNanoModel=self.speechCPPNanoModel
        speech=DictationSpeechService(clock:clock,diagnostics:diagnostics,
                                     cohereTranscribe:{try await nanoModel.transcribe($0)},
                                     cohereFullTranscribe:{try await fullModel.transcribe($0)},
                                     cohereSpeechCPPTranscribe:{try await speechCPPModel.transcribe($0)},
                                     cohereSpeechCPPNanoTranscribe:{try await speechCPPNanoModel.transcribe($0)},
                                     haasRecognizer:haasModel.recognizer)
        let store=UserDefaultsSettingsStore(defaults:UserDefaults.standard)
        let jev=JevConfiguration.load(developmentFile:Bundle.main.object(forInfoDictionaryKey:"ForblazeEnvironmentFile") as? String)
        input=LiveInputSession(focus:focus,dictionary:dictionary,sink:CGEventTextSink(focus:focus,clock:clock),clock:clock,punctuationService:jev.map {JevPunctuationService(configuration:$0,log:JevUsageLog())},clipboard:SystemClipboardWriter(),diagnostics:diagnostics)
        speech.previewsInRex = { [weak input] in input?.previewsInRex == true }
        let eligibility=self.eligibility
        let voiceSettings = VoiceSettings(defaults: .standard)
        let voice = VoiceSession(audio: MacVoiceAudio {
            CohereModel.voiceRecognitionModel(preferNano: eligibility.value.speechEngine == .cohereSpeechCPPNano)
        }, settings: voiceSettings)
        self.voice = voice
        self.voicePanel = VoicePanelController(session: voice)
        let composition=AppComposition(speech:speech,clock:clock,trigger:trigger,store:store,canStart:{
            eligibility.value.canStart
        },input:input,diagnostics:diagnostics,outputVolume:SystemOutputVolumeControl(),voice:voice)
        self.composition=composition;settings=composition.settings;session=composition.session;model=composition.model
        interruptions=InterruptionCoordinator(session:session,trigger:trigger)
        system=SystemInterruptionMonitor(permissions:permissions,clock:clock)
        model.forblazeMode=settings.current?.forblazeMode ?? false
        presenter=StatusPresenter(model:model,voice:voice,settings:settings,positionStore:UserDefaultsPanelPositionStore(defaults:.standard))
        trigger.preservesRecordingAtPoint={ [weak presenter] in presenter?.containsPanel(at:$0) ?? false }
        settingsModel=SettingsViewModel(session:session,settings:settings,voiceSettings:voiceSettings,issues:{ [weak input] in input?.dictionaryIssues ?? [] },observations:{ [weak speech] in speech?.observations ?? [] })
        settingsModel.punctuationAvailable=jev != nil
        editor = DictionaryEditorModel(store: dictionary)
        settingsWindow=SettingsWindowController(model:settingsModel,dictionary:editor)
        applyLearningSettings()
        speech.farField=settings.current?.farField ?? true
        speech.prewarmEnabled=settings.current?.prewarmRecognition ?? false
        speech.bufferSize=settings.current?.speechBufferSize ?? .standard
        voice.onChange = { [weak self] in
            guard let self else { return }
            if self.voice.phase != .idle {
                self.input.cancelCorrectionObservation()
                self.proposal.hide()
            }
            self.refreshPanels()
        }
        trigger.onDisabled = { [weak self] in
            self?.permissions.eventTap = .failed
            self?.interrupt(.tapDisabled)
        }
        interruptions.onResume={ [weak self] in self?.refresh(recovering:true) }
        system.onEvent = { [weak self] in self?.interrupt($0) }
        system.onAvailability={ [weak self] value in self?.publishAvailability(value) }
        loginItems.onChange={ [weak self] in
            guard let self else {return}
            self.settingsModel.updateLogin(status:self.loginItems.status,error:self.loginItems.error)
        }
        settingsModel.onLoginChanged={ [weak loginItems] in loginItems?.setEnabled($0) }
        settingsModel.updateLogin(status:loginItems.status,error:nil)
        composition.onChange={ [weak self] in
            if self?.session.state.phase == .preparing { self?.proposal.hide() }
            self?.settingsModel.synchronize()
            self?.refreshPanels()
        }
        settings.onChange={ [weak self] in
            self?.settingsModel.synchronize()
            self?.speech.farField=self?.settings.current?.farField ?? true
            self?.speech.prewarmEnabled=self?.settings.current?.prewarmRecognition ?? false
            self?.speech.bufferSize=self?.settings.current?.speechBufferSize ?? .standard
            self?.model.forblazeMode=self?.settings.current?.forblazeMode ?? false
            self?.applyLearningSettings()
            self?.applySpeechSettings()
            self?.presenter.refresh()
        }
        haasModel.onChange={ [weak self] in self?.localModelChanged(.haas) }
        nanoModel.onChange={ [weak self] in self?.localModelChanged(.cohereNano) }
        fullModel.onChange={ [weak self] in self?.localModelChanged(.cohereFull) }
        speechCPPModel.onChange={ [weak self] in self?.localModelChanged(.cohereSpeechCPP) }
        speechCPPNanoModel.onChange={ [weak self] in self?.localModelChanged(.cohereSpeechCPPNano) }
        settingsModel.onDownloadModel={ [weak self] in self?.selectedLocalModel?.download() }
        speech.onLevel={ [weak model] in model?.level=$0 }
        speech.onProgress={ [weak model] in model?.modelProgress=$0 }
        composition.onSoundCue={ [weak sounds] cue,completion in
            guard let sounds else {completion();return}
            sounds.play(cue,completion:completion)
        }
        settingsModel.onPermission={ [weak self] in self?.refresh(request:$0) }
        settingsModel.onRefresh={ [weak self] in self?.refresh() }
        presenter.onSettings={ [weak self] in self?.openSettings() }
        presenter.onRefresh={ [weak self] in self?.refresh() }
        presenter.onPermission={ [weak self] in self?.refresh(request:$0) }
        presenter.onQuit={ [weak self] in self?.quit() }
        applySpeechSettings()
        system.start()
        refresh()
    }
    private func refreshPanels() {
        voicePanel.refresh(hidden: suspended || session.state.phase != .idle)
        presenter.refresh()
    }

    private func interrupt(_ event: SystemInterruption) {
        speech.setPreparationAvailable(false)
        proposal.hide()
        presenter.stopEffects()
        // 日本語の音声認識が未準備でも、選択範囲の読み上げは使える。
        if case .permissionsLost = event, eligibility.value.hasShortcutAccess {
            session.send(.interrupt(.permissionLost))
            if voice.phase == .recording, eligibility.value.permissions[.microphone] != .granted {
                voice.stop()
            }
            return
        }
        switch event {
        case .locked, .sleep, .quit: suspended = true
        case .resumed:
            suspended = false
            refreshPanels()
            interruptions.handle(event)
            return
        default: break
        }
        if voice.phase != .idle { voice.stop() }
        refreshPanels()
        interruptions.handle(event)
        if case .audioChanged = event, !suspended { refresh(recovering: true) }
    }

    private var selectedLocalModel:LocalSpeechModel? {
        switch permissions.speechEngine {
        case .apple:nil
        case .haas:haasModel
        case .cohereNano:nanoModel
        case .cohereFull:fullModel
        case .cohereSpeechCPP:speechCPPModel
        case .cohereSpeechCPPNano:speechCPPNanoModel
        }
    }
    private func applyLearningSettings() {
        composition.configureLearning(input: input, dictionary: editor) { [weak self] candidate in
            self?.proposal.show(candidate) { [weak self] choice in
                guard let self, self.settings.current?.learnCorrections == true else { return }
                Task {
                    await self.editor.updateLearning(choice)
                    if let error = self.editor.learningError, self.session.state.phase == .idle {
                        self.proposal.showError(error)
                    }
                }
            }
        }
        if input.onCorrection == nil { proposal.hide() }
    }
    private func applySpeechSettings() {
        let preferences=settings.current
        let cleanTranscript=preferences?.speechCPPCleanTranscript ?? false
        speechCPPModel.useCleanTranscript=cleanTranscript
        speechCPPNanoModel.useCleanTranscript=cleanTranscript
        let engine=preferences?.speechEngine ?? .apple
        guard permissions.speechEngine != engine else {return}
        if permissions.speechEngine == .haas {haasModel.unload()}
        speech.selectEngine(engine)
        permissions.speechEngine=engine
        let localModel=selectedLocalModel
        permissions.cohereModelStatus=localModel?.status ?? .missing
        settingsModel.downloadProgress=localModel?.downloadProgress
        var availability=eligibility.value
        availability.speechEngine=engine
        availability.model=localModel?.status ?? .unknown
        publishAvailability(availability)
        localModel?.prepareIfInstalled()
        refresh()
    }
    private func localModelChanged(_ engine:SpeechEngine) {
        guard permissions.speechEngine==engine,let localModel=selectedLocalModel else {return}
        settingsModel.downloadProgress=localModel.downloadProgress
        guard permissions.cohereModelStatus != localModel.status else {return}
        permissions.cohereModelStatus=localModel.status
        var availability=eligibility.value
        availability.model=localModel.status
        publishAvailability(availability)
        presenter.refresh()
        if localModel.status == .installed || localModel.status == .failed {refresh()}
    }
    private func publishAvailability(_ availability:Availability) {
        guard availability.speechEngine == permissions.speechEngine else {return}
        eligibility.value=availability;model.availability=availability;settingsModel.availability=availability
        if !availability.canStart {speech.setPreparationAvailable(false)}
    }
    func refresh(request:PermissionKind?=nil,recovering:Bool=false) {
        let previous=refreshTask
        previous?.cancel()
        refreshTask=Task { [self] in
            await previous?.value
            guard !Task.isCancelled else {return}
            if recovering {await session.awaitCleanup();trigger.stop();trigger.resetKeys()}
            if let request,eligibility.value.requiredPermissions.contains(request) {
                await session.shutdown();_=await permissions.request(request)
            }
            do {try trigger.start();permissions.eventTap = .available}
            catch {permissions.eventTap = .failed}
            let availability=await permissions.snapshot()
            guard !Task.isCancelled else {return}
            publishAvailability(availability)
            speech.setPreparationAvailable(availability.canStart)
            if availability.hasShortcutAccess,!suspended,!settings.capturing,settings.error != .restore {settings.restoreAtStartup()}
            presenter.refresh()
            if composition.shouldPresentInitialSetup(for:availability) {openSettings()}
        }
    }
    func openSettings() {
        proposal.hide()
        input.cancelCorrectionObservation()
        let previous=settingsTask
        settingsTask=Task { [self] in
            await previous?.value
            guard !Task.isCancelled else {return}
            await settingsModel.open()
            guard !Task.isCancelled else {return}
            settingsWindow.show()
        }
    }
    func quit() {NSApplication.shared.terminate(nil)}
    func prepareTermination() {
        guard quitTask==nil else {return}
        proposal.hide()
        suspended = true
        voice.dismiss()
        presenter.shutdown()
        speech.setPreparationAvailable(false)
        interruptions.handle(.quit)
        quitTask=Task { [self] in
            await voice.wait()
            await system.stop();await loginItems.shutdown()
            settingsTask?.cancel();await settingsTask?.value
            refreshTask?.cancel();await refreshTask?.value
            await session.shutdown();composition.restoreOutputVolume()
            await speech.closePreparation();await haasModel.close();await nanoModel.close();await fullModel.close()
            await speechCPPModel.close();await speechCPPNanoModel.close()
            trigger.stop();await diagnostics.close();NSApplication.shared.reply(toApplicationShouldTerminate:true)
        }
    }
}


private extension Availability {
    var hasShortcutAccess: Bool {
        eventTap == .available && permissions[.inputMonitoring] == .granted && permissions[.accessibility] == .granted
    }
}
