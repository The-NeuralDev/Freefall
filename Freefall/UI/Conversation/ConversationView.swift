import SwiftUI

struct ConversationView: View {
    @Bindable var appState: AppState
    @State private var draft = ""
    @State private var showTextComposer = false
    @State private var pulsePhase = false
    @FocusState private var isComposerFocused: Bool

    private var hasMessagesOrPartial: Bool {
        !appState.messages.isEmpty || !appState.partialTranscript.isEmpty
    }

    private var isDownloadingModels: Bool {
        let sidecar = appState.voice.sidecar
        return appState.activeStackModelIDs.contains { sidecar.inventoryItem(for: $0).downloading }
    }

    private var aggregateDownloadSummary: (progress: Double, label: String)? {
        let sidecar = appState.voice.sidecar
        let items = appState.activeStackModelIDs.map { sidecar.inventoryItem(for: $0) }
        guard items.contains(where: \.downloading) else { return nil }

        let fallbackTotalMB: [String: Double] = [
            LLMModelOption.gemma4E4BID: 4939.0,
            STTModelOption.nemotronStreamingID: 721.0,
            TTSModelOption.kokoroID: 371.0
        ]

        var downloadedSum: Double = 0
        var totalSum: Double = 0
        var speedSum: Double = 0

        for item in items {
            let estTotal = item.totalMB > 0 ? item.totalMB : (item.sizeMB > 0 ? item.sizeMB : (fallbackTotalMB[item.id] ?? 0))
            if item.downloaded {
                let sz = max(item.sizeMB, estTotal)
                downloadedSum += sz
                totalSum += sz
            } else {
                downloadedSum += min(item.downloadedMB > 0 ? item.downloadedMB : item.sizeMB, estTotal > 0 ? estTotal : .greatestFiniteMagnitude)
                totalSum += estTotal
                if item.downloading {
                    speedSum += item.speedMBps
                }
            }
        }

        let fraction = totalSum > 0 ? min(1.0, max(0.0, downloadedSum / totalSum)) : 0
        let pct = Int((fraction * 100.0).rounded())
        var label = totalSum > 0
            ? "\(ModelInventoryItem.formatMB(downloadedSum, precise: true)) / \(ModelInventoryItem.formatMB(totalSum, precise: true)) · \(pct)%"
            : "\(ModelInventoryItem.formatMB(downloadedSum, precise: true)) downloaded"
        if speedSum >= 0.05 {
            label += " · \(String(format: "%.1f MB/s", speedSum))"
        }
        return (fraction, label)
    }

    private var liveLoadingStage: String {
        let sidecar = appState.voice.sidecar
        if sidecar.isSettingUp {
            return sidecar.setupStage.isEmpty ? "Setting up local engine…" : sidecar.setupStage
        }
        if let agg = aggregateDownloadSummary {
            return agg.label
        }
        if let stage = sidecar.lastHealth?.loadingStage, !stage.isEmpty, stage != "Ready" {
            return stage
        }
        return "Warming up voice engine…"
    }

