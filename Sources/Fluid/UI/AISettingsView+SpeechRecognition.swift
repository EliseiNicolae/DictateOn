//
//  AISettingsView+SpeechRecognition.swift
//  fluid
//
//  Extracted from AISettingsView.swift to keep view body under lint limit.
//

import SwiftUI

extension VoiceEngineSettingsView {
    // MARK: - Speech Recognition Card

    var speechRecognitionCard: some View {
        let selectedModel = self.settings.selectedSpeechModel
        let activeModel = self.viewModel.isSpeechModelInstalled(selectedModel) ? selectedModel : nil
        let hasActiveModel = activeModel != nil
        let otherModels = self.viewModel.filteredSpeechModels.filter { model in
            guard let activeModel else { return true }
            return model != activeModel
        }

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: FluidPageLayout.sectionSpacing) {
                // Stats Panel - Dynamic bars that update based on selected model
                self.modelStatsPanel
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(self.theme.palette.contentBackground.opacity(0.6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(self.theme.palette.cardBorder.opacity(0.3), lineWidth: 1)
                            )
                            .shadow(
                                color: self.theme.metrics.cardShadow.color.opacity(self.theme.metrics.cardShadow.opacity),
                                radius: self.theme.metrics.cardShadow.radius,
                                x: self.theme.metrics.cardShadow.x,
                                y: self.theme.metrics.cardShadow.y
                            )
                    )

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                            Text("Click a row to preview. Press Activate to load the model.")
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                            Spacer()
                        }

