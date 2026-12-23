import MaitilsBridge
import SwiftUI

/// Vorssaint-inspired overview grid allowing users to toggle and configure built-in modules.
struct FeatureHubView: View {
    @ObservedObject var muactln: MuactlnController
    @ObservedObject var superKey: SuperKeyController
    @ObservedObject var router: SettingsRouter

    private let columns = [
        GridItem(.adaptive(minimum: 290, maximum: 420), spacing: 16),
    ]

    private var enabledCount: Int {
        muactln.descriptors.filter { isEnabled(for: $0.id) }.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                    ForEach(muactln.descriptors) { descriptor in
                        FeatureModuleCard(
                            descriptor: descriptor,
                            isEnabled: isEnabled(for: descriptor.id),
                            statusText: statusText(for: descriptor.id),
                            onToggle: { enabled in
                                setEnabled(enabled, for: descriptor.id)
                            },
                            onConfigure: {
                                router.navigate(to: .module(descriptor.id))
                            }
                        )
                    }
                }
            }
            .padding(24)
        }
        .navigationTitle("Feature Hub")
    }

    /// Displays the Feature Hub title, subtitle, and enabled module count badge.
    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Feature Hub")
                    .font(.title2.weight(.semibold))
                Text("Toggle built-in utilities on or off. Disabled modules stop all background work immediately.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(enabledCount) of \(muactln.descriptors.count) Enabled")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.secondary.opacity(0.12))
                .clipShape(Capsule())
        }
    }

    /// Returns whether the module identified by `id` is currently enabled.
    private func isEnabled(for id: String) -> Bool {
        switch id {
        case "muactln": return muactln.isEnabled
        case "superkey": return superKey.isEnabled
        default: return false
        }
    }

    /// Returns the runtime status badge text for the module identified by `id`.
    private func statusText(for id: String) -> String {
        switch id {
        case "muactln": return muactln.statusBadgeText
        case "superkey": return superKey.statusBadgeText
        default: return "Disabled"
        }
    }

    /// Updates the enabled state of the module identified by `id`.
    private func setEnabled(_ enabled: Bool, for id: String) {
        switch id {
        case "muactln": muactln.isEnabled = enabled
        case "superkey": superKey.isEnabled = enabled
        default: break
        }
    }
}

/// Card representing one utility module inside the Feature Hub.
private struct FeatureModuleCard: View {
    let descriptor: ModuleDescriptorDTO
    let isEnabled: Bool
    let statusText: String
    let onToggle: @MainActor (Bool) -> Void
    let onConfigure: @MainActor () -> Void

    private var badgeColor: Color {
        if !isEnabled {
            return .secondary
        }
        return statusText == "Running" ? .green : .orange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: descriptor.systemImage)
                    .font(.title3)
                    .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary)
                    .frame(width: 36, height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isEnabled ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.12))
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(descriptor.name)
                        .font(.headline)
                    Text(descriptor.category)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle(
                    "Enable \(descriptor.name)",
                    isOn: Binding(
                        get: { isEnabled },
                        set: { enabled in onToggle(enabled) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
            }

            Text(descriptor.summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: 7, height: 7)
                    Text(statusText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(badgeColor)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(badgeColor.opacity(0.12))
                .clipShape(Capsule())

                Spacer()

                Button("Configure") {
                    onConfigure()
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
