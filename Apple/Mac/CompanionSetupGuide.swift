import ServiceManagement
import SwiftUI

enum CompanionSetupStep: Int {
    case screenWords = 1, autoSwitch, typing, complete

    var title: String {
        switch self {
        case .screenWords: L10n.screenWordSuggestions
        case .autoSwitch: L10n.autoSwitchEnZh
        case .typing: L10n.setupTyping
        case .complete: L10n.setupGuide
        }
    }
}

struct CompanionSetupGuide: View {
    @Binding var step: CompanionSetupStep
    @ObservedObject private var models = CapyModelsService.shared
    @ObservedObject private var screenWords = ScreenWordSuggestions.shared
    @ObservedObject private var autoSwitch = RimeAutoSwitch.shared

    @State private var context: Bool
    @State private var recovery: Bool

    init(step: Binding<CompanionSetupStep>) {
        _step = step
        let choices = CapyModelsService.shared.setupChoices
        _context = State(initialValue: choices.context)
        _recovery = State(initialValue: choices.recovery)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.pageOf(step.rawValue, CompanionSetupStep.typing.rawValue))
                    .font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 4) {
                    ForEach(1...3, id: \.self) { index in
                        Capsule().fill(index <= step.rawValue ? Color.accentColor : Color.secondary.opacity(0.2))
                            .frame(width: 20, height: 4)
                    }
                }
                .accessibilityHidden(true)
            }
            Text(step.title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)

            switch step {
            case .screenWords, .autoSwitch:
                Text(step == .screenWords ? L10n.setupScreenWordsDetail : L10n.setupAutoSwitchDetail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                PermissionDiagram(screenRecording: step == .screenWords)
                    .onTapGesture { if !permissionReady { requestAccess() } }
                    .accessibilityHidden(true)
            case .typing:
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(L10n.contextReranking, isOn: $context)
                    Toggle(L10n.typoRecovery, isOn: $recovery)
                    Divider()
                    OpenAtLoginToggle()
                }
                .toggleStyle(.switch)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            case .complete:
                EmptyView()
            }

            Divider()
            HStack(spacing: 12) {
                if step != .screenWords {
                    Button(L10n.setupBack) { step = step == .typing ? .autoSwitch : .screenWords }
                }
                Spacer()
                if step == .typing {
                    Button(L10n.setupFinish) {
                        if models.updateFlags(context: context, recovery: recovery) { step = .complete }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else if permissionReady {
                    Label(L10n.setupAccessGranted, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                    Button(L10n.onboardingContinue, action: advance)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(L10n.setupNotNow, action: advance)
                    Button(permissionButtonTitle, action: requestAccess)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
        }
        .padding(28)
        .frame(width: 570)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle(L10n.setupGuide)
        .environment(\.locale, InterfaceLanguage.currentLocale)
        .alert(L10n.cannotCompleteThisChange, isPresented: Binding(
            get: { setupError != nil }, set: { if !$0 { clearError() } }
        )) {
            if step == .typing {
                Button(L10n.setupOpenSettings) { models.error = nil; step = .complete }
            }
            Button(L10n.ok, role: .cancel) {}
        } message: {
            Text(setupError ?? "")
        }
    }

    private var permissionReady: Bool {
        step == .screenWords ? screenWords.isEnabled && !screenWords.needsPermission
                             : autoSwitch.isEnabled && !autoSwitch.needsAccessibilityPermission
    }

    private var permissionButtonTitle: String {
        if step == .screenWords {
            return screenWords.needsPermission ? L10n.setupAllowScreenInSettings : L10n.setupAllowScreen
        }
        return autoSwitch.needsAccessibilityPermission ? L10n.setupAllowAccessibilityInSettings : L10n.setupAllowAccessibility
    }

    private func requestAccess() {
        if step == .screenWords {
            if screenWords.needsPermission { screenWords.openScreenRecordingSettings() }
            else { screenWords.setEnabled(true) }
        } else {
            if autoSwitch.needsAccessibilityPermission { autoSwitch.openAccessibilitySettings() }
            else { autoSwitch.setEnabled(true) }
        }
    }

    private func advance() { step = step == .screenWords ? .autoSwitch : .typing }

    private var setupError: String? {
        switch step {
        case .screenWords: screenWords.error
        case .autoSwitch: autoSwitch.error
        case .typing: models.error
        case .complete: nil
        }
    }

    private func clearError() {
        switch step {
        case .screenWords: screenWords.error = nil
        case .autoSwitch: autoSwitch.error = nil
        case .typing: models.error = nil
        case .complete: break
        }
    }
}

private struct PermissionDiagram: View {
    let screenRecording: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tint = screenRecording ? Color.teal : Color.indigo
        VStack(alignment: .leading, spacing: 11) {
            Label(L10n.setupSystemSettings, systemImage: "gearshape.fill")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Image(systemName: screenRecording ? "record.circle" : "accessibility")
                    .font(.title3.weight(.medium)).foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8))
                Text(screenRecording ? L10n.setupScreenPermission : L10n.setupAccessibilityPermission)
                    .font(.headline)
            }
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 25, height: 25)
                Text(verbatim: MacAppDelegate.appName)
                Spacer()
                ZStack(alignment: .trailing) {
                    Capsule().fill(Color.accentColor).frame(width: 34, height: 20)
                    Circle().fill(.white).frame(width: 16, height: 16).padding(.trailing, 2)
                }
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "cursorarrow")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.primary)
                        .shadow(color: Color(nsColor: .windowBackgroundColor), radius: 1)
                        .offset(x: 7, y: 9)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
        }
        .padding(14)
        .frame(maxWidth: 350)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12)) }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.10), radius: 6, y: 3)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .background(tint.opacity(colorScheme == .dark ? 0.15 : 0.09), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct OpenAtLoginToggle: View {
    @State private var status = SMAppService.mainApp.status
    @State private var errorMessage: String?

    var body: some View {
        Toggle(L10n.openAtLogin, isOn: Binding(
            get: { status == .enabled || status == .requiresApproval },
            set: { enabled in
                let service = SMAppService.mainApp
                do {
                    if enabled {
                        if service.status != .requiresApproval { try service.register() }
                        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
                    } else {
                        try service.unregister()
                    }
                } catch { errorMessage = error.localizedDescription }
                status = service.status
            }
        ))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
        .alert(L10n.cannotCompleteThisChange, isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {} message: { Text(errorMessage ?? "") }
        if status == .requiresApproval {
            Button(L10n.setupLoginItemsSettings) { SMAppService.openSystemSettingsLoginItems() }
        }
    }
}

struct ScreenWordsControl: View {
    @ObservedObject private var screenWords = ScreenWordSuggestions.shared

    var body: some View {
        Toggle(L10n.screenWordSuggestions, isOn: Binding(
            get: { screenWords.isEnabled },
            set: { screenWords.setEnabled($0) }
        ))
        .alert(L10n.cannotCompleteThisChange, isPresented: Binding(
            get: { screenWords.error != nil }, set: { if !$0 { screenWords.error = nil } }
        )) {} message: { Text(screenWords.error ?? "") }
        if screenWords.needsPermission {
            Button(L10n.screenRecordingSettings) { screenWords.openScreenRecordingSettings() }
        }
    }
}

struct AutoSwitchControl: View {
    @ObservedObject private var autoSwitch = RimeAutoSwitch.shared

    var body: some View {
        Toggle(L10n.autoSwitchEnZh, isOn: Binding(
            get: { autoSwitch.isEnabled },
            set: { autoSwitch.setEnabled($0) }
        ))
        .alert(L10n.cannotCompleteThisChange, isPresented: Binding(
            get: { autoSwitch.error != nil }, set: { if !$0 { autoSwitch.error = nil } }
        )) {} message: { Text(autoSwitch.error ?? "") }
        if autoSwitch.isEnabled && autoSwitch.needsAccessibilityPermission {
            Button(L10n.accessibilitySettings) { autoSwitch.openAccessibilitySettings() }
        }
    }
}
