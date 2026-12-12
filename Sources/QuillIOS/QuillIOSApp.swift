import CorvanibCore
import SwiftUI

@main
struct QuillIOSApp: App {
    @StateObject private var controller = QuillIOSController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            QuillIOSRootView(controller: controller)
                .tint(QuillTheme.accent)
                .preferredColorScheme(.dark)
                .onAppear {
                    controller.ensureLoaded()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    controller.handleScenePhaseChange(newPhase)
                }
        }
    }
}

// MARK: - Responsive iPhone & iPad NavigationSplitView Shell

struct QuillIOSRootView: View {
    @ObservedObject var controller: QuillIOSController
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        ZStack(alignment: .top) {
            NavigationSplitView(
                columnVisibility: $columnVisibility,
                preferredCompactColumn: $controller.preferredCompactColumn
            ) {
                QuillIOSNotesListView(controller: controller, gitSync: controller.gitSync)
            } detail: {
                if let document = controller.activeDocument {
                    QuillIOSNoteDetailView(
                        controller: controller,
                        gitSync: controller.gitSync,
                        document: document
                    )
                } else {
                    QuillIOSEmptyDetailView(controller: controller)
                }
            }
            .navigationSplitViewStyle(.balanced)
            .background(QuillTheme.canvasBackground.ignoresSafeArea())
            .onChange(of: controller.preferredCompactColumn) { _, newColumn in
                if horizontalSizeClass == .compact && newColumn == .sidebar {
                    controller.handleCompactReturnedToSidebar()
                }
            }

            // Transient top toast notices & errors
            VStack(spacing: 8) {
                if let error = controller.errorMessage, !error.isEmpty {
                    errorToast(error)
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else if let notice = controller.statusNotice, !notice.isEmpty {
                    statusToast(notice)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, 10)
            .padding(.horizontal, 16)
            .animation(.easeOut(duration: 0.2), value: controller.errorMessage)
            .animation(.easeOut(duration: 0.18), value: controller.statusNotice)
        }
        .sheet(isPresented: $controller.showSettingsSheet) {
            QuillIOSSettingsView(
                controller: controller,
                gitSync: controller.gitSync,
                dictionary: controller.dictionary,
                initialFocus: controller.settingsInitialTab
            )
            .preferredColorScheme(.dark)
        }
        .alert("Download a Speech Model", isPresented: $controller.showDownloadModelPrompt) {
            Button("Open Voice & Models") {
                controller.openSettings(focus: .models)
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Corvanib runs 100% private on-device voice transcription. Download Parakeet or Cohere Nano in Voice & Models to dictate into your Quill notes.")
        }
    }

    private func errorToast(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(QuillTheme.amber)
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(QuillTheme.text)
                .lineLimit(3)
            Spacer(minLength: 4)
            Button {
                controller.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(QuillTheme.secondaryText)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(QuillTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(QuillTheme.amber.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
    }

    private func statusToast(_ message: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(QuillTheme.statusGreen)
            Text(message)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(QuillTheme.text)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(QuillTheme.elevatedSurface, in: Capsule())
        .overlay(Capsule().strokeBorder(QuillTheme.cardStroke, lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
    }
}

// MARK: - Empty Workspace Placeholder (iPad / no note selected)

private struct QuillIOSEmptyDetailView: View {
    @ObservedObject var controller: QuillIOSController

    var body: some View {
        ZStack {
            QuillTheme.canvasBackground.ignoresSafeArea()
            VStack(spacing: 18) {
                CorvanibBrandMarkIcon(size: 56)
                    .shadow(color: Color.black.opacity(0.32), radius: 18, y: 4)

                VStack(spacing: 6) {
                    Text("Quill")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(QuillTheme.text)
                    Text("Local-first Markdown notes with on-device voice dictation.")
                        .font(.subheadline)
                        .foregroundStyle(QuillTheme.secondaryText)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                }

                HStack(spacing: 12) {
                    Button {
                        controller.createNewNote()
                    } label: {
                        Label("New Note", systemImage: "square.and.pencil")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(QuillTheme.text)

                    Button {
                        controller.createNewNote(startDictating: true)
                    } label: {
                        Label("Voice Note", systemImage: "mic.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(QuillTheme.accent)
                    .foregroundStyle(QuillTheme.accentForeground)
                }
            }
            .padding(24)
        }
    }
}
