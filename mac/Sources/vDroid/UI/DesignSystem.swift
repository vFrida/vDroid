import AppKit
import SwiftUI

// MARK: - Toast Notification Model

struct ToastMessage: Identifiable, Equatable {
    enum Style: Equatable {
        case info
        case success
        case warning

        var icon: String {
            switch self {
            case .info: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            }
        }

        var tint: Color {
            switch self {
            case .info: return .accentColor
            case .success: return .green
            case .warning: return .orange
            }
        }
    }

    let id = UUID()
    let text: String
    let style: Style
}

// MARK: - Status Indicator Pill

struct VMStatusBadge: View {
    enum StateKind {
        case running
        case paused
        case busy
        case error
        case stopped

        var color: Color {
            switch self {
            case .running: return .green
            case .paused: return .orange
            case .busy: return .accentColor
            case .error: return .red
            case .stopped: return .secondary
            }
        }
    }

    let text: String
    let state: StateKind
    var compact: Bool = false

    @State private var pulse = false

    var body: some View {
        HStack(spacing: 6) {
            if state == .busy {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.85)
            } else {
                ZStack {
                    if state == .running {
                        Circle()
                            .fill(state.color.opacity(0.35))
                            .frame(width: 12, height: 12)
                            .scaleEffect(pulse ? 1.35 : 0.85)
                            .opacity(pulse ? 0.0 : 0.85)
                            .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: pulse)
                            .onAppear { pulse = true }
                            .onDisappear { pulse = false }
                    }
                    Circle()
                        .fill(state.color)
                        .frame(width: 7, height: 7)
                }
                .frame(width: 12, height: 12)
            }

            Text(text)
                .font(.system(compact ? .caption2 : .caption, design: .rounded).weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, compact ? 8 : 10)
        .padding(.vertical, compact ? 3 : 4)
        .background(
            Capsule()
                .fill(state.color.opacity(0.12))
                .overlay(
                    Capsule()
                        .strokeBorder(state.color.opacity(0.24), lineWidth: 0.75)
                )
        )
        .foregroundStyle(state == .stopped ? Color.secondary : Color.primary)
    }
}

// MARK: - Spec Chip

struct SpecChip: View {
    let icon: String
    let label: String
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.88))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.07))
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75)
                )
        )
    }
}

// MARK: - Stylized Device Silhouette Preview

struct DeviceSilhouetteView: View {
    let width: Int
    let height: Int
    let displayCount: Int
    var accent: Color = .green

    private var isLandscape: Bool { width > height }
    private var aspectRatio: CGFloat {
        guard width > 0, height > 0 else { return 9.0 / 16.0 }
        let ratio = CGFloat(width) / CGFloat(height)
        return min(max(ratio, 0.44), 1.9)
    }

    private var frameSize: CGSize {
        if isLandscape {
            let w: CGFloat = 132
            return CGSize(width: w, height: max(68, w / aspectRatio))
        } else {
            let h: CGFloat = 128
            return CGSize(width: max(58, h * aspectRatio), height: h)
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: isLandscape ? 14 : 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.14, green: 0.16, blue: 0.22), Color(red: 0.08, green: 0.09, blue: 0.13)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: isLandscape ? 14 : 18, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.28), Color.white.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.5
                        )
                )
                .overlay(
                    ZStack {
                        RoundedRectangle(cornerRadius: isLandscape ? 10 : 13, style: .continuous)
                            .fill(
                                RadialGradient(
                                    colors: [accent.opacity(0.22), Color.black.opacity(0.5)],
                                    center: .center,
                                    startRadius: 4,
                                    endRadius: 72
                                )
                            )
                            .padding(5)

                        VStack(spacing: 5) {
                            Image(systemName: isLandscape ? "ipad.landscape" : "iphone")
                                .font(.system(size: 22, weight: .light))
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [.white.opacity(0.95), accent.opacity(0.85)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                            Text("\(width)×\(height)")
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                )
                .frame(width: frameSize.width, height: frameSize.height)
                .shadow(color: accent.opacity(0.18), radius: 18, y: 8)
                .shadow(color: .black.opacity(0.55), radius: 12, y: 6)

            if displayCount > 1 {
                Text("×\(displayCount)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
                    .offset(x: 8, y: -6)
            }
        }
    }
}

// MARK: - Floating Toast Pill

struct ToastBannerView: View {
    let toast: ToastMessage

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: toast.style.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(toast.style.tint)
            Text(toast.text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
    }
}

// MARK: - Studio Dark Backdrop (Display Canvas)

struct StudioCanvasBackground: View {
    var accentGlow: Bool = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.06, green: 0.07, blue: 0.095),
                    Color(red: 0.085, green: 0.095, blue: 0.13),
                    Color(red: 0.055, green: 0.062, blue: 0.085),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            if accentGlow {
                RadialGradient(
                    colors: [
                        Color(red: 0.16, green: 0.52, blue: 0.36).opacity(0.16),
                        Color(red: 0.12, green: 0.32, blue: 0.62).opacity(0.08),
                        Color.clear,
                    ],
                    center: .center,
                    startRadius: 20,
                    endRadius: 340
                )
            }
        }
    }
}

// MARK: - Reusable Console / Log NSTextView

/// High-performance incremental NSTextView wrapper for live serial output and app logs.
struct FastMonospaceTextView: NSViewRepresentable {
    let text: String
    var autoScroll: Bool = true
    var fontSize: CGFloat = 11.5

    func makeCoordinator() -> Coordinator {
        Coordinator(fontSize: fontSize)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.autoScroll = autoScroll
        context.coordinator.update(text: text)
    }

    final class Coordinator {
        let scrollView = NSScrollView()
        let textView = NSTextView()
        var autoScroll = true
        private let font: NSFont
        private var currentText = ""

        init(fontSize: CGFloat) {
            self.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)

            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = true
            scrollView.borderType = .noBorder
            scrollView.drawsBackground = true
            scrollView.backgroundColor = .textBackgroundColor

            textView.minSize = NSSize(width: 0, height: 0)
            textView.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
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
            textView.textContainerInset = NSSize(width: 10, height: 8)
            textView.font = font
            textView.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
            scrollView.documentView = textView
        }

        func update(text: String) {
            guard text != currentText else { return }
            let followTail = autoScroll && isAtBottom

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
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: NSColor.textColor,
                ]
                textView.textStorage?.setAttributedString(
                    NSAttributedString(string: text, attributes: attributes)
                )
            }
            currentText = text

            if followTail {
                textView.scrollToEndOfDocument(nil)
            }
        }

        private var isAtBottom: Bool {
            let visible = scrollView.documentVisibleRect
            let contentHeight = textView.bounds.height
            return contentHeight <= visible.height || visible.maxY >= contentHeight - 32
        }
    }
}

// MARK: - Formatting Helpers

enum UIFormatters {
    static func memoryString(_ mb: Int) -> String {
        if mb >= 1024, mb % 1024 == 0 {
            return "\(mb / 1024) GB"
        }
        if mb >= 1024 {
            return String(format: "%.1f GB", Double(mb) / 1024.0)
        }
        return "\(mb) MB"
    }

    static func parseResolution(_ value: String) -> (width: Int, height: Int) {
        let parts = value.lowercased().split(separator: "x")
        if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
            return (w, h)
        }
        return (720, 1280)
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}
