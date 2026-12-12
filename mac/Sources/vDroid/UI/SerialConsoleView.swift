import AppKit
import SwiftUI

struct SerialConsoleView: View {
    @ObservedObject var console: SerialConsole
    var onCopyFeedback: ((String) -> Void)? = nil

    @State private var command = ""
    @State private var autoScroll = true
    @State private var history: [String] = []
    @State private var historyIndex: Int? = nil

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if console.text.isEmpty {
                emptyPlaceholder
            } else {
                FastMonospaceTextView(text: console.text, autoScroll: autoScroll, fontSize: 11)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            inputBar
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(console.connected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(console.connected ? "Connected (hvc0)" : "Waiting for serial…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(console.connected ? .primary : .secondary)
                    .lineLimit(1)
            }

            Spacer()

            Toggle(isOn: $autoScroll) {
                Image(systemName: "arrow.down.to.line")
                    .font(.system(size: 11))
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .foregroundStyle(autoScroll ? Color.accentColor : Color.secondary)
            .help(autoScroll ? "Auto-scroll enabled" : "Auto-scroll paused")

            Button {
                UIFormatters.copyToPasteboard(console.text)
                onCopyFeedback?("Copied serial console output")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .disabled(console.text.isEmpty)
            .help("Copy console output")

            Button {
                console.clear()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .disabled(console.text.isEmpty)
            .help("Clear serial console")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "terminal")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)
            Text(console.connected ? "Serial console ready" : "No serial output yet")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(console.connected
                 ? "Type a shell command below to interact with the guest console."
                 : "Kernel boot logs and Android virtio-console output appear here once the VM starts.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var inputBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Text("$")
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(console.connected ? Color.green : Color.secondary)
                TextField("Send command… (↑/↓ history)", text: $command)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, design: .monospaced))
                    .disabled(!console.connected)
                    .onSubmit(send)
                    .onKeyPress(.upArrow) {
                        navigateHistory(up: true)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        navigateHistory(up: false)
                        return .handled
                    }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                    )
            )

            Button {
                send()
            } label: {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!console.connected || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Send command to serial console")
        }
        .padding(8)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }

    private func send() {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        if history.last != line {
            history.append(line)
            if history.count > 100 {
                history.removeFirst()
            }
        }
        historyIndex = nil
        console.send(line)
        command = ""
    }

    private func navigateHistory(up: Bool) {
        guard !history.isEmpty else { return }
        if up {
            if let idx = historyIndex {
                historyIndex = max(0, idx - 1)
            } else {
                historyIndex = history.count - 1
            }
            if let idx = historyIndex {
                command = history[idx]
            }
        } else {
            guard let idx = historyIndex else { return }
            if idx + 1 < history.count {
                historyIndex = idx + 1
                command = history[idx + 1]
            } else {
                historyIndex = nil
                command = ""
            }
        }
    }
}
