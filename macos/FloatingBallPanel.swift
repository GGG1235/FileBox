import SwiftUI
import AppKit

@MainActor
final class FloatingBallLayoutState: ObservableObject {
    @Published var isExpanded: Bool = false
    @Published var isDockedRight: Bool = true
    @Published var confirmQuit: Bool = false
    @Published var isHovered: Bool = false

    static let collapsedSize = NSSize(width: 58, height: 58)
    static let expandedNormalSize = NSSize(width: 404, height: 60)
    static let expandedConfirmSize = NSSize(width: 432, height: 60)

    var targetSize: NSSize {
        if !isExpanded { return Self.collapsedSize }
        return confirmQuit ? Self.expandedConfirmSize : Self.expandedNormalSize
    }
}

@MainActor
final class FloatingBallWindowController {
    private var panel: NSPanel?
    private let state = FloatingBallLayoutState()
    private var autoCollapseWorkItem: DispatchWorkItem?

    // Global screen drag tracking
    private var isDragging = false
    private var dragStartMouse: NSPoint = .zero
    private var dragStartOrigin: NSPoint = .zero

    private let edgeMargin: CGFloat = 10

    func show(for session: ActiveGameSession) {
        close()

        state.isExpanded = false
        state.confirmQuit = false
        state.isDockedRight = true

        let rootView = FloatingBallView(
            session: session,
            state: state,
            onToggleExpand: { [weak self] in
                self?.toggleExpanded()
            },
            onRequestConfirmQuit: { [weak self] in
                self?.setConfirmQuit(true)
            },
            onDragChanged: { [weak self] in
                self?.handleGlobalDragChanged()
            },
            onDragEnded: { [weak self] in
                self?.handleGlobalDragEnded()
            },
            onHoverChanged: { [weak self] hovering in
                self?.handleHoverChanged(hovering)
            }
        )

        let hostingView = NSHostingView(rootView: rootView)
        let initSize = FloatingBallLayoutState.collapsedSize

        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: initSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = false
        p.contentView = hostingView

        let screen = NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let savedRatioY = UserDefaults.standard.object(forKey: "FileBoxBallRatioY") as? Double ?? 0.55
        let startX = vf.maxX - initSize.width - edgeMargin
        let startY = vf.minY + CGFloat(savedRatioY) * (vf.height - initSize.height)

        p.setFrame(clampedFrame(NSRect(origin: NSPoint(x: startX, y: startY), size: initSize), on: screen), display: true)
        p.orderFrontRegardless()
        self.panel = p
    }

    func close() {
        autoCollapseWorkItem?.cancel()
        autoCollapseWorkItem = nil
        panel?.close()
        panel = nil
    }

    // MARK: - Smart Direction & Boundary-Clamped Resize

    private func currentOrbCenterScreenPoint(in frame: NSRect) -> NSPoint {
        let radius: CGFloat = FloatingBallLayoutState.collapsedSize.width / 2.0
        if !state.isExpanded {
            return NSPoint(x: frame.midX, y: frame.midY)
        }
        if state.isDockedRight {
            // Orb is on the right end of the expanded panel
            return NSPoint(x: frame.maxX - radius, y: frame.midY)
        } else {
            // Orb is on the left end of the expanded panel
            return NSPoint(x: frame.minX + radius, y: frame.midY)
        }
    }

    private func frameKeepingOrbPinned(orbCenter: NSPoint, newSize: NSSize, dockedRight: Bool, screen: NSScreen?) -> NSRect {
        let radius: CGFloat = FloatingBallLayoutState.collapsedSize.width / 2.0
        let newOriginX: CGFloat
        if newSize.width <= FloatingBallLayoutState.collapsedSize.width + 1 {
            newOriginX = orbCenter.x - radius
        } else if dockedRight {
            // Expand leftward from the orb!
            newOriginX = orbCenter.x + radius - newSize.width
        } else {
            // Expand rightward from the orb!
            newOriginX = orbCenter.x - radius
        }
        let newOriginY = orbCenter.y - newSize.height / 2.0
        let raw = NSRect(origin: NSPoint(x: newOriginX, y: newOriginY), size: newSize)
        return clampedFrame(raw, on: screen)
    }

