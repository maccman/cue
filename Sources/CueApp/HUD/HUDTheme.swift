import AppKit
import AVFoundation
import CueCore
import Speech
import SwiftUI

// MARK: - Shared HUD Design Tokens

@MainActor
enum HUDTheme {
    static let panelCornerRadius: CGFloat = 16
    static let cardCornerRadius: CGFloat = 12
    static let innerCornerRadius: CGFloat = 8

    static let horizontalPadding: CGFloat = 12
    static let sectionSpacing: CGFloat = 10

    static let amber = Color(red: 0.98, green: 0.70, blue: 0.16)

    static var hairlineColor: Color { Color.white.opacity(0.08) }
    static var subtleSurface: Color { Color.white.opacity(0.055) }
    static var subtleSurfaceHover: Color { Color.white.opacity(0.075) }
    static var subtleBorder: Color { Color.white.opacity(0.09) }
    static var subtleBorderHover: Color { Color.white.opacity(0.16) }

    static var panelBorderGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.28),
                Color.white.opacity(0.10),
                Color.white.opacity(0.05)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func accentColor(for kind: TipKind) -> Color {
        switch kind {
        case .answer: return .cyan
        case .nudge: return .yellow
        case .contradiction: return .orange
        case .research: return .green
        case .preempt: return .purple
        case .dossier: return .blue
        }
    }

    static func statusColor(for state: CallSessionState, isPendingAutoEnd: Bool = false) -> Color {
        if state == .active && isPendingAutoEnd {
            return amber
        }
        switch state {
        case .idle: return .secondary.opacity(0.6)
        case .starting, .finishing: return .orange
        case .active: return .green
        }
    }
}

extension PendingAutoEnd {
    var countdownActionSubtitle: String {
        let clampedSeconds = max(0, secondsRemaining)
        if case .switchedToNewCall = reason {
            return "Switching in \(clampedSeconds)s"
        }
        return "Saving in \(clampedSeconds)s"
    }
}

// MARK: - Panel Glass Chrome

struct HUDPanelBackgroundModifier: ViewModifier {
    var cornerRadius: CGFloat = HUDTheme.panelCornerRadius
    var tintOpacity: Double = 0.36

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial)
                    Color.black.opacity(tintOpacity)
                }
            }
            .preferredColorScheme(.dark)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(HUDTheme.panelBorderGradient, lineWidth: 1)
            )
    }
}

extension View {
    func hudPanelChrome(
        cornerRadius: CGFloat = HUDTheme.panelCornerRadius,
        tintOpacity: Double = 0.36
    ) -> some View {
        modifier(HUDPanelBackgroundModifier(cornerRadius: cornerRadius, tintOpacity: tintOpacity))
    }
}

// MARK: - Shared HUD Chrome Primitives

struct HUDHairlineDivider: View {
    var body: some View {
        Rectangle()
            .fill(HUDTheme.hairlineColor)
            .frame(height: 0.75)
    }
}

struct HUDWarningStrip: View {
    let text: String
    let color: Color
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(color)

            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.95))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }

            HUDHoverIconButton(
                systemName: "xmark",
                size: 20,
                iconSize: 8.5,
                iconWeight: .bold,
                helpText: "Dismiss",
                action: onDismiss
            )
        }
        .padding(.horizontal, HUDTheme.horizontalPadding)
        .padding(.vertical, 7)
        .background(color.opacity(0.16))
    }
}

struct HUDHoverIconButton: View {
    let systemName: String
    var isActive: Bool = false
    var activeTint: Color = .accentColor
    var foregroundOverride: Color? = nil
    var size: CGFloat = 25
    var iconSize: CGFloat = 11
    var iconWeight: Font.Weight = .medium
    var helpText: String
    let action: () -> Void

    @State private var isHovering = false

    private var iconColor: Color {
        if let foregroundOverride {
            return foregroundOverride
        }
        if isActive {
            return .white
        }
        return isHovering ? .primary : .secondary
    }

    private var fillColor: Color {
        if isActive {
            return activeTint.opacity(isHovering ? 0.55 : 0.42)
        }
        return isHovering ? Color.white.opacity(0.11) : Color.clear
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle(iconColor)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(fillColor)
                )
                .overlay(
                    Circle()
                        .strokeBorder(
                            isActive ? activeTint.opacity(0.45) : (isHovering ? Color.white.opacity(0.12) : Color.clear),
                            lineWidth: 0.5
                        )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.snappy(duration: 0.15), value: isHovering)
        .animation(.snappy(duration: 0.15), value: isActive)
        .help(helpText)
    }
}

struct HUDRelativeTimestampText: View {
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: date, by: 30)) { context in
            Text(Self.relativeLabel(from: date, to: context.date))
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary.opacity(0.8))
        }
    }

    private static func relativeLabel(from date: Date, to now: Date) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 45 {
            return "now"
        }
        let minutes = elapsed / 60
        if minutes < 60 {
            return "\(max(1, minutes))m"
        }
        let hours = minutes / 60
        return "\(hours)h"
    }
}

