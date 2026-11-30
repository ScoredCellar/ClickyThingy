//
//  FloatingPanels.swift
//  leanring-buddy
//
//  Two small floating panels that sit above every app without stealing focus:
//
//  • TextInputPanelManager — the "type a question" box (double-tap control),
//    which also accepts dropped files (PDFs, images, text) to ask about.
//  • FloatingPillsPanelManager — clickable pills near the cursor, used for
//    next-step suggestions after an answer and for walkthrough controls.
//

import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// A borderless, non-activating panel that can still take keyboard focus,
/// so typing works without pulling the user out of the app they're in.
final class ClickyKeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Lets the very first click on a non-key panel press a button instead of
/// only focusing the panel. Hosts an AnyView rather than being generic over
/// the content type: the generic version crashes the Swift 6.3 optimizer in
/// Release builds (EarlyPerfInliner on the subclass's deinit).
final class FirstMouseHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private func makeFloatingPanel(contentRect: NSRect, canBecomeKey: Bool) -> NSPanel {
    let floatingPanel: NSPanel = canBecomeKey
        ? ClickyKeyablePanel(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        : NSPanel(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    floatingPanel.isFloatingPanel = true
    floatingPanel.level = .statusBar
    floatingPanel.isOpaque = false
    floatingPanel.backgroundColor = .clear
    floatingPanel.hasShadow = false
    floatingPanel.hidesOnDeactivate = false
    floatingPanel.isExcludedFromWindowsMenu = true
    floatingPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    floatingPanel.isMovableByWindowBackground = true
    return floatingPanel
}

/// The screen currently under the mouse pointer.
private func screenContainingMouse() -> NSScreen? {
    let mouseLocation = NSEvent.mouseLocation
    return NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main
}

// MARK: - Text Input Panel

@MainActor
final class TextInputPanelViewModel: ObservableObject {
    @Published var draftText: String = ""
    @Published var attachedFileURLs: [URL] = []
    @Published var placeholderText: String = "Ask Clicky anything… (drop files here)"
}

@MainActor
final class TextInputPanelManager {
    /// Called with the typed text and any attached files when the user presses return.
    var onSubmit: ((String, [URL]) -> Void)?

    private var inputPanel: NSPanel?
    private let viewModel = TextInputPanelViewModel()
    private let panelWidth: CGFloat = 580

    var isVisible: Bool {
        inputPanel?.isVisible ?? false
    }

    func show(prefilledAttachmentURLs: [URL] = []) {
        if inputPanel == nil {
            createPanel()
        }
        viewModel.draftText = ""
        viewModel.attachedFileURLs = prefilledAttachmentURLs

        guard let inputPanel, let targetScreen = screenContainingMouse() else { return }
        let visibleFrame = targetScreen.visibleFrame
        let panelHeight: CGFloat = 120
        // Spotlight-style: centered, a quarter of the way down the screen.
        let panelOrigin = CGPoint(
            x: visibleFrame.midX - panelWidth / 2,
            y: visibleFrame.maxY - visibleFrame.height * 0.25 - panelHeight / 2
        )
        inputPanel.setFrame(NSRect(origin: panelOrigin, size: CGSize(width: panelWidth, height: panelHeight)), display: true)
        inputPanel.makeKeyAndOrderFront(nil)
        inputPanel.orderFrontRegardless()
    }

    func hide() {
        inputPanel?.orderOut(nil)
    }

    private func createPanel() {
        let panel = makeFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 120),
            canBecomeKey: true
        )

        let rootView = TextInputPanelView(
            viewModel: viewModel,
            onSubmit: { [weak self] in self?.submitCurrentDraft() },
            onCancel: { [weak self] in self?.hide() }
        )
        let hostingView = FirstMouseHostingView(rootView: AnyView(rootView))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        panel.contentView = hostingView
        inputPanel = panel
    }

    private func submitCurrentDraft() {
        let trimmedDraftText = viewModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachedFileURLs = viewModel.attachedFileURLs
        guard !trimmedDraftText.isEmpty || !attachedFileURLs.isEmpty else { return }
        hide()
        onSubmit?(trimmedDraftText, attachedFileURLs)
    }
}

private struct TextInputPanelView: View {
    @ObservedObject var viewModel: TextInputPanelViewModel
    let onSubmit: () -> Void
    let onCancel: () -> Void

    @FocusState private var isTextFieldFocused: Bool
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Triangle()
                    .fill(DS.Colors.overlayCursorBlue)
                    .frame(width: 12, height: 12)
                    .rotationEffect(.degrees(-35))
                    .shadow(color: DS.Colors.overlayCursorBlue, radius: 6)

                TextField(viewModel.placeholderText, text: $viewModel.draftText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(DS.Colors.textPrimary)
                    .lineLimit(1...4)
                    .focused($isTextFieldFocused)
                    .onSubmit(onSubmit)

                Button(action: chooseFilesToAttach) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .help("Attach files")

                Button(action: onSubmit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(DS.Colors.accent)
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .help("Send (return)")
            }

            if !viewModel.attachedFileURLs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(viewModel.attachedFileURLs, id: \.self) { attachedFileURL in
                            HStack(spacing: 4) {
                                Image(systemName: "doc")
                                    .font(.system(size: 10))
                                Text(attachedFileURL.lastPathComponent)
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                Button(action: {
                                    viewModel.attachedFileURLs.removeAll { $0 == attachedFileURL }
                                }) {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .buttonStyle(.plain)
                                .pointerCursor()
                            }
                            .foregroundColor(DS.Colors.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                        }
                    }
                }
            }