    private func clampedFrame(_ rect: NSRect, on targetScreen: NSScreen?) -> NSRect {
        let screen = targetScreen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(rect) })
            ?? panel?.screen
            ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return rect }

        var out = rect
        let minX = vf.minX + edgeMargin
        let maxX = max(minX, vf.maxX - out.width - edgeMargin)
        let minY = vf.minY + edgeMargin
        let maxY = max(minY, vf.maxY - out.height - edgeMargin)

        out.origin.x = min(max(out.origin.x, minX), maxX)
        out.origin.y = min(max(out.origin.y, minY), maxY)
        return out
    }

    private func toggleExpanded() {
        guard let p = panel else { return }
        let screen = p.screen ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let orbCenter = currentOrbCenterScreenPoint(in: p.frame)

        // Decide expansion direction based on which half of the screen the orb currently sits on
        let shouldDockRight = orbCenter.x >= vf.midX

        state.isDockedRight = shouldDockRight
        state.confirmQuit = false
        state.isExpanded.toggle()

        let nextSize = state.targetSize
        let nextFrame = frameKeepingOrbPinned(
            orbCenter: orbCenter,
            newSize: nextSize,
            dockedRight: shouldDockRight,
            screen: screen
        )
        p.setFrame(nextFrame, display: true, animate: false)
        scheduleAutoCollapseIfNeeded()
    }

    private func setConfirmQuit(_ val: Bool) {
        guard let p = panel else { return }
        let orbCenter = currentOrbCenterScreenPoint(in: p.frame)
        state.confirmQuit = val
        let nextFrame = frameKeepingOrbPinned(
            orbCenter: orbCenter,
            newSize: state.targetSize,
            dockedRight: state.isDockedRight,
            screen: p.screen
        )
        p.setFrame(nextFrame, display: true, animate: false)
        scheduleAutoCollapseIfNeeded()
    }

    // MARK: - 1:1 Global Screen Dragging & Magnetic Edge Snapping

    private func handleGlobalDragChanged() {
        guard let p = panel else { return }
        let mouseNow = NSEvent.mouseLocation

        if !isDragging {
            isDragging = true
            autoCollapseWorkItem?.cancel()

            // If dragging starts while expanded, collapse around the cursor smoothly first
            if state.isExpanded {
                state.isExpanded = false
                state.confirmQuit = false
                let cSize = FloatingBallLayoutState.collapsedSize
                let centered = NSRect(
                    x: mouseNow.x - cSize.width / 2.0,
                    y: mouseNow.y - cSize.height / 2.0,
                    width: cSize.width,
                    height: cSize.height
                )
                let clamped = clampedFrame(centered, on: p.screen)
                p.setFrame(clamped, display: true, animate: false)
            }
            dragStartMouse = mouseNow
            dragStartOrigin = p.frame.origin
            return
        }

        let dx = mouseNow.x - dragStartMouse.x
        let dy = mouseNow.y - dragStartMouse.y
        let rawRect = NSRect(
            origin: NSPoint(x: dragStartOrigin.x + dx, y: dragStartOrigin.y + dy),
            size: p.frame.size
        )
        let activeScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseNow, $0.frame, false) }) ?? p.screen
        let clamped = clampedFrame(rawRect, on: activeScreen)
        p.setFrameOrigin(clamped.origin)
    }

    private func handleGlobalDragEnded() {
        guard isDragging, let p = panel else { return }
        isDragging = false

        let screen = p.screen ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }

        var dest = clampedFrame(p.frame, on: screen)
        let onRightHalf = dest.midX >= vf.midX
        state.isDockedRight = onRightHalf

        dest.origin.x = onRightHalf
            ? (vf.maxX - dest.width - edgeMargin)
            : (vf.minX + edgeMargin)

        let denom = max(1.0, vf.height - dest.height)
        let ratioY = Double((dest.origin.y - vf.minY) / denom)
        UserDefaults.standard.set(min(max(ratioY, 0.05), 0.95), forKey: "FileBoxBallRatioY")

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().setFrame(dest, display: true)
        }
    }

    // MARK: - Auto Collapse When Idle

    private func handleHoverChanged(_ hovering: Bool) {
        state.isHovered = hovering
        scheduleAutoCollapseIfNeeded()
    }

    private func scheduleAutoCollapseIfNeeded() {
        autoCollapseWorkItem?.cancel()
        guard state.isExpanded && !state.isHovered else { return }
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self = self, self.state.isExpanded, !self.state.isHovered else { return }
                self.toggleExpanded()
            }
        }
        autoCollapseWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.8, execute: item)
    }
}

struct FloatingBallView: View {
    @ObservedObject var session: ActiveGameSession
    @ObservedObject var state: FloatingBallLayoutState

    let onToggleExpand: () -> Void
    let onRequestConfirmQuit: () -> Void
    let onDragChanged: () -> Void
    let onDragEnded: () -> Void
    let onHoverChanged: (Bool) -> Void

    @State private var didDragInCurrentGesture = false

    var body: some View {
        HStack(spacing: 8) {
            if state.isExpanded && state.isDockedRight {
                menuCapsule
                orbButton
            } else if state.isExpanded && !state.isDockedRight {
                orbButton
                menuCapsule
            } else {
                orbButton
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: state.isDockedRight ? .trailing : .leading)
        .opacity((state.isExpanded || state.isHovered) ? 0.98 : 0.36)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }

    private var orbButton: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
                .frame(width: 44, height: 44)
                .overlay(
                    Circle()
                        .stroke(Color.white.opacity(0.38), lineWidth: 1)
                )
            Image(systemName: state.isExpanded ? "xmark" : "circle.grid.cross.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    let dist = hypot(val.translation.width, val.translation.height)
                    if dist >= 4 || didDragInCurrentGesture {
                        didDragInCurrentGesture = true
                        onDragChanged()
                    }
                }
                .onEnded { _ in
                    if didDragInCurrentGesture {
                        didDragInCurrentGesture = false
                        onDragEnded()
                    } else {
                        onToggleExpand()
                    }
                }
        )
    }

    private var menuCapsule: some View {
        HStack(spacing: 6) {
            hudButton(icon: "arrow.uturn.backward", title: "回退") {
                session.sendCommand("ROLLBACK")
            }
            hudButton(icon: "forward.fill", title: "快进") {
                session.sendCommand("SKIP")
            }
            hudButton(icon: "eye.slash", title: "隐藏UI") {
                session.sendCommand("HIDE")
            }
            hudButton(icon: "list.bullet.rectangle", title: "菜单") {
                session.sendCommand("MENU")
            }
            hudButton(
                icon: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                title: session.isMuted ? "已静音" : "静音",
                tint: session.isMuted ? .orange : .primary
            ) {
                session.sendCommand("MUTE_TOGGLE")
            }

            Divider().frame(height: 28)

            hudButton(icon: "tray.and.arrow.down.fill", title: "收起", tint: .teal) {
                session.sendCommand("SNAPSHOT_QUIT")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.white.opacity(0.26), lineWidth: 1)
                )
        )
    }

    private func hudButton(icon: String, title: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 10))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(tint)
            .frame(width: 46, height: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