// MARK: - Observable Live Call Detection State

@MainActor
@Observable
final class DetectedCallState {
    var activeCall: DetectedCall?
}

// MARK: - Non-Blocking System Readiness Snapshot

enum ReadinessStatus: Equatable, Sendable {
    case ready
    case pending
    case needsAttention
}

struct SystemReadinessSnapshot: Equatable, Sendable {
    let microphone: ReadinessStatus
    let speechRecognition: ReadinessStatus
    let calendar: ReadinessStatus
    let claudePath: String?
    let codexPath: String?
    let missingSpeechModelName: String?
    let claudeAuthenticated: Bool?
    let claudeLoginCommand: String

    init(
        microphone: ReadinessStatus,
        speechRecognition: ReadinessStatus,
        calendar: ReadinessStatus = .pending,
        claudePath: String?,
        codexPath: String?,
        missingSpeechModelName: String? = nil,
        claudeAuthenticated: Bool? = nil,
        claudeLoginCommand: String = "claude auth login"
    ) {
        self.microphone = microphone
        self.speechRecognition = speechRecognition
        self.calendar = calendar
        self.claudePath = claudePath
        self.codexPath = codexPath
        self.missingSpeechModelName = missingSpeechModelName
        self.claudeAuthenticated = claudeAuthenticated
        self.claudeLoginCommand = claudeLoginCommand
    }

    func withClaudeAuthenticated(_ authenticated: Bool?) -> SystemReadinessSnapshot {
        SystemReadinessSnapshot(
            microphone: microphone,
            speechRecognition: speechRecognition,
            calendar: calendar,
            claudePath: claudePath,
            codexPath: codexPath,
            missingSpeechModelName: missingSpeechModelName,
            claudeAuthenticated: authenticated,
            claudeLoginCommand: claudeLoginCommand
        )
    }

    var hasAnyCLI: Bool {
        claudePath != nil || codexPath != nil
    }

    var hasDeniedPermission: Bool {
        microphone == .needsAttention || speechRecognition == .needsAttention
    }

    var isSpeechModelMissing: Bool {
        missingSpeechModelName != nil
    }

    func activeCLIMissing(for choice: AgentBackendChoice) -> Bool {
        switch choice {
        case .claudeOnly:
            return claudePath == nil
        case .codexOnly:
            return codexPath == nil
        case .hybridClaudeCodex:
            return claudePath == nil && codexPath == nil
        }
    }

    func isClaudeAuthMissing(for choice: AgentBackendChoice) -> Bool {
        choice != .codexOnly && claudePath != nil && claudeAuthenticated == false
    }

    var privacySettingsURL: URL? {
        if microphone == .needsAttention {
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
        if speechRecognition == .needsAttention {
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")
    }

    static func evaluate(
        settings: AppSettings,
        speechModelFiles: SpeechModelFiles = .standard
    ) -> SystemReadinessSnapshot {
        let micStatus: ReadinessStatus = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .ready
        case .notDetermined: .pending
        case .denied, .restricted: .needsAttention
        @unknown default: .pending
        }

        let speechStatus: ReadinessStatus
        let missingSpeechModelName: String?
        if settings.speechModelID == SpeechModel.appleID {
            speechStatus = switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: .ready
            case .notDetermined: .pending
            case .denied, .restricted: .needsAttention
            @unknown default: .pending
            }
            missingSpeechModelName = nil
        } else if let model = SpeechModel.catalog.first(where: { $0.id == settings.speechModelID }) {
            speechStatus = .ready
            missingSpeechModelName = speechModelFiles.contains(model) ? nil : model.name
        } else {
            speechStatus = .ready
            missingSpeechModelName = settings.speechModelID
        }

        let calendarStatus: ReadinessStatus
        if settings.useAppleCalendar {
            calendarStatus = switch CalendarEventProvider.authorizationStatus() {
            case .authorized: .ready
            case .notDetermined: .pending
            case .denied: .needsAttention
            }
        } else {
            calendarStatus = .pending
        }

        let claude = CLIEnvironment.resolveExecutable(named: "claude", overridePath: settings.claudeCLIPath)
        let codex = CLIEnvironment.resolveExecutable(named: "codex", overridePath: settings.codexCLIPath)
        let claudeLoginCommand = ClaudeCLIBackend.loginCommand(
            resolvedExecutable: claude ?? "claude",
            cliPathOverride: settings.claudeCLIPath
        )

        return SystemReadinessSnapshot(
            microphone: micStatus,
            speechRecognition: speechStatus,
            calendar: calendarStatus,
            claudePath: claude,
            codexPath: codex,
            missingSpeechModelName: missingSpeechModelName,
            claudeLoginCommand: claudeLoginCommand
        )
    }

    @MainActor
    static func openPrivacySettings(for snapshot: SystemReadinessSnapshot) {
        if let url = snapshot.privacySettingsURL {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    static func openCalendarPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }
}
