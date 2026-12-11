import AppKit
import CueCore
import SwiftUI

struct HUDIdleView: View {
    let state: CallSessionState
    let detectedCall: DetectedCall?
    let readiness: SystemReadinessSnapshot
    let backendChoice: AgentBackendChoice
    let onStartDetectedCall: (DetectedCall) -> Void
    let onDismissDetectedCall: () -> Void
    let onOpenSettings: () -> Void

    private var cliMissing: Bool {
        readiness.activeCLIMissing(for: backendChoice)
    }

    private var claudeAuthMissing: Bool {
        readiness.isClaudeAuthMissing(for: backendChoice)
    }

    private var hasReadinessWarning: Bool {
        state == .idle && (readiness.hasDeniedPermission || cliMissing || claudeAuthMissing || readiness.isSpeechModelMissing)
    }

    var body: some View {
        VStack(spacing: 12) {
            if state == .idle, let call = detectedCall {
                detectedCallPrompt(call)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }

            if hasReadinessWarning {
                readinessWarningCard
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }

            VStack(spacing: 11) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    (state == .active ? Color.green : Color.white).opacity(0.12),
                                    Color.white.opacity(0.03)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: 44, height: 44)
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    (state == .active ? Color.green : Color.white).opacity(0.18),
                                    lineWidth: 0.75
                                )
                        )

                    Image(systemName: state == .active ? "waveform" : "sparkles")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(state == .active ? .green : .secondary)
                }

                VStack(spacing: 4) {
                    Text(state == .active ? "Listening quietly" : "Ready for your call")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)

                    Text(
                        state == .active
                            ? "High-signal answers and research will appear here."
                            : "Click Listen to start, or ask anything below."
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, (detectedCall != nil || hasReadinessWarning) ? 26 : 52)
        }
    }

    private func detectedCallPrompt(_ call: DetectedCall) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.green.opacity(0.16))
                    .frame(width: 28, height: 28)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.green.opacity(0.32), lineWidth: 0.75)
                    )
                Image(systemName: call.cameraActive ? "video.fill" : "waveform")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.green)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("\(call.appName) call detected")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("Start live call assist?")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button {
                onStartDetectedCall(call)
            } label: {
                Text("Listen")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(Color.accentColor))
            }
            .buttonStyle(.plain)

            HUDHoverIconButton(
                systemName: "xmark",
                size: 20,
                iconSize: 8.5,
                iconWeight: .bold,
                helpText: "Dismiss",
                action: onDismissDetectedCall
            )
        }
        .padding(10)
        .background(Color.green.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: HUDTheme.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: HUDTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.green.opacity(0.26), lineWidth: 0.75)
        )
    }

    private var readinessWarningCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                Text("SETUP NEEDED")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(.orange)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 3) {
                if readiness.microphone == .needsAttention {
                    readinessLine("Microphone access is denied in Privacy & Security.")
                }
                if readiness.speechRecognition == .needsAttention {
                    readinessLine("Speech Recognition access is denied in Privacy & Security.")
                }
                if let missingModel = readiness.missingSpeechModelName {
                    readinessLine("\(missingModel) transcription model isn't downloaded. Download it in Settings → Transcription.")
                }
                if cliMissing {
                    readinessLine(missingCLIMessage)
                }
                if claudeAuthMissing {
                    readinessLine("Claude CLI is signed out. Run `\(readiness.claudeLoginCommand)` in Terminal.")
                }
            }

            HStack(spacing: 8) {
                if readiness.hasDeniedPermission {
                    Button("Open Privacy Settings") {
                        SystemReadinessSnapshot.openPrivacySettings(for: readiness)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if claudeAuthMissing {
                    Button("Copy Login Command") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(readiness.claudeLoginCommand, forType: .string)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if cliMissing || readiness.isSpeechModelMissing {
                    Button("Open Settings") {
                        onOpenSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: HUDTheme.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: HUDTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.26), lineWidth: 0.75)
        )
    }

    private func readinessLine(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Text("•")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var missingCLIMessage: String {
        switch backendChoice {
        case .claudeOnly:
            return "Claude CLI not found on PATH. Install it or set a custom path in Settings."
        case .codexOnly:
            return "Codex CLI not found on PATH. Install it or set a custom path in Settings."
        case .hybridClaudeCodex:
            return "Neither Claude CLI nor Codex CLI was found on PATH."
        }
    }
}