                        // Active + Other models list
                        VStack(alignment: .leading, spacing: 10) {
                            if let activeModel {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Active Model")
                                        .font(self.theme.typography.sectionTitle)
                                        .foregroundStyle(self.voiceEngineTitleText)
                                    self.speechModelCard(for: activeModel)
                                }
                            } else {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Active Model")
                                        .font(self.theme.typography.sectionTitle)
                                        .foregroundStyle(self.voiceEngineTitleText)
                                    Label(
                                        self.viewModel.installations.isChecking ? "Checking downloaded models…"
                                            : (self.viewModel.installations.state == .failed ? "Couldn't check downloaded models. Try again." : "No active model yet. Download and activate one below."),
                                        systemImage: self.viewModel.installations.canUseModelActions ? "arrow.down.circle" : "info.circle"
                                    )
                                    .font(self.theme.typography.bodySmall)
                                    .foregroundStyle(self.voiceEngineSecondaryText)
                                    if self.viewModel.installations.state == .failed {
                                        Button("Retry check") { self.viewModel.installations.refresh() }
                                            .fluidGlassAction(quiet: true)
                                    }
                                }
                            }

                            Divider().padding(.vertical, 2)

                            VStack(alignment: .leading, spacing: 6) {
                                Text(hasActiveModel ? "Other Models" : "Available Models")
                                    .font(self.theme.typography.sectionTitle)
                                    .foregroundStyle(self.voiceEngineTitleText)
                                VStack(spacing: 8) {
                                    ForEach(otherModels) { model in
                                        self.speechModelCard(for: model)
                                    }
                                }
                            }
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(self.theme.palette.cardBackground.opacity(0.9))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(self.theme.palette.cardBorder.opacity(0.3), lineWidth: 1)
                                )
                                .shadow(
                                    color: self.theme.metrics.cardShadow.color.opacity(self.theme.metrics.cardShadow.opacity),
                                    radius: self.theme.metrics.cardShadow.radius,
                                    x: self.theme.metrics.cardShadow.x,
                                    y: self.theme.metrics.cardShadow.y
                                )
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Stats panel showing speed/accuracy bars that animate when model changes
    var modelStatsPanel: some View {
        let model = self.viewModel.previewSpeechModel

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(model.humanReadableName)
                                .font(.fluidSystem(size: 16, weight: .bold))
                                .foregroundStyle(self.theme.palette.primaryText)

                            if let badge = model.badgeText {
                                Text(badge)
                                    .font(.fluidSystem(.caption2))
                                    .fontWeight(.semibold)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(badge == "Our Pick" ? .cyan.opacity(0.2) : .orange.opacity(0.2)))
                                    .foregroundStyle(badge == "Our Pick" ? .cyan : .orange)
                            }

                            Spacer()
                        }

                        Text(model.cardDescription)
                            .font(self.theme.typography.bodySmall)
                            .foregroundStyle(self.voiceEngineSecondaryText)
                            .lineLimit(2)

                        if let descriptor = model.parakeetDescriptor {
                            Text(descriptor.creditLine)
                                .font(self.theme.typography.caption)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                                // A fixed vertical size here can push the page above the toolbar.
                                .lineLimit(2)
                        }
                    }

                    HStack(spacing: 8) {
                        Label(self.viewModel.speechModelDownloadSize(model), systemImage: "internaldrive")
                            .font(self.theme.typography.bodySmall)
                            .foregroundStyle(self.voiceEngineSecondaryText)

                        if model.requiresAppleSilicon {
                            Text("Apple Silicon")
                                .font(self.theme.typography.bodySmallStrong)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(self.theme.palette.accent.opacity(0.2)))
                                .foregroundStyle(self.theme.palette.accent)
                        }

                        Text(model.languageSupport)
                            .font(self.theme.typography.bodySmallStrong)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.quaternary))
                            .foregroundStyle(self.voiceEngineSecondaryText)

                        Spacer()
                    }

                    if let supportedLanguageCodes = model.supportedLanguageCodes {
                        Text(supportedLanguageCodes)
                            .font(self.theme.typography.bodySmall)
                            .foregroundStyle(self.voiceEngineSecondaryText)
                            .lineLimit(2)
                            .help(model.supportedLanguageNames ?? supportedLanguageCodes)
                    }

                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if model.hasPerformanceRatings {
                    HStack(spacing: 16) {
                        LiquidBar(
                            fillPercent: model.speedPercent,
                            color: .yellow,
                            secondaryColor: .orange,
                            icon: "bolt.fill",
                            label: "Speed"
                        )

                        LiquidBar(
                            fillPercent: model.accuracyPercent,
                            color: Color.fluidGreen,
                            secondaryColor: .cyan,
                            icon: "target",
                            label: "Accuracy"
                        )
                    }
                    .frame(width: 140, alignment: .center)
                    .help("Relative ratings for comparing models, not measured transcription accuracy.")
                    .animation(.spring(response: 0.5, dampingFraction: 0.7), value: model.id)
                }
            }
        }
        .padding(.vertical, 6)
    }

    func speechModelCard(for model: SettingsStore.SpeechModel) -> some View {
        let isSelected = self.viewModel.previewSpeechModel == model
        let isConfiguredActive = self.viewModel.isActiveSpeechModel(model)
        let isActive = isConfiguredActive && self.viewModel.isSpeechModelInstalled(model) && self.viewModel.asr.isAsrReady

        return HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(isSelected ? Color.fluidGreen : self.theme.palette.cardBorder.opacity(0.25))
                .frame(width: 8, height: 8)
                .overlay(
                    Circle()
                        .stroke(isSelected ? Color.fluidGreen : self.theme.palette.cardBorder.opacity(0.5), lineWidth: 1)
                )

            self.speechModelLogoView(for: model)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(model.humanReadableName)
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.voiceEngineTitleText)
                Text(self.speechModelSubtitle(for: model))
                    .font(self.theme.typography.body)
                    .foregroundStyle(self.voiceEngineSecondaryText)

                HStack(spacing: 12) {
                    if model.hasPerformanceRatings {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                                .font(.fluidSystem(size: 11))
                                .foregroundStyle(.yellow)
                            Text("Speed \(Int(model.speedPercent * 100))%")
                                .font(self.theme.typography.bodyStrong)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                        }

                        HStack(spacing: 4) {
                            Image(systemName: "target")
                                .font(.fluidSystem(size: 11))
                                .foregroundStyle(Color.fluidGreen)
                            Text("Acc \(Int(model.accuracyPercent * 100))%")
                                .font(self.theme.typography.bodyStrong)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                        }
                    }

                    if isSelected && !isActive {
                        Text("Previewing")
                            .font(self.theme.typography.bodyStrong)
                            .foregroundStyle(self.voiceEngineSecondaryText)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Action area: Show progress if THIS model is being downloaded
            if self.viewModel.asr.deletingModelID == model.id {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("Deleting…")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.voiceEngineSecondaryText)
                }
                .accessibilityLabel("Deleting \(model.humanReadableName)")
            } else if self.viewModel.downloadingModel == model {
                // This specific model is currently being downloaded
                HStack(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 4) {
                        if self.viewModel.isCancellingModelDownload {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Cancelling…")
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                        } else if self.viewModel.asr.modelPreparationPhase == .downloading,
                                  let progress = self.viewModel.asr.downloadProgress
                        {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .frame(width: 90)
                            Text("\(Int(progress * 100))%")
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                        } else {
                            ProgressView()
                                .controlSize(.mini)
                            Text(self.viewModel.asr.modelPreparationStatusText)
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                        }
                    }

                    Button(self.viewModel.isCancellingModelDownload ? "Cancelling…" : "Cancel") {
                        self.viewModel.cancelSpeechModelDownload()
                    }
                    .fluidOutlinedButton()
                    .controlSize(.small)
                    .disabled(self.viewModel.isCancellingModelDownload)
                }
            } else if (self.viewModel.asr.isDownloadingModel
                || self.viewModel.asr.isLoadingModel
                || self.viewModel.asr.isCancellingModelPreparation)
                && isConfiguredActive
                && !self.viewModel.asr.isAsrReady
            {
                // Active model is loading/downloading (for Activate flow)
                HStack(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 4) {
                        if self.viewModel.asr.isCancellingModelPreparation {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Cancelling…")
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                        } else if self.viewModel.asr.isDownloadingModel,
                                  self.viewModel.asr.modelPreparationPhase == .downloading,
                                  let progress = self.viewModel.asr.downloadProgress
                        {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .frame(width: 90)
                            Text("\(Int(progress * 100))%")
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                        } else {
                            ProgressView()
                                .controlSize(.mini)
                            Text(self.viewModel.asr.modelPreparationStatusText)
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.voiceEngineSecondaryText)
                        }
                    }

                    Button(self.viewModel.asr.isCancellingModelPreparation ? "Cancelling…" : "Cancel") {
                        self.viewModel.cancelActiveModelPreparation()
                    }
                    .fluidOutlinedButton()
                    .controlSize(.small)
                    .disabled(self.viewModel.asr.isCancellingModelPreparation)
                }
            } else if !self.viewModel.installations.canUseModelActions {
                if self.viewModel.installations.isChecking {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Checking downloads…")
                            .font(self.theme.typography.bodySmall)
                            .foregroundStyle(self.voiceEngineSecondaryText)
                    }
                } else {
                    Button("Retry check") { self.viewModel.installations.refresh() }
                        .fluidGlassAction(quiet: true)
                }
            } else if self.viewModel.isSpeechModelInstalled(model) {
                HStack(spacing: 8) {
                    if isActive {
                        self.speechModelLanguagePicker(for: model)
                            .disabled(self.viewModel.areSpeechModelActionsBlocked)

                        Text("Active")
                            .font(self.theme.typography.bodySmallStrong)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.fluidGreen.opacity(0.25)))
                            .foregroundStyle(Color.fluidGreen)
                    } else {
                        Button("Activate") {
                            self.viewModel.activateSpeechModel(model)
                        }
                        .fluidGlassAction(prominent: true)
                        .disabled(self.viewModel.areSpeechModelActionsBlocked)
                    }

                    if isSelected {
                        Button {
                            self.viewModel.deleteSpeechModel(model)
                        } label: {
                            Image(systemName: "trash")
                                .font(.fluidSystem(size: 15))
                                .foregroundStyle(.red.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                        .disabled(self.viewModel.areSpeechModelActionsBlocked)
                        .opacity(isSelected ? 1 : 0)
                        .allowsHitTesting(isSelected)
                        .accessibilityHidden(!isSelected)
                    }
                }
            } else {
                ZStack(alignment: .trailing) {
                    Text("Not downloaded")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.voiceEngineTertiaryText)
                        .opacity(isSelected ? 0 : 1)

                    Button("Download") {
                        self.viewModel.previewSpeechModel = model
                        self.viewModel.downloadSpeechModel(model)
                    }
                    .fluidGlassAction(prominent: true)
                    .disabled(self.viewModel.areSpeechModelActionsBlocked)
                    .opacity(isSelected ? 1 : 0)
                    .allowsHitTesting(isSelected)
                    .accessibilityHidden(!isSelected)
                }
                .frame(width: 120, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.2), value: isSelected)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? self.theme.palette.cardBackground.opacity(0.8) : .clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isSelected ? self.theme.palette.cardBorder.opacity(0.6) : self.theme.palette.cardBorder.opacity(0.25), lineWidth: 1)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isActive ? Color.fluidGreen.opacity(0.9) : .clear, lineWidth: 2)
                )
        )
        .onTapGesture {
            self.viewModel.previewSpeechModel = model
        }
        .opacity(self.viewModel.asr.isRunning ? 0.6 : 1.0)
        .allowsHitTesting(!self.viewModel.asr.isRunning)
    }

    @ViewBuilder
    private func speechModelLanguagePicker(for model: SettingsStore.SpeechModel) -> some View {
        if model.isCohereV2Model {
            Menu {
                // English first, then a divider and the other languages.
                self.cohereLanguageButton(.english)
                Divider()
                ForEach(SettingsStore.CohereLanguage.allCases.filter { $0 != .english }) { language in
                    self.cohereLanguageButton(language)
                }
            } label: { Label(self.settings.selectedCohereLanguage.displayName, systemImage: "globe") }
                .fluidDropdownStyle()
        }
    }

    private func cohereLanguageButton(_ language: SettingsStore.CohereLanguage) -> some View {
        Button {
            guard language != self.settings.selectedCohereLanguage else { return }
            self.settings.selectedCohereLanguage = language
        } label: {
            HStack {
                Text(language.displayName)
                if language == self.settings.selectedCohereLanguage {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    private func speechModelSubtitle(for model: SettingsStore.SpeechModel) -> String {
        model.isCohereV2Model ? model.languageSupport : model.displayName
    }

    var modelStatusView: some View {
        HStack(spacing: 12) {
            if (self.viewModel.asr.isDownloadingModel || self.viewModel.asr.isLoadingModel) && !self.viewModel.asr.isAsrReady {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).fixedSize()
                    Text(self.viewModel.asr.isLoadingModel ? "Loading model…" : "Downloading model…")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.voiceEngineSecondaryText)
                }
            } else if self.viewModel.asr.isAsrReady {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.fluidGreen).font(self.theme.typography.bodySmall)
                Text("Ready").font(self.theme.typography.bodySmall).foregroundStyle(self.voiceEngineSecondaryText)

                Button(action: { Task { await self.viewModel.deleteModels() } }) {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("Delete")
                    }
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            } else if self.viewModel.asr.modelsExistOnDisk {
                Image(systemName: "doc.fill").foregroundStyle(self.theme.palette.accent).font(self.theme.typography.bodySmall)
                Text("Cached")
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.voiceEngineSecondaryText)

                Button(action: { Task { await self.viewModel.deleteModels() } }) {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("Delete")
                    }
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 8) {
                    Button(action: { Task { await self.viewModel.downloadModels() } }) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle.fill")
                            Text("Download")
                        }
                        .font(self.theme.typography.bodySmall)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(.blue)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(self.theme.palette.cardBackground.opacity(0.8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(self.theme.palette.cardBorder.opacity(0.5), lineWidth: 1)))
    }

    // MARK: - Speech Model Logo View

    private func speechModelLogoView(for model: SettingsStore.SpeechModel) -> some View {
        let isNvidia = model.provider == .nvidia

        return ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(self.speechModelBackgroundColor(for: model))

            Image(isNvidia ? "Provider_NVIDIA" : "Provider_Cohere")
                .resizable()
                .aspectRatio(contentMode: .fit)
                // NVIDIA logo larger to fill more of the container
                .frame(width: isNvidia ? 24 : 18, height: isNvidia ? 24 : 18)
        }
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func speechModelBackgroundColor(for model: SettingsStore.SpeechModel) -> Color {
        // Keep the NVIDIA mark on a light background in both appearances.
        if model.provider == .nvidia {
            return Color(red: 0.97, green: 0.97, blue: 0.97)
        }
        return Color(hex: model.brandColorHex)?.opacity(0.2) ?? self.theme.palette.cardBackground
    }
}

extension Notification.Name {
    static let openCustomDictionaryFromVoiceEngine = Notification.Name("OpenCustomDictionaryFromVoiceEngine")
}
