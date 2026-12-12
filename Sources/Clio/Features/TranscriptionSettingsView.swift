import SwiftUI

// MARK: - Settings View

/// Settings panel for transcription. Shows the model catalogue (bundled
/// NB-Whisper Large plus downloadable multilingual Whisper models) and the
/// per-run defaults that `TranscriptionRunner` reads from `UserDefaults`.
struct TranscriptionSettingsView: View {
    @ObservedObject private var service = TranscriptionService.shared
    @ObservedObject private var vibeService = VibeVoiceDiarizationService.shared

    // Persisted defaults
    @AppStorage("transcription.defaultModel")    private var defaultModelRaw = TranscriptionModel.large.rawValue
    @AppStorage("transcription.verbatim")        private var verbatim = false
    @AppStorage("transcription.language")        private var language = "no"
    @AppStorage("transcription.validateMode")    private var validateMode = "warn"
    @AppStorage("transcription.accuracyLevel")   private var accuracyLevelRaw = TranscriptionAccuracyLevel.default.rawValue
    @AppStorage("transcription.autoDiarization") private var autoDiarization = true
    @AppStorage("transcription.defaultSpeakers") private var defaultSpeakers = 2
    @AppStorage("transcription.diarizationEngine") private var diarizationEngine = "vibevoice"
    // Transient UI state
    @State private var installState: ActionState = .idle
    @State private var updateState: ActionState = .idle
    @State private var versionString: String? = nil
    @State private var downloadError: String? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                installSection
                Divider()
                defaultsSection
            }
            .padding(24)
        }
        .frame(width: 480)
        .onAppear { loadVersion() }
        .onChange(of: defaultModelRaw) { _, newValue in
            let model = TranscriptionModel(rawValue: newValue) ?? .fallback
            // "Ordrett" is backed by a separate NB-Whisper checkpoint only.
            // Silently keeping the toggle on for a multilingual model would
            // promise something the engine cannot deliver.
            if verbatim && !model.supportsVerbatimVariant {
                verbatim = false
            }
            downloadError = nil
        }
    }

    // MARK: - Install section

    private var installSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Installasjon", systemImage: "wrench.and.screwdriver")

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    // Status row
                    HStack(spacing: 8) {
                        Image(systemName: service.isInstalled ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(service.isInstalled ? .green : .red)
                        Text("Transkripsjonsmotoren følger med appen")
                            .font(.system(size: 13, weight: .medium))

                        if let ver = versionString {
                            Text("(\(ver))")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }

                        Spacer()
                    }

                    // Install / Update buttons
                    HStack(spacing: 8) {
                        if service.isBundledRuntime {
                           Text("Transkripsjonen kjører lokalt på denne Macen (whisper.cpp/Metal). Ingen Python-installasjon kreves.")
                               .font(.system(size: 11))
                               .foregroundStyle(.secondary)
                               .fixedSize(horizontal: false, vertical: true)
                        } else if !service.isInstalled {
                           ActionButton(
                               label: "Installer",
                               systemImage: "arrow.down.circle",
                               state: installState
                           ) {
                               performInstall()
                           }
                        } else {
                           ActionButton(
                               label: "Oppdater",
                               systemImage: "arrow.triangle.2.circlepath",
                               state: updateState
                           ) {
                               performUpdate()
                           }
                        }
                    }

                    if case .downloading(let model, let message) = service.modelDownloadState {
                        HStack(spacing: 8) {
                           ProgressView()
                               .progressViewStyle(.circular)
                               .scaleEffect(0.65)
                           Text("\(model.displayName) lastes ned")
                               .font(.system(size: 11))
                               .foregroundStyle(.secondary)
                           Text(message)
                               .font(.system(size: 11))
                               .foregroundStyle(.secondary)
                           Spacer()
                        }
                    } else if case .ready(let model) = service.modelDownloadState {
                        HStack(spacing: 8) {
                           Image(systemName: "checkmark.circle.fill")
                               .foregroundStyle(.green)
                           Text("\(model.displayName) er lastet ned og klar til bruk.")
                               .font(.system(size: 11))
                               .foregroundStyle(.secondary)
                           Spacer()
                        }
                    } else if case .failed(let message) = service.modelDownloadState {
                        HStack(spacing: 8) {
                           Image(systemName: "exclamationmark.triangle.fill")
                               .foregroundStyle(.orange)
                           Text(message)
                               .font(.system(size: 11))
                               .foregroundStyle(.secondary)
                           Spacer()
                        }
                    }

                    if !service.isInstalled {
                        Text("Den innebygde NB-Whisper-modellen mangler i denne byggversjonen. Transkribering er ikke mulig før appen er bygget på nytt.")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
        }
    }

    // MARK: - Defaults section

    private var defaultsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Standardinnstillinger", systemImage: "slider.horizontal.3")

            GroupBox {
                VStack(alignment: .leading, spacing: 14) {

                    // Model catalogue
                    modelSection

                    Divider()

                    // Transkripsjonsformat
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Transkripsjonsformat") {
                            Picker("", selection: $verbatim) {
                                Text("Renset").tag(false)
                                Text("Ordrett").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 180)
                            .disabled(!selectedModel.supportsVerbatimVariant)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            if !selectedModel.supportsVerbatimVariant {
                                Text("Ordrett finnes bare for NB-Whisper Large. \(selectedModel.displayName) skriver alltid renset tekst — velg NB-Whisper hvis du trenger fyllord og nøling ordrett.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if verbatim {
                                Text("Alle lyder skrives ned nøyaktig slik de ble sagt – fyllord (ehm, liksom), nøling og gjentakelser tas med.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Text("Bruk dette når du analyserer talemønstre eller trenger fullstendig kilde.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                if !WhisperCppEngine.isVerbatimBundled {
                                    Text("Ordrett-modellen er ikke bygget inn i denne versjonen ennå — bruker standardmodellen i mellomtiden.")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.orange)
                                }
                            } else {
                                Text("Fyllord (ehm, liksom), nøling og gjentakelser fjernes automatisk. Gir flytende tekst klar for analyse.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Text("Anbefalt for de fleste intervjuer.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(AppColors.accent.opacity(0.8))
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider()

                    // Language picker
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Språk") {
                            Picker("", selection: $language) {
                                Text("Bokmål").tag("no")
                                Text("Nynorsk").tag("nn")
                                Text("Engelsk").tag("en")
                                Text("Auto (blandet språk)").tag("auto")
                            }
                            .labelsHidden()
                            .frame(width: 180)
                        }
                        if language == "auto" {
                            Text("""
                            Modellen gjenkjenner hovedspråket i opptaket automatisk. Whisper kan transkribere \
                            enkelte engelske avsnitt i et norsk opptak, men bytter ikke språk per avsnitt — for \
                            opptak som veksler mye mellom norsk og engelsk, velg en flerspråklig Whisper-modell.
                            """)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        } else if selectedModel.isMultilingual, language == "no" {
                            Text("Du har valgt en flerspråklig modell og Bokmål. For opptak som veksler mellom norsk og engelsk bør du velge «Auto (blandet språk)».")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Divider()

                    // Transcription accuracy (real beam-search width via whisper.cpp)
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Transkripsjonsnøyaktighet") {
                            Picker("", selection: $accuracyLevelRaw) {
                                ForEach(TranscriptionAccuracyLevel.allCases) { level in
                                    Text(level.displayName).tag(level.rawValue)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 220)
                        }
                        Text(accuracyLevel.levelDescription)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider()

                    // Speaker diarization
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Automatisk talerutskilling", isOn: $autoDiarization)
                        Text("Etter transkribering identifiseres talere lokalt på denne Macen (FluidAudio, Apple Neural Engine). Ordrett tekst og innhold endres ikke — bare hvem som sa hva. RØDE-opptak med egne kanaler bruker kanalene i stedet for modellen.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if autoDiarization {
                            LabeledContent("Antall talere") {
                                Picker("", selection: $defaultSpeakers) {
                                    Text("Automatisk").tag(0)
                                    Text("2").tag(2)
                                    Text("3").tag(3)
                                    Text("4").tag(4)
                                }
                                .labelsHidden()
                                .frame(width: 140)
                            }
                            Text("Brukes av FluidAudio. VibeVoice finner talerantallet selv.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Divider()

                        LabeledContent("Talerutskilling") {
                            Picker("", selection: $diarizationEngine) {
                                Text("VibeVoice (modellbasert)").tag("vibevoice")
                                Text("FluidAudio (rask)").tag("fluid")
                            }
                            .labelsHidden()
                            .frame(width: 200)
                        }
                        if diarizationEngine == "vibevoice" {
                            Text("VibeVoice-ASR gir bedre talerutskilling, også når stemmene ligner. Modellen er 5,3 GB og lastes ned én gang; opptak deles i 3-minuttersbiter med overlapp for å holde minnebruken flat. Første kjøring er treg.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            switch vibeService.stage {
                            case .loadingModel:
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Laster VibeVoice-modellen (5,3 GB første gang)…")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            case .processing:
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Kjører VibeVoice…")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            case .failed(let message):
                                Text(message)
                                    .font(.system(size: 11))
                                    .foregroundStyle(AppColors.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                            default:
                                if vibeService.isModelLoaded {
                                    Label("VibeVoice-modellen er lastet og klar", systemImage: "checkmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(AppColors.success)
                                } else {
                                    Button("Forbered VibeVoice-modellen") {
                                        Task { try? await vibeService.prepareModel() }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        } else {
                            Text("FluidAudio kjører på Neural Engine og er rask. Bruk VibeVoice når to talere høres like ut, eller når du vil at modellen skal avgjøre hvem som snakker.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Divider()

                    // Validation mode
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Kvalitetskontroll") {
                            Picker("", selection: $validateMode) {
                                Text("Advar (anbefalt)").tag("warn")
                                Text("Merk usikre").tag("flag")
                                Text("Prøv på nytt").tag("retry")
                                Text("Av").tag("none")
                            }
                            .labelsHidden()
                            .frame(width: 160)
                        }
                        Text(validateModeDescription)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 0)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
        }
    }

    private var accuracyLevel: TranscriptionAccuracyLevel {
        TranscriptionAccuracyLevel(rawValue: accuracyLevelRaw) ?? .default
    }

    // MARK: - Model section

    private var selectedModel: TranscriptionModel {
        TranscriptionModel(rawValue: defaultModelRaw) ?? .fallback
    }

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Modell") {
                Picker("", selection: $defaultModelRaw) {
                    ForEach(TranscriptionModel.allCases) { model in
                        Text(model.displayName).tag(model.rawValue)
                    }
                }
                .labelsHidden()
                .frame(width: 260)
            }

            Text(selectedModel.recommendation)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Label(selectedModel.languageCoverage, systemImage: "globe")
                Spacer()
                Text(selectedModel.approxDownloadSize)
                Text(selectedModel.estimatedRAM)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

            modelAvailabilityRow
        }
    }

    @ViewBuilder
    private var modelAvailabilityRow: some View {
        if selectedModel.isBundledWithApp || WhisperModelStore.shared.isInstalled(selectedModel) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(AppColors.success)
                Text(selectedModel.isBundledWithApp
                     ? "Følger med appen — klar til bruk."
                     : "Lastet ned — klar til bruk.")
                    .font(.system(size: 11))
                Spacer()
            }
        } else if case .downloading(let active, let message) = service.modelDownloadState,
                  active == selectedModel {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: service.modelDownloadProgress)
                    .progressViewStyle(.linear)
                Text("Laster ned \(selectedModel.displayName) — \(message)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    performDownload(selectedModel)
                } label: {
                    Label("Last ned \(selectedModel.displayName) (\(selectedModel.approxDownloadSize))",
                          systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent)

                if let downloadError {
                    Text(downloadError)
                        .font(.system(size: 11))
                        .foregroundStyle(AppColors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Modellen lastes ned én gang og lagres lokalt på denne Macen.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func performDownload(_ model: TranscriptionModel) {
        downloadError = nil
        Task {
            do {
                try await service.downloadModel(model, announce: true)
            } catch {
                await MainActor.run {
                    downloadError = error.localizedDescription
                }
            }
        }
    }

    private var validateModeDescription: String {
        switch validateMode {
        case "warn":  return "Logger potensielle problemer (hull, gjentakelser, hallusinasjoner) til diagnoseloggen uten å endre resultatet."
        case "flag":  return "Markerer usikre segmenter i JSON-utdataene. Disse kan vises dempet i editoren."
        case "retry": return "Ikke støttet ennå i denne versjonen — fungerer som «Advar» i mellomtiden."
        case "none":  return "Ingen kvalitetskontroll kjøres etter transkripsjon."
        default:      return ""
        }
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.5)
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
    }

    private func loadVersion() {
        Task {
            await MainActor.run {
                versionString = "whisper.cpp (GGML/Metal)"
            }
        }
    }

    private func performInstall() {
        installState = .running
        Task {
            do {
                try await service.install()
                await MainActor.run { installState = .success }
                loadVersion()
            } catch {
                await MainActor.run { installState = .failed(error.localizedDescription) }
            }
        }
    }

    private func performUpdate() {
        updateState = .running
        Task {
            do {
                try await service.update()
                await MainActor.run { updateState = .success }
                loadVersion()
            } catch {
                await MainActor.run { updateState = .failed(error.localizedDescription) }
            }
        }
    }
}

// MARK: - Action state

private enum ActionState: Equatable {
    case idle
    case running
    case success
    case failed(String)
}

// MARK: - Action Button

private struct ActionButton: View {
    let label: String
    let systemImage: String
    let state: ActionState
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                switch state {
                case .idle, .failed:
                    Image(systemName: systemImage)
                    Text(label)
                case .running:
                    ProgressView()
                        .progressViewStyle(.circular)
                        .scaleEffect(0.65)
                    Text(label + "...")
                case .success:
                    Image(systemName: "checkmark")
                    Text("Fullført")
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(state == .running)
    }
}