    var body: some View {
        ZStack {
            // Main canvas: either centered voice-first stage or scrolling transcript
            if !hasMessagesOrPartial {
                voiceStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                transcriptStream
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // Floating status pill (hidden while center stage is already showing loading progress)
            if !(appState.isEngineBusy && !hasMessagesOrPartial) {
                VStack {
                    floatingStatusPill
                        .padding(.top, 18)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .allowsHitTesting(true)
                .transition(.opacity)
            }

            // Bottom floating voice controls / optional text composer + bottom-right keyboard icon
            VStack(spacing: 10) {
                Spacer()

                if !appState.statusMessage.isEmpty && !appState.isEngineBusy {
                    errorToast
                        .padding(.horizontal, 28)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if showTextComposer {
                    composerBar
                        .padding(.horizontal, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    bottomVoiceDock
                        .padding(.horizontal, 24)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .padding(.bottom, 22)
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showTextComposer)
        .animation(.easeInOut(duration: 0.25), value: appState.isEngineBusy)
        .animation(.easeInOut(duration: 0.25), value: appState.isSessionActive)
        .animation(.easeInOut(duration: 0.25), value: appState.isOrbVisible)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                pulsePhase = true
            }
        }
        .onChange(of: showTextComposer) { _, open in
            if open {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    isComposerFocused = true
                }
            } else {
                isComposerFocused = false
            }
        }
    }

    // MARK: - Floating Top Status Pill

    private var floatingStatusPill: some View {
        HStack(spacing: 11) {
            if appState.isEngineBusy {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.85)
            } else {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7.5, height: 7.5)
                    .shadow(color: statusDotColor.opacity(0.65), radius: appState.isSessionActive ? 5 : 0)
            }

            Text(appState.isEngineBusy ? compactLoadingLabel : statusTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(FreefallTheme.textPrimary)
                .lineLimit(1)

            Divider()
                .frame(height: 14)
                .overlay(FreefallTheme.border)

            Button {
                appState.resetConversation()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(
                        (appState.messages.isEmpty || appState.isEngineBusy)
                            ? FreefallTheme.textTertiary.opacity(0.55)
                            : FreefallTheme.textSecondary
                    )
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(appState.messages.isEmpty || appState.isEngineBusy)
            .help(appState.messages.isEmpty ? "No conversation to reset" : "Reset conversation")
            .accessibilityLabel("Reset conversation")
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 38)
        .freefallGlass(in: Capsule(style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    }

    private var compactLoadingLabel: String {
        if appState.voice.sidecar.isSettingUp { return "Setting up" }
        if isDownloadingModels { return "Downloading" }
        return "Warming up"
    }

    // MARK: - Voice-First Center Stage

    private var voiceStage: some View {
        VStack(spacing: 24) {
            Spacer()

            if !appState.isOrbVisible {
                AIOrbView(
                    state: appState.isEngineBusy ? .thinking : appState.orbState,
                    displaySize: 108,
                    presetBucket: .lg,
                    dotSizeMultiplier: 1.0,
                    audioLevel: appState.isSessionActive && !appState.isMuted ? appState.level : (appState.isEngineBusy ? (pulsePhase ? 0.22 : 0.06) : 0),
                    settleAfterSeconds: nil
                )
                .frame(height: 132)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }

            VStack(spacing: 8) {
                Text(stageHeadline)
                    .font(.system(size: 23, weight: .semibold, design: .rounded))
                    .foregroundStyle(FreefallTheme.textPrimary)

                Text(stageSubtitle)
                    .font(.system(size: 13.5))
                    .foregroundStyle(FreefallTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                    .animation(.easeInOut(duration: 0.2), value: stageSubtitle)
            }

            if appState.isEngineBusy {
                VStack(spacing: 10) {
                    HStack(spacing: 9) {
                        ProgressView()
                            .controlSize(.small)
                        Text(liveLoadingStage)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(FreefallTheme.textSecondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .freefallGlass(in: Capsule(style: .continuous))

                    if appState.voice.sidecar.isSettingUp {
                        ProgressView(value: appState.voice.sidecar.setupProgress, total: 1.0)
                            .tint(Color(red: 0.325, green: 0.824, blue: 0.863))
                            .frame(width: 220)
                    } else if let agg = aggregateDownloadSummary {
                        ProgressView(value: agg.progress, total: 1.0)
                            .tint(Color(red: 0.325, green: 0.824, blue: 0.863))
                            .frame(width: 240)
                    }
                }
                .padding(.top, 2)
            } else if !appState.voice.sidecar.isVenvInstalled {
                Button {
                    appState.requestSetupConfirmation()
                } label: {
                    Label("Set Up Engine", systemImage: "arrow.down.circle.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                }
                .buttonStyle(StudioButtonStyle(variant: .primary))
                .padding(.top, 4)
            } else if !appState.isSessionActive && appState.hasMissingModels {
                Button {
                    appState.makeReady()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 14.5, weight: .semibold))
                        Text("Make Freefall Ready")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .buttonStyle(StudioButtonStyle(variant: .primary))
                .shadow(color: .white.opacity(0.14), radius: 18, y: 4)
                .padding(.top, 4)
            } else if !appState.isSessionActive {
                Button {
                    appState.startSession()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "waveform")
                            .font(.system(size: 14.5, weight: .semibold))
                        Text("Start Live Conversation")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .buttonStyle(StudioButtonStyle(variant: .primary))
                .shadow(color: .white.opacity(0.14), radius: 18, y: 4)
                .padding(.top, 4)
            }

            Spacer()
        }
        .padding(.horizontal, 32)
        .padding(.top, 40)
        .padding(.bottom, 56)
    }

    private var stageHeadline: String {
        if appState.isEngineBusy {
            if appState.voice.sidecar.isSettingUp { return "Setting up Freefall" }
            if isDownloadingModels { return "Preparing Freefall" }
            return "Waking up Freefall"
        }
        if appState.isSessionActive {
            return appState.isMuted ? "Microphone muted" : "Listening…"
        }
        if appState.hasMissingModels {
            return "Let's get Freefall ready"
        }
        return "Ready when you are"
    }

    private var stageSubtitle: String {
        if appState.isEngineBusy {
            if isDownloadingModels {
                return "Downloading required models locally on your Mac."
            }
            return "Everything warms up right here — voice starts automatically."
        }
        if appState.isSessionActive {
            return appState.isMuted ? "Unmute whenever you want to talk." : "Speak naturally. Interrupt anytime."
        }
        if appState.hasMissingModels {
            return "Download required models locally before starting a live conversation."
        }
        return "Speak freely. Nothing leaves your Mac."
    }

    // MARK: - Bottom Voice Dock & Corner Keyboard Button

    private var bottomVoiceDock: some View {
        ZStack {
            // Centered voice controls only when active or inside an existing conversation
            if appState.isSessionActive || (hasMessagesOrPartial && !appState.isEngineBusy) {
                HStack(spacing: 10) {
                    if appState.isSessionActive {
                        Button {
                            appState.toggleMute()
                        } label: {
                            Image(systemName: appState.isMuted ? "mic.slash.fill" : "mic")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(appState.isMuted ? FreefallTheme.critical : FreefallTheme.textPrimary)
                                .frame(width: 36, height: 36)
                                .background(Circle().fill(FreefallTheme.surfaceElevated))
                        }
                        .buttonStyle(.plain)
                        .help(appState.isMuted ? "Unmute mic" : "Mute mic")

                        Button {
                            appState.stopSession()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 11, weight: .bold))
                                Text("End Voice")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .background(Capsule().fill(FreefallTheme.critical))
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            appState.startSession()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "waveform")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("Start Live Voice")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 16)
                            .frame(height: 38)
                            .background(Capsule().fill(Color.white.opacity(0.96)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(5)
                .freefallGlass(in: Capsule(style: .continuous))
                .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            }

            // Icon-only keyboard toggle anchored in the bottom-right corner
            HStack {
                Spacer()
                Button {
                    showTextComposer = true
                } label: {
                    Image(systemName: "keyboard")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(FreefallTheme.textSecondary)
                        .frame(width: 40, height: 40)
                        .freefallGlass(in: Circle())
                }
                .buttonStyle(.plain)
                .help("Open text input")
                .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
            }
        }
    }

    // MARK: - Optional Text Composer Bar

    private var composerBar: some View {
        HStack(spacing: 10) {
            Button {
                appState.toggleSession()
            } label: {
                Group {
                    if appState.isEngineBusy && !appState.isSessionActive {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(FreefallTheme.surfaceElevated))
                    } else {
                        Image(systemName: appState.isSessionActive ? "stop.fill" : "waveform")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(appState.isSessionActive ? Color.white : Color.black)
                            .frame(width: 34, height: 34)
                            .background(
                                Circle()
                                    .fill(appState.isSessionActive ? FreefallTheme.critical : Color.white.opacity(appState.isEngineBusy ? 0.35 : 1))
                            )
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(appState.isEngineBusy && !appState.isSessionActive)
            .help(appState.isEngineBusy ? "Warming up…" : (appState.isSessionActive ? "End live voice" : "Start live voice"))

            TextField(appState.isEngineBusy ? "Warming up…" : "Message Freefall…", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .foregroundStyle(FreefallTheme.textPrimary)
                .focused($isComposerFocused)
                .onSubmit(submitDraft)
                .disabled(appState.isEngineBusy)
                .padding(.horizontal, 6)

            Button {
                submitDraft()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle((draftTrimmed.isEmpty || appState.isEngineBusy) ? FreefallTheme.textTertiary : Color.black)
                    .frame(width: 30, height: 30)
                    .background(
                        Circle()
                            .fill((draftTrimmed.isEmpty || appState.isEngineBusy) ? FreefallTheme.surfaceElevated : Color.white)
                    )
            }
            .buttonStyle(.plain)
            .disabled(draftTrimmed.isEmpty || appState.isEngineBusy)

            Button {
                showTextComposer = false
            } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(FreefallTheme.textSecondary)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(FreefallTheme.surface))
            }
            .buttonStyle(.plain)
            .help("Hide text input")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .freefallGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.32), radius: 18, y: 6)
    }

    // MARK: - Error Toast

    private var errorToast: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 13))
                .foregroundStyle(FreefallTheme.warning)
            Text(appState.statusMessage)
                .font(.system(size: 12))
                .foregroundStyle(FreefallTheme.textSecondary)
                .lineLimit(2)
            Spacer()
            Button {
                appState.statusMessage = ""
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FreefallTheme.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .freefallGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Transcript Stream

    private var transcriptStream: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(appState.messages) { msg in
                        messageRow(msg)
                            .id(msg.id)
                    }
                    if !appState.partialTranscript.isEmpty {
                        HStack {
                            Spacer(minLength: 80)
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(appState.partialTranscript)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(Color.black.opacity(0.78))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(Color.white.opacity(0.72))
                                    )
                                Text("Listening…")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(FreefallTheme.live)
                                    .padding(.horizontal, 4)
                            }
                        }
                        .id("partial-transcript")
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 74)
                .padding(.bottom, 96)
            }
            .onChange(of: appState.messages.count) { _, _ in
                if let last = appState.messages.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .onChange(of: appState.messages.last?.text) { _, _ in
                if let last = appState.messages.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
            .onChange(of: appState.partialTranscript) { _, newValue in
                if !newValue.isEmpty {
                    proxy.scrollTo("partial-transcript", anchor: .bottom)
                }
            }
        }
    }

    private func messageRow(_ msg: ChatMessage) -> some View {
        HStack {
            if msg.role == .user { Spacer(minLength: 80) }

            VStack(alignment: msg.role == .user ? .trailing : .leading, spacing: 5) {
                if msg.role == .assistant && !msg.toolCalls.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(msg.toolCalls) { tc in
                            HStack(spacing: 4) {
                                Image(systemName: tc.isError ? "exclamationmark.triangle" : "wrench.and.screwdriver")
                                    .font(.system(size: 9))
                                Text(tc.name)
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                if let ms = tc.durationMs {
                                    Text("\(Int(round(ms))) ms")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(FreefallTheme.textTertiary)
                                }
                            }
                            .foregroundStyle(tc.isError ? FreefallTheme.critical : FreefallTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(FreefallTheme.surface))
                            .overlay(Capsule().strokeBorder(FreefallTheme.border, lineWidth: 1))
                            .help(tc.resultSummary.isEmpty ? tc.argumentsSummary : tc.resultSummary)
                        }
                    }
                    .padding(.horizontal, 2)
                }

                Text(msg.text)
                    .font(.system(size: 13.5))
                    .foregroundStyle(msg.role == .user ? Color.black : FreefallTheme.textPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(msg.role == .user ? Color.white.opacity(0.94) : FreefallTheme.surfaceElevated)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(msg.role == .user ? .clear : FreefallTheme.border, lineWidth: 1)
                    )
            }

            if msg.role != .user { Spacer(minLength: 80) }
        }
    }

    // MARK: - Helpers

    private var draftTrimmed: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitDraft() {
        let text = draftTrimmed
        guard !text.isEmpty else { return }
        draft = ""
        appState.sendTextMessage(text)
    }

    private var statusTitle: String {
        if appState.dictation.isActive {
            return appState.dictation.statusLabel
        }
        return switch appState.orbState {
        case .idle: "Ready"
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .toolCall: "Using Tool"
        case .toolResult: "Reading Result"
        case .speaking: "Speaking"
        case .muted: "Muted"
        case .error: "Attention"
        default: appState.orbState.shortLabel.capitalized
        }
    }

    private var statusDotColor: Color {
        switch appState.orbState {
        case .listening: FreefallTheme.live
        case .thinking, .reasoning, .toolCall, .toolResult, .weaving: FreefallTheme.warning
        case .speaking: Color.white
        case .muted, .error: FreefallTheme.critical
        case .waitingApproval: FreefallTheme.warning
        case .idle, .done: appState.voice.sidecar.lastHealth?.ready == true ? FreefallTheme.live : FreefallTheme.textTertiary
        }
    }
}
