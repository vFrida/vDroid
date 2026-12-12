import AppKit
import SwiftUI

struct SerialConsoleView: View {
    @ObservedObject var console: SerialConsole
    @State private var command = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(console.connected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(console.connected ? "Serial connected" : "Waiting for serial…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { console.clear() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(console.text.isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)

            Divider()

            ConsoleTextView(text: console.text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: 6) {
                TextField("Send command…", text: $command)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .onSubmit(send)
                Button("Send", action: send)
                    .disabled(!console.connected || command.isEmpty)
            }
            .padding(8)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func send() {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        console.send(line)
        command = ""
    }
}

/// Appends only the new suffix to an NSTextView. A plain SwiftUI Text of a
/// growing boot log is re-laid out at every publish and pegs a core.
private struct ConsoleTextView: NSViewRepresentable {
    let text: String

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(text: text)
    }

    final class Coordinator {
        let scrollView = NSScrollView()
        let textView = NSTextView()
        private let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        private var currentText = ""

        init() {
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = true
            scrollView.borderType = .noBorder
            scrollView.drawsBackground = true
            scrollView.backgroundColor = .textBackgroundColor

            textView.minSize = NSSize(width: 0, height: 0)
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                      height: CGFloat.greatestFiniteMagnitude)
            textView.isVerticallyResizable = true
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
            textView.textContainer?.widthTracksTextView = true
            textView.isEditable = false
            textView.isSelectable = true
            textView.allowsUndo = false
            textView.drawsBackground = true
            textView.backgroundColor = .textBackgroundColor
            textView.textContainerInset = NSSize(width: 6, height: 6)
            textView.font = font
            textView.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
            scrollView.documentView = textView
        }

        func update(text: String) {
            guard text != currentText else { return }
            let followTail = isAtBottom

            if !currentText.isEmpty, text.hasPrefix(currentText) {
                let suffix = String(text.dropFirst(currentText.count))
                if !suffix.isEmpty {
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.textColor,
                    ]
                    textView.textStorage?.append(
                        NSAttributedString(string: suffix, attributes: attributes)
                    )
                }
            } else if text.isEmpty {
                textView.string = ""
            } else {
                textView.string = text
                textView.font = font
            }
            currentText = text

            if followTail {
                textView.scrollToEndOfDocument(nil)
            }
        }

        private var isAtBottom: Bool {
            let visible = scrollView.documentVisibleRect
            let contentHeight = textView.bounds.height
            return visible.maxY >= contentHeight - 24
        }
    }
}

