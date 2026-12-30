import AppKit
import SwiftUI

/// A floating panel that takes the keyboard without bringing the whole app forward.
private final class FloatingPanel: NSPanel {
    init(view: some View) {
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        let host = NSHostingController(rootView: view)
        contentViewController = host
        setContentSize(host.view.fittingSize)
        center()
    }

    override var canBecomeKey: Bool { true }

    /// Esc, wherever the focus is.
    override func cancelOperation(_ sender: Any?) { close() }
}

@MainActor
final class PromptPresenter {
    private var note: NSPanel?
    private var idle: NSPanel?

    /// Replaces any open note prompt; the earlier entry keeps its note.
    func showNote(title: String, subtitle: String, initial: String, suggestions: [String],
                  forget: @escaping (String) -> Void, save: @escaping (String) -> Void) {
        note?.close()
        let view = NotePrompt(title: title, subtitle: subtitle, forget: forget,
                              suggestions: suggestions, text: initial) { [weak self] text in
            if let text { save(text) }
            self?.note?.close()
        }
        note = present(view)
    }

    func showIdle(project: String, since: Date, stop: @escaping () -> Void) {
        idle?.close()
        let time = since.formatted(date: Calendar.current.isDateInToday(since) ? .omitted : .abbreviated, time: .shortened)
        let view = VStack(alignment: .leading, spacing: 12) {
            Text("You were away since \(time)").font(.headline)
            Text("The timer for “\(project)” is still running.")
            HStack {
                Spacer()
                Button("Keep Running") { [weak self] in self?.idle?.close() }.keyboardShortcut(.cancelAction)
                Button("Stop at \(time)") { [weak self] in
                    stop()
                    self?.idle?.close()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        idle = present(view)
    }

    private func present(_ view: some View) -> NSPanel {
        let panel = FloatingPanel(view: view)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        return panel
    }
}

/// Enter or Save saves, ⇧↩ starts a new line, Esc skips, ↑↓ pick an earlier note, Tab completes it,
/// ⌫ on a picked note removes it from the suggestions.
struct NotePrompt: View {
    let title: String
    let subtitle: String
    let forget: (String) -> Void
    @State var suggestions: [String]
    @State var text: String
    let done: (String?) -> Void

    @State private var selected: Int?
    @FocusState private var focused: Bool

    private var matches: [String] {
        let all = text.isEmpty ? suggestions : suggestions.filter { $0.localizedCaseInsensitiveContains(text) && $0 != text }
        return all
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 90)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                .focused($focused)
                .accessibilityLabel("Note")
                .onChange(of: text) { selected = nil }
                .onKeyPress(keys: [.return]) { press in
                    if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                    save()
                    return .handled
                }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.tab) {
                    let index = selected ?? 0
                    guard matches.indices.contains(index) else { return .handled }
                    text = matches[index]
                    return .handled
                }
                // Without a picked suggestion these edit the text as usual. Backspace arrives as DEL.
                .onKeyPress(keys: [.delete, .deleteForward, KeyEquivalent("\u{7F}")]) { _ in
                    guard let selected, matches.indices.contains(selected) else { return .ignored }
                    remove(matches[selected])
                    return .handled
                }
                .onKeyPress(.escape) {
                    done(nil)
                    return .handled
                }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(matches.enumerated()), id: \.element) { index, suggestion in
                            row(suggestion, picked: index == selected)
                        }
                    }
                }
                .onChange(of: selected) {
                    if let selected, matches.indices.contains(selected) { proxy.scrollTo(matches[selected]) }
                }
            }
            .frame(height: 4 * Self.rowHeight)
            HStack {
                Text(selected == nil ? "↩ save · ⇧↩ new line · ↓ earlier notes" : "↩ use · ⌫ remove from list").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Skip") { done(nil) }
                Button("Save") { save() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { focused = true }
        .onExitCommand { done(nil) }
    }

    private static let rowHeight: CGFloat = 22

    private func row(_ suggestion: String, picked: Bool) -> some View {
        HStack {
            Text(suggestion.replacingOccurrences(of: "\n", with: " ")).lineLimit(1)
            Spacer()
            if picked {
                Button { remove(suggestion) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .help("Remove from suggestions")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: Self.rowHeight)
        .background(picked ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onTapGesture { done(suggestion) }
    }

    /// The selection stays in place, so ⌫ can be pressed repeatedly.
    private func remove(_ suggestion: String) {
        forget(suggestion)
        suggestions.removeAll { $0 == suggestion }
        selected = selected.flatMap { matches.isEmpty ? nil : min($0, matches.count - 1) }
    }

    private func save() {
        let picked = selected.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        done((picked ?? text).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Arrows move the cursor once the note spans several lines.
    private func move(_ step: Int) -> KeyPress.Result {
        guard !matches.isEmpty, !text.contains("\n") else { return .ignored }
        let next = (selected ?? (step > 0 ? -1 : matches.count)) + step
        selected = min(max(next, 0), matches.count - 1)
        return .handled
    }
}