            Text("return to send · esc to close · hold \(ClickySettings.shared.hotkeyConfiguration.pushToTalkChord.displayText) to talk instead")
                .font(.system(size: 10))
                .foregroundColor(DS.Colors.textTertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(DS.Colors.background)
                .shadow(color: Color.black.opacity(0.5), radius: 18, x: 0, y: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isDropTargeted ? DS.Colors.accent : DS.Colors.borderSubtle, lineWidth: isDropTargeted ? 2 : 0.5)
        )
        .padding(8)
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { droppedItemProviders in
            for droppedItemProvider in droppedItemProviders {
                _ = droppedItemProvider.loadObject(ofClass: URL.self) { droppedURL, _ in
                    guard let droppedURL else { return }
                    DispatchQueue.main.async {
                        if !viewModel.attachedFileURLs.contains(droppedURL) {
                            viewModel.attachedFileURLs.append(droppedURL)
                        }
                    }
                }
            }
            return true
        }
        .onExitCommand(perform: onCancel)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                isTextFieldFocused = true
            }
        }
    }

    private func chooseFilesToAttach() {
        let openPanel = NSOpenPanel()
        openPanel.allowsMultipleSelection = true
        openPanel.canChooseDirectories = false
        openPanel.canChooseFiles = true
        openPanel.level = .statusBar
        if openPanel.runModal() == .OK {
            for selectedURL in openPanel.urls where !viewModel.attachedFileURLs.contains(selectedURL) {
                viewModel.attachedFileURLs.append(selectedURL)
            }
        }
    }
}

// MARK: - Floating Pills

struct FloatingPillItem: Identifiable {
    let id = UUID()
    let title: String
    let systemImageName: String?
    let isProminent: Bool
    let action: () -> Void
}

@MainActor
final class FloatingPillsViewModel: ObservableObject {
    @Published var headerText: String?
    @Published var pillItems: [FloatingPillItem] = []
}

@MainActor
final class FloatingPillsPanelManager {
    private var pillsPanel: NSPanel?
    private let viewModel = FloatingPillsViewModel()
    private var autoHideWorkItem: DispatchWorkItem?

    /// Shows pills just below-right of the mouse pointer.
    /// `autoHideAfterSeconds` of nil keeps them up until `hide()` is called.
    func show(headerText: String?, pillItems: [FloatingPillItem], autoHideAfterSeconds: TimeInterval? = 14) {
        guard !pillItems.isEmpty else {
            hide()
            return
        }
        if pillsPanel == nil {
            createPanel()
        }
        viewModel.headerText = headerText
        viewModel.pillItems = pillItems

        guard let pillsPanel else { return }
        let fittingSize = pillsPanel.contentView?.fittingSize ?? CGSize(width: 320, height: 60)
        let panelSize = CGSize(width: min(max(fittingSize.width, 200), 520), height: max(fittingSize.height, 44))
        let mouseLocation = NSEvent.mouseLocation
        var panelOrigin = CGPoint(x: mouseLocation.x + 24, y: mouseLocation.y - panelSize.height - 36)

        // Keep the panel fully on the cursor's screen.
        if let targetScreen = screenContainingMouse() {
            let visibleFrame = targetScreen.visibleFrame
            panelOrigin.x = min(max(panelOrigin.x, visibleFrame.minX + 8), visibleFrame.maxX - panelSize.width - 8)
            panelOrigin.y = min(max(panelOrigin.y, visibleFrame.minY + 8), visibleFrame.maxY - panelSize.height - 8)
        }

        pillsPanel.setFrame(NSRect(origin: panelOrigin, size: panelSize), display: true)
        pillsPanel.alphaValue = 1
        pillsPanel.orderFrontRegardless()

        autoHideWorkItem?.cancel()
        if let autoHideAfterSeconds {
            let hideWorkItem = DispatchWorkItem { [weak self] in
                self?.hide()
            }
            autoHideWorkItem = hideWorkItem
            DispatchQueue.main.asyncAfter(deadline: .now() + autoHideAfterSeconds, execute: hideWorkItem)
        }
    }

    func hide() {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        pillsPanel?.orderOut(nil)
    }

    private func createPanel() {
        let panel = makeFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 60), canBecomeKey: false)
        let rootView = FloatingPillsView(viewModel: viewModel, onPillTapped: { [weak self] in self?.hide() })
        let hostingView = FirstMouseHostingView(rootView: AnyView(rootView))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        panel.contentView = hostingView
        pillsPanel = panel
    }
}

private struct FloatingPillsView: View {
    @ObservedObject var viewModel: FloatingPillsViewModel
    let onPillTapped: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let headerText = viewModel.headerText {
                Text(headerText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(DS.Colors.textTertiary)
                    .padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 5) {
                ForEach(viewModel.pillItems) { pillItem in
                    Button(action: {
                        onPillTapped()
                        pillItem.action()
                    }) {
                        HStack(spacing: 6) {
                            if let systemImageName = pillItem.systemImageName {
                                Image(systemName: systemImageName)
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            Text(pillItem.title)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .foregroundColor(pillItem.isProminent ? .white : DS.Colors.textPrimary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(pillItem.isProminent ? DS.Colors.overlayCursorBlue : DS.Colors.surface2)
                        )
                        .overlay(
                            Capsule()
                                .stroke(DS.Colors.borderSubtle, lineWidth: pillItem.isProminent ? 0 : 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                }
            }
        }
        .padding(8)
        .fixedSize()
    }
}
