import AppKit
import StarPauseCore
import SwiftUI

@MainActor
private final class NotchCountdownModel: ObservableObject {
    @Published var remainingText: String = ""
    @Published var remainingSeconds: Int = 0
    @Published var progress: Double = 1.0
}

@MainActor
public final class NotchCountdownController {
    private var panel: NSPanel?
    private let model = NotchCountdownModel()

    public init() {}

    public func update(session: ActiveSession?, now: Date) {
        guard let session, session.isActive(at: now) else {
            hide()
            return
        }

        let remaining = session.remainingSeconds(at: now)
        let total = max(1.0, session.expiresAt.timeIntervalSince(session.startedAt))
        let frac = min(1.0, max(0.0, Double(remaining) / total))

        model.remainingText = String(format: "%d:%02d", remaining / 60, remaining % 60)
        model.remainingSeconds = remaining
        model.progress = frac

        if panel == nil {
            show()
        }
    }

    public func hide() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }

    private func show() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }

        let notchHeight: CGFloat
        let notchWidth: CGFloat
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            notchHeight = max(32, screen.safeAreaInsets.top)
            notchWidth = max(0, screen.frame.width - left.width - right.width)
        } else {
            notchHeight = 32
            notchWidth = 0
        }

        let leftWing: CGFloat = 46
        let rightWing: CGFloat = 64
        let totalWidth = notchWidth + leftWing + rightWing
        let frame = NSRect(
            x: round(screen.frame.midX - totalWidth / 2),
            y: screen.frame.maxY - notchHeight,
            width: totalWidth,
            height: notchHeight
        )

        let view = NotchCountdownView(
            model: model,
            leftWingWidth: leftWing,
            rightWingWidth: rightWing
        )

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: frame.size)

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.contentView = hosting
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

private struct NotchCountdownView: View {
    @ObservedObject var model: NotchCountdownModel
    let leftWingWidth: CGFloat
    let rightWingWidth: CGFloat

    private var notchShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 14,
            bottomTrailingRadius: 14,
            topTrailingRadius: 0,
            style: .continuous
        )
    }

    private var ringColor: Color {
        if model.remainingSeconds < 15 {
            return .red
        } else if model.remainingSeconds < 60 {
            return .orange
        }
        return .white
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.18), lineWidth: 2.0)
                    .frame(width: 14, height: 14)
                Circle()
                    .trim(from: 0, to: model.progress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 14, height: 14)
            }
            .frame(width: leftWingWidth)

            Spacer(minLength: 0)

            Text(model.remainingText)
                .font(.system(size: 12.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.95))
                .frame(width: rightWingWidth, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(notchShape.fill(Color.black))
        .overlay(
            notchShape
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                .padding(.top, -1)
        )
        .clipShape(notchShape)
    }
}
