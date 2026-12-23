import MaitilsBridge
import SwiftUI

/// Grouped configuration view for the `Muactln` (*Music activate link*) module.
struct MuactlnView: View {
    @ObservedObject var controller: MuactlnController
    @State private var newAppInput = ""
    @State private var newWebsiteInput = ""

    private static let delayFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimum = 0
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    var body: some View {
        Form {
            statusSection
            linksAndDelaysSection
            appWhitelistSection
            websiteWhitelistSection
            configFileSection
            actionsSection
        }
        .formStyle(.grouped)
        .navigationTitle("Muactln")
        .onAppear {
            controller.refreshStatus()
        }
    }

    /// Module enable switch and live runtime telemetry section.
    private var statusSection: some View {
        Section("Status & Power") {
            Toggle("Enable Muactln", isOn: $controller.isEnabled)

            LabeledContent("Media State") {
                Text("\(controller.isPlayingNow ? "Playing" : "Paused") • \(controller.currentSourceLabel)")
                    .foregroundStyle(.secondary)
            }

            LabeledContent("Adapter Stream") {
                statusPill(
                    text: controller.isStreamRunning ? "Active" : "Stopped",
                    color: controller.isStreamRunning ? .green : (controller.isEnabled ? .orange : .secondary)
                )
            }

            LabeledContent("WallpaperMachine.app") {
                statusPill(
                    text: controller.isWallpaperMachineRunning ? "Running" : "Stopped",
                    color: controller.isWallpaperMachineRunning ? .green : .secondary
                )
            }

            LabeledContent("Last Event") {
                Text(controller.lastActionNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }

            HStack {
                Spacer()
                Button("Refresh Status") {
                    controller.refreshStatus()
                }
                .controlSize(.small)
            }
        }
    }

    /// Generic trigger link inputs, test buttons, and delay settings.
    private var linksAndDelaysSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Play Link", text: $controller.playURL, prompt: Text("e.g. wallpapermachine://apply?id=... or https://..."))
                    .font(.system(.body, design: .monospaced))
                    .onSubmit {
                        controller.commitPendingEditsImmediately()
                    }
                Button("Test") {
                    controller.applyNow(play: true)
                }
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                TextField("Pause Link", text: $controller.pauseURL, prompt: Text("e.g. shortcuts://run-shortcut?name=... or 123456"))
                    .font(.system(.body, design: .monospaced))
                    .onSubmit {
                        controller.commitPendingEditsImmediately()
                    }
                Button("Test") {
                    controller.applyNow(play: false)
                }
                .controlSize(.small)
            }

            LabeledContent("Play Delay (sec)") {
                TextField("3", value: $controller.playDelay, formatter: Self.delayFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                    .onSubmit {
                        controller.commitPendingEditsImmediately()
                    }
            }

            LabeledContent("Pause Delay (sec)") {
                TextField("3", value: $controller.pauseDelay, formatter: Self.delayFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                    .onSubmit {
                        controller.commitPendingEditsImmediately()
                    }
            }
        } header: {
            Text("Trigger Links & Delays")
        } footer: {
            Text("Accepts any URL scheme (or a bare WallpaperMachine ID). Links using wallpapermachine:// only fire when WallpaperMachine.app is already running.")
        }
    }

    /// App bundle ID / localized name whitelist controls and chips.
    private var appWhitelistSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Add app", text: $newAppInput, prompt: Text("e.g. com.spotify.client"))
                    .font(.system(.body, design: .monospaced))
                    .labelsHidden()
                    .onSubmit(submitAppEntry)
                Button("Add", action: submitAppEntry)
                    .controlSize(.small)
                    .disabled(newAppInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Pick App…") {
                    controller.pickAppForWhitelist()
                }
                .controlSize(.small)
            }

            tagChipList(items: controller.appWhitelist) { item in
                controller.removeApp(item)
            }
        } header: {
            Text("Whitelisted Apps")
        } footer: {
            Text("Matches either bundle identifiers or localized application names.")
        }
    }

    /// Browser website whitelist controls and chips.
    private var websiteWhitelistSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Add website", text: $newWebsiteInput, prompt: Text("e.g. youtube.com"))
                    .font(.system(.body, design: .monospaced))
                    .labelsHidden()
                    .onSubmit(submitWebsiteEntry)
                Button("Add", action: submitWebsiteEntry)
                    .controlSize(.small)
                    .disabled(newWebsiteInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            tagChipList(items: controller.websiteWhitelist) { item in
                controller.removeWebsite(item)
            }
        } header: {
            Text("Whitelisted Websites")
        } footer: {
            Text("Supported browsers: Safari, Safari Technology Preview, Chrome, Chrome Canary, Arc, Brave, Edge, Vivaldi, and Opera.")
        }
    }

    /// Per-module TOML config path and quick-open actions with live auto-reload note.
    private var configFileSection: some View {
        Section {
            Text(controller.muactlnConfigPath)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if let error = controller.lastConfigError,
               error.contains("muactln.toml") {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Open muactln.toml") {
                    controller.openMuactlnConfigFile()
                }
                Button("Reveal in Finder") {
                    controller.revealMuactlnConfigInFinder()
                }
            }
            .controlSize(.small)
        } header: {
            Text("Configuration File")
        } footer: {
            Text("Changes saved to this file take effect immediately.")
        }
    }

    /// Utility reset controls for restoring module defaults.
    private var actionsSection: some View {
        Section {
            HStack {
                Text("Restore default links, delays, whitelists, and adapter paths for Muactln.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset to Defaults") {
                    controller.resetDefaults()
                }
                .controlSize(.small)
            }
        }
    }

    /// Adds the typed app identifier and clears the input field.
    private func submitAppEntry() {
        controller.addApp(newAppInput)
        newAppInput = ""
    }

    /// Adds the typed website domain and clears the input field.
    private func submitWebsiteEntry() {
        controller.addWebsite(newWebsiteInput)
        newWebsiteInput = ""
    }

    /// Renders a compact capsule badge for live status values.
    private func statusPill(text: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12))
        .clipShape(Capsule())
    }

    /// Renders removable tag chips in a wrapping layout, or an empty placeholder.
    @ViewBuilder
    private func tagChipList(items: [String], onRemove: @escaping (String) -> Void) -> some View {
        if items.isEmpty {
            Text("None configured")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            WrappingTagLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(items, id: \.self) { item in
                    HStack(spacing: 5) {
                        Text(item)
                            .font(.system(.caption, design: .monospaced))
                        Button {
                            onRemove(item)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(item)")
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.14))
                    .clipShape(Capsule())
                }
            }
            .padding(.vertical, 2)
        }
    }
}

/// Simple left-aligned wrapping layout for whitelist tag chips.
private struct WrappingTagLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    /// Computes total height needed to wrap all subviews within `proposal.width`.
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            totalWidth = max(totalWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: totalWidth, height: currentY + rowHeight)
    }

    /// Places each subview row-by-row from top-left to bottom-right.
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
