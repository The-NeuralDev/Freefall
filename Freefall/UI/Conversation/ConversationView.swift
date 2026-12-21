import SwiftUI

struct ConversationView: View {
    @Bindable var appState: AppState
    @State private var draft = ""
    @FocusState private var isComposerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            topBar

            Rectangle()
                .fill(FreefallTheme.border)
                .frame(height: 1)

            ZStack {
                if appState.messages.isEmpty {
                    emptyStage
                } else {
                    transcriptStream
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !appState.statusMessage.isEmpty || !appState.voice.sidecar.isVenvInstalled || appState.isEngineBusy {
                noticeBanner
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }

            composerBar
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(statusTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FreefallTheme.textPrimary)
            }

            Text(appState.voiceMode.orbLabel)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(FreefallTheme.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(FreefallTheme.surfaceElevated))
                .overlay(Capsule().strokeBorder(FreefallTheme.border, lineWidth: 1))

            Spacer()

            if appState.metrics.firstAudioMs > 0 {
                Text("\(Int(appState.metrics.firstAudioMs)) ms first audio")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(FreefallTheme.textTertiary)
            }

            if !appState.messages.isEmpty {
                Button {
                    appState.resetConversation()
                } label: {
                    Label("Clear", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 14)
    }

    private var emptyStage: some View {
        VStack(spacing: 22) {
            Spacer()

            AIOrbView(
                state: appState.orbState,
                displaySize: 96,
                presetBucket: .lg,
                dotSizeMultiplier: 1.0,
                audioLevel: appState.isSessionActive && !appState.isMuted ? appState.level : 0,
                settleAfterSeconds: nil
            )

            VStack(spacing: 8) {
                Text(appState.isSessionActive ? "Listening for your voice" : "Start a live conversation")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .foregroundStyle(FreefallTheme.textPrimary)

                Text(
                    appState.isUltraLowLatencyNativeAudioEnabled
                        ? "Ultra-Low-Latency Native Audio is enabled — speaking straight through LFM2.5-Audio-1.5B."
                        : "Running local uncensored Qwen3.5-9B with Parakeet STT and streaming Kokoro voice."
                )
                .font(.system(size: 13))
                .foregroundStyle(FreefallTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            }

            if !appState.isSessionActive {
                if appState.isEngineBusy {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(
                            appState.voice.sidecar.isSettingUp
                                ? appState.voice.sidecar.setupStage
                                : (appState.voice.sidecar.lastHealth?.loadingStage.isEmpty == false
                                    ? appState.voice.sidecar.lastHealth!.loadingStage
                                    : "Loading model…")
                        )
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(FreefallTheme.textSecondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .studioCard(cornerRadius: 20)
                    .padding(.top, 4)
                } else if !appState.voice.sidecar.isVenvInstalled {
                    Button {
                        Task { await appState.setupEngineAndLoadActiveMode() }
                    } label: {
                        Label("Set Up Engine", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(StudioButtonStyle(variant: .primary))
                    .padding(.top, 4)
                } else {
                    Button {
                        appState.startSession()
                    } label: {
                        Label("Start Live Voice", systemImage: "mic.fill")
                    }
                    .buttonStyle(StudioButtonStyle(variant: .primary))
                    .padding(.top, 4)
                }
            }

            Spacer()
        }
        .padding(32)
    }

    private var transcriptStream: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(appState.messages) { msg in
                        messageRow(msg)
                            .id(msg.id)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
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
        }
    }

    private func messageRow(_ msg: ChatMessage) -> some View {
        HStack {
            if msg.role == .user { Spacer(minLength: 80) }

            VStack(alignment: msg.role == .user ? .trailing : .leading, spacing: 5) {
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

                HStack(spacing: 8) {
                    if let mode = msg.mode, msg.role == .assistant {
                        Text(mode == .nativeAudio ? "LFM2.5-Audio" : "Qwen3.5 · Kokoro")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textTertiary)
                    }
                    if let latency = msg.firstAudioMs, latency > 0 {
                        Text("\(Int(latency)) ms")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textTertiary)
                    }
                }
                .padding(.horizontal, 4)
            }

            if msg.role != .user { Spacer(minLength: 80) }
        }
    }

    private var noticeBanner: some View {
        let sidecar = appState.voice.sidecar
        let isModelLoading = sidecar.lastHealth?.loading == true
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if sidecar.isSettingUp || isModelLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: sidecar.isVenvInstalled ? "info.circle" : "arrow.down.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(FreefallTheme.warning)
                }

                Text(
                    sidecar.isSettingUp
                        ? sidecar.setupStage
                        : isModelLoading
                        ? (sidecar.lastHealth?.loadingStage.isEmpty == false ? sidecar.lastHealth!.loadingStage : "Loading model…")
                        : !appState.statusMessage.isEmpty
                        ? appState.statusMessage
                        : "Set up the local voice engine once with one click."
                )
                .font(.system(size: 12))
                .foregroundStyle(FreefallTheme.textSecondary)
                .lineLimit(2)

                Spacer()

                if !sidecar.isVenvInstalled && !sidecar.isSettingUp {
                    Button(sidecar.setupError.isEmpty ? "Set Up Engine" : "Retry Setup") {
                        Task { await appState.setupEngineAndLoadActiveMode() }
                    }
                    .buttonStyle(StudioButtonStyle(variant: .primary, compact: true))
                }
            }

            if sidecar.isSettingUp {
                ProgressView(value: sidecar.setupProgress, total: 1.0)
                    .tint(Color.white)
            } else if isModelLoading {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(Color.white)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .studioCard(cornerRadius: 12)
    }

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
                        Image(systemName: appState.isSessionActive ? "stop.fill" : "mic.fill")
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
            .help(appState.isEngineBusy ? "Loading model…" : (appState.isSessionActive ? "Stop live session" : "Start live session"))

            if appState.isSessionActive {
                Button {
                    appState.toggleMute()
                } label: {
                    Image(systemName: appState.isMuted ? "mic.slash.fill" : "mic")
                        .font(.system(size: 13))
                        .foregroundStyle(appState.isMuted ? FreefallTheme.critical : FreefallTheme.textSecondary)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(FreefallTheme.surfaceElevated))
                }
                .buttonStyle(.plain)
                .help(appState.isMuted ? "Unmute mic" : "Mute mic")
            }

            TextField(appState.isEngineBusy ? "Loading model…" : "Message Freefall…", text: $draft)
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
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .studioCard(cornerRadius: 24, elevated: true)
    }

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
        switch appState.orbState {
        case .idle: "Ready"
        case .listening: "Listening"
        case .thinking: "Thinking"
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
        case .idle, .done: FreefallTheme.textTertiary
        }
    }
}
