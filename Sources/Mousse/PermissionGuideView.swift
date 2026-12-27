import AppKit
import Combine
import SwiftUI

/// The permission page: one row per required grant, live status, and a single primary button that
/// always does the next right thing. Presented on first launch and reachable later from the menu.
@MainActor
final class PermissionGuideModel: ObservableObject {
    @Published private(set) var flow: PermissionGuideFlow
    @Published private(set) var isChecking = false
    let guidanceStyle: PermissionGuidanceStyle

    private let access: () -> PermissionAccess
    /// Where "open Settings" sends the user. Injected so tests can assert the call without
    /// launching System Settings, and so a future non-GUI context can redirect it.
    private let openSettingsPane: (MoussePermissionKind) -> Void
    private let refreshInterval: Duration
    private var pollTask: Task<Void, Never>?

    /// While System Settings is in front the page only watches: a grant that lands there updates
    /// its row, but the user's own return + Continue owns the handoff.
    private(set) var isWaitingForSystemSettings = false

    init(access: @escaping () -> PermissionAccess = { .current },
         openSettings: ((MoussePermissionKind) -> Void)? = nil,
         refreshInterval: Duration = .seconds(1),
         guidanceStyle: PermissionGuidanceStyle = .current) {
        self.access = access
        self.guidanceStyle = guidanceStyle
        self.openSettingsPane = openSettings ?? { kind in
            kind.request()
            kind.openSettings()
        }
        self.refreshInterval = refreshInterval
        flow = PermissionGuideFlow(access: access())
    }

    var permissions: [MoussePermissionKind] { MoussePermissionKind.requiredOrder }

    func isGranted(_ kind: MoussePermissionKind) -> Bool { flow.access.grants(kind) }
    var allGranted: Bool { flow.isComplete }

    /// Re-read TCC and publish. Cheap enough to run on every activation and once a second.
    func refresh() {
        flow.refresh(access())
    }

    /// Start the 1 Hz watch used while the page is visible.
    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self, refreshInterval] in
            while !Task.isCancelled {
                self?.refresh()
                do { try await Task.sleep(for: refreshInterval) } catch { return }
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Records the intent to visit System Settings for one grant and opens the pane.
    func openSettings(for kind: MoussePermissionKind) {
        flow.openedSettings(for: kind)
        isWaitingForSystemSettings = true
        openSettingsPane(kind)
    }

    /// Called when Mousse becomes active again: one fresh read, then keep watching.
    func applicationDidBecomeActive() {
        isWaitingForSystemSettings = false
        refresh()
    }

    /// The single primary action: open the next missing pane, or report readiness.
    func primaryAction() -> PermissionGuideFlow.Action { flow.primaryAction }
}

struct PermissionGuideView: View {
    @ObservedObject var model: PermissionGuideModel
    var onContinue: () -> Void
    var onOpenSettings: (MoussePermissionKind) -> Void
    var onClose: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().interpolation(.high)
                    .frame(width: 30, height: 30)
                Text("Mousse").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Localized.text("common.close"))
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(Localized.text("permissionGuide.title"))
                    .font(.system(size: 24, weight: .semibold))
                Text(Localized.text("permissionGuide.subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 12)

            VStack(spacing: 0) {
                ForEach(Array(model.permissions.enumerated()), id: \.element) { index, kind in
                    if index > 0 {
                        Rectangle()
                            .fill(Color.primary.opacity(0.08))
                            .frame(height: 1)
                            .padding(.horizontal, 16)
                    }
                    permissionRow(kind)
                }
            }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08)))
            .padding(.top, 16)

            HStack(spacing: 14) {
                Label(Localized.text("permissionGuide.autoCheck"), systemImage: "checkmark.circle")
                Label(
                    Localized.text(model.guidanceStyle.usesPlusButtonFlow
                                   ? "permissionGuide.plusHint" : "permissionGuide.dragHint"),
                    systemImage: model.guidanceStyle.usesPlusButtonFlow
                        ? "plus.circle" : "hand.draw")
                    .lineLimit(2)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.top, 12)

            if model.guidanceStyle.usesPlusButtonFlow {
                HStack(spacing: 8) {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    } label: {
                        Label(Localized.text("permissionGuide.revealInFinder"),
                              systemImage: "folder")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    PermissionCopyPathButton(url: Bundle.main.bundleURL)
                    Spacer(minLength: 0)
                }
                .padding(.top, 8)
            }

            Spacer(minLength: 10)

            switch model.primaryAction() {
            case .finish:
                Button(action: onContinue) {
                    Text(Localized.text("permissionGuide.enter"))
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).frame(height: 32)
                }
                .buttonStyle(PermissionPrimaryButtonStyle())
            case .openSettings(let kind):
                Button { onOpenSettings(kind) } label: {
                    Text(Localized.format(
                        "permissionGuide.openSettingsFor",
                        Localized.text(kind.settingsListKey(for: model.guidanceStyle))))
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).frame(height: 32)
                }
                .buttonStyle(PermissionPrimaryButtonStyle())
            }
        }
        .padding(.horizontal, 30)
        .padding(.top, 22)
        .padding(.bottom, 20)
        .frame(width: 560, height: 420)
    }

    private func permissionRow(_ kind: MoussePermissionKind) -> some View {
        let granted = model.isGranted(kind)
        let titleKey = kind.settingsListKey(for: model.guidanceStyle)
        return HStack(spacing: 14) {
            Image(systemName: kind.systemImage)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 38, height: 38)
                .background(Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(Localized.text(titleKey))
                    .font(.system(size: 13, weight: .semibold))
                Text(Localized.text(kind.purposeKey))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 10)
            if granted {
                Label(Localized.text("general.granted"), systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.green)
                    .frame(width: 96, height: 30)
            } else {
                Button {
                    onOpenSettings(kind)
                } label: {
                    Text(Localized.text("permissionGuide.openSettings"))
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 96, height: 30)
                }
                .controlSize(.regular)
                .accessibilityLabel(Localized.format("permissionGuide.openSettingsFor",
                                                     Localized.text(titleKey)))
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 66)
        .animation(.easeOut(duration: 0.18), value: granted)
    }
}

private struct PermissionCopyPathButton: View {
    let url: URL
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
            Label(Localized.text(copied ? "permissionGuide.pathCopied" : "permissionGuide.copyPath"),
                  systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11))
        }
        .controlSize(.small)
    }
}

/// Explicit fill instead of `.borderedProminent`: the stock style resolves its tint from the
/// hosting context, which leaves the button flat gray in offscreen previews and in some window
/// configurations. A direct accent fill reads as the primary action everywhere.
private struct PermissionPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return configuration.label
            .foregroundStyle(.white)
            .background(Color.accentColor.opacity(isEnabled ? 1 : 0.4), in: shape)
            .overlay { shape.fill(Color.black.opacity(configuration.isPressed ? 0.12 : 0)) }
            .contentShape(shape)
    }
}
