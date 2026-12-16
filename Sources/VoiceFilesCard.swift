import SwiftUI
import AppKit

/// Settings > Setup: where the voice files stand, where they came from, install and remove.
struct VoiceFilesCard: View {
    let ink: Ink
    @ObservedObject var installer: VoiceInstaller = .shared
    @State private var confirming = false

    private var detail: String {
        if installer.checking { return "Checking voice files…" }
        switch installer.phase {
        case .installed: return "Kokoro Heart · \(installer.sizeLabel) on this Mac · \(VoiceFiles.license), revision \(VoiceFiles.shortRevision)"
        case .installing: return installer.progressLabel
        case .missing: return "Not installed · \(installer.sizeLabel) download"
        case .failed(let message): return message
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").frame(width: 21).foregroundStyle(ink.detail).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Voice files")
                    Text(detail).font(.system(size: 13))
                        .foregroundStyle(installer.failure == nil ? ink.detail : ink.warning)
                        .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                control
            }.frame(minHeight: 60)
            if !installer.installed && !installer.working && !installer.checking {
                Button("Use voice files you already have…") { installer.chooseFolder(for: NSApp.keyWindow) }
                    .buttonStyle(.plain).foregroundStyle(ink.accent).font(.system(size: 13, weight: .medium))
                    .padding(.leading, 31).padding(.bottom, 12)
            }
            if installer.working {
                ProgressView(value: installer.fraction).progressViewStyle(.linear).tint(ink.accent)
                    .padding(.leading, 31).padding(.bottom, 14).accessibilityLabel("Voice download")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 6)
        .background(ink.surface, in: RoundedRectangle(cornerRadius: 17))
        .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(ink.line))
        .alert("Remove voice files?", isPresented: $confirming) {
            Button("Remove", role: .destructive) { installer.remove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Skydive Voice can’t speak until you download them again (\(installer.sizeLabel)).")
        }
        .onAppear { installer.refresh() }
    }

    @ViewBuilder private var control: some View {
        switch installer.phase {
        case .installed:
            Button("Remove voice files") { confirming = true }.buttonStyle(CapsuleAction(ink: ink))
        case .installing:
            Button("Cancel") { installer.cancel() }.buttonStyle(CapsuleAction(ink: ink))
        case .missing, .failed:
            if installer.checking { ProgressView().controlSize(.small) }
            else { Button("Download") { installer.install() }.buttonStyle(CapsuleAction(ink: ink, primary: true)) }
        }
    }
}
