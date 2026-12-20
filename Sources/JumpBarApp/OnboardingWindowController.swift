import AppKit
@preconcurrency import ApplicationServices
import JumpBarCore
import SwiftUI

/// Observable permissions & companion status model backing the Onboarding window.
@MainActor
final class OnboardingModel: ObservableObject {
    @Published var accessibilityGranted: Bool = false
    @Published var finderStatus: FinderAutomationStatus = .notDetermined
    @Published var tinycastStatus: TinycastIndexStatus = .notFound(expectedPath: JumpBarConfig.defaultTinycastIndexPath)

    private let tinycastStore: TinycastIndexStore
    private var pollTimer: Timer?

    init(tinycastStore: TinycastIndexStore) {
        self.tinycastStore = tinycastStore
        refresh()
    }

    func startPolling() {
        stopPolling()
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func refresh() {
        accessibilityGranted = AXIsProcessTrusted()
        // Show instant cached Tinycast snapshot first, then refresh Finder Automation & Tinycast off @MainActor.
        tinycastStatus = tinycastStore.snapshot().status
        let store = tinycastStore
        Task { [weak self] in
            let finderPerm = await FinderBridge.checkAutomationPermissionAsync(askUserIfNeeded: false)
            self?.finderStatus = finderPerm
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let latest = store.refreshIfNeeded(force: false)
            Task { @MainActor [weak self] in
                self?.tinycastStatus = latest
            }
        }
    }

    func requestAccessibility() {
        // Trigger macOS prompt and open System Settings directly to Accessibility.
        let options: NSDictionary = ["AXTrustedCheckOptionPrompt": true]
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func handleFinderAutomationAction() {
        if finderStatus == .finderNotRunning {
            FinderBridge.launchFinderIfNeeded()
            return
        }
        if finderStatus == .denied {
            FinderBridge.openAutomationSettings()
            return
        }
        Task { [weak self] in
            let status = await FinderBridge.checkAutomationPermissionAsync(askUserIfNeeded: true)
            self?.finderStatus = status
            if status == .denied {
                FinderBridge.openAutomationSettings()
            }
        }
    }

    func openTinycastWebsite() {
        if let url = URL(string: "https://tinycast.dev") {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Header
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 48, height: 48)
                    Image(systemName: "arrow.uturn.right.circle.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Welcome to JumpBar")
                        .font(.system(size: 19, weight: .semibold))
                    Text("Quick Switch for macOS Open & Save dialogs — built as a Tinycast companion.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            VStack(spacing: 12) {
                PermissionRow(
                    icon: "accessibility",
                    title: "Accessibility",
                    badgeText: model.accessibilityGranted ? "Ready" : "Required",
                    badgeTone: model.accessibilityGranted ? .green : .orange,
                    description: "Lets JumpBar dock beneath Open and Save dialogs and jump to files or folders without touching your clipboard.",
                    actionTitle: model.accessibilityGranted ? nil : "Open System Settings",
                    action: model.requestAccessibility
                )

                PermissionRow(
                    icon: "macwindow",
                    title: "Finder Automation",
                    badgeText: finderBadgeText,
                    badgeTone: finderBadgeTone,
                    description: "Reads open Finder windows for one-click Quick Switch chips and background Finder clicks.",
                    actionTitle: finderActionTitle,
                    action: model.handleFinderAutomationAction
                )

                PermissionRow(
                    icon: "externaldrive.badge.checkmark",
                    title: "Tinycast File & Folder Index",
                    badgeText: model.tinycastStatus.isConnected ? "Connected" : "Companion",
                    badgeTone: model.tinycastStatus.isConnected ? .green : .secondary,
                    description: tinycastDescription,
                    actionTitle: model.tinycastStatus.isConnected ? nil : "Get Tinycast",
                    action: model.openTinycastWebsite
                )
            }

            Spacer(minLength: 4)

            HStack {
                Text("Permissions refresh automatically.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Continue") {
                    onDone()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 500, height: 420)
    }

    private var finderBadgeText: String {
        switch model.finderStatus {
        case .granted: return "Ready"
        case .notDetermined: return "Needs Approval"
        case .denied: return "Denied"
        case .finderNotRunning: return "Finder Not Running"
        }
    }

    private var finderBadgeTone: Color {
        switch model.finderStatus {
        case .granted: return .green
        case .notDetermined, .denied: return .orange
        case .finderNotRunning: return .secondary
        }
    }

    private var finderActionTitle: String? {
        switch model.finderStatus {
        case .granted: return nil
        case .notDetermined: return "Grant Access"
        case .denied: return "Open Settings"
        case .finderNotRunning: return "Launch Finder"
        }
    }

    private var tinycastDescription: String {
        switch model.tinycastStatus {
        case .connected(let dirs, let files, _, _):
            return "Reusing Tinycast's local index (\(dirs.formatted()) folders, \(files.formatted()) files) with zero duplicate background indexing."
        case .notFound:
            return "JumpBar pairs with Tinycast (tinycast.dev) to reuse its local FileIndex/index.bin with zero duplicate background indexing."
        case .disabled:
            return "Tinycast file & folder search is currently turned off in Preferences → Sources."
        case .incompatible(let reason, _):
            return "Found Tinycast index file, but could not read it (\(reason))."
        }
    }
}

private struct PermissionRow: View {
    let icon: String
    let title: String
    let badgeText: String
    let badgeTone: Color
    let description: String
    let actionTitle: String?
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(badgeText)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(badgeTone)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(badgeTone.opacity(0.12), in: Capsule())
                }
                Text(description)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if let actionTitle {
                Button(actionTitle, action: action)
                    .controlSize(.small)
                    .padding(.top, 2)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.35), lineWidth: 0.75)
        )
    }
}

/// Manages the single Onboarding / Permissions setup window.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private let configStore: ConfigStore
    private let model: OnboardingModel
    private var window: NSWindow?

    init(configStore: ConfigStore, tinycastStore: TinycastIndexStore) {
        self.configStore = configStore
        self.model = OnboardingModel(tinycastStore: tinycastStore)
        super.init()
    }

    func show() {
        if let existing = window {
            model.startPolling()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = OnboardingView(model: model) { [weak self] in
            self?.configStore.update { $0.hasCompletedOnboarding = true }
            self?.close()
        }

        let hosting = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: hosting)
        win.title = "JumpBar Setup"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.center()
        win.delegate = self
        self.window = win

        model.startPolling()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        model.stopPolling()
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        model.stopPolling()
    }
}
