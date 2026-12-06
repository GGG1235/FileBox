import SwiftUI
import UIKit
import Combine

/// Pure UIKit passthrough window that overrides `point(inside:with:)` at the window level
/// (100% immune to iOS 18+ `_UIHostingView` double hit-test swallowing!).
/// Any touch outside `interactivePanelView` immediately returns `false`, letting UIKit route
/// touches directly to SDL's MetalANGLE game window underneath.
final class PassthroughTouchWindow: UIWindow {
    weak var interactivePanelView: UIView?

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard let panel = interactivePanelView, !panel.isHidden, panel.alpha > 0.01 else {
            return false
        }
        let pt = convert(point, to: panel)
        return panel.bounds.insetBy(dx: -4, dy: -4).contains(pt)
    }
}

final class IOSGameControlBridge: ObservableObject {
    @Published var isMuted: Bool
    let ctrlFileURL: URL
    let ctrlToken: String

    init(isMuted: Bool, ctrlFileURL: URL, ctrlToken: String) {
        self.isMuted = isMuted
        self.ctrlFileURL = ctrlFileURL
        self.ctrlToken = ctrlToken
    }

    func sendCommand(_ cmd: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            guard let portStr = try? String(contentsOf: self.ctrlFileURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                  let port = UInt16(portStr) else {
                return
            }

            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            defer { close(fd) }

            var tv = timeval(tv_sec: 0, tv_usec: 300_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let payload = "\(self.ctrlToken):\(cmd)"
            payload.withCString { cstr in
                withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        _ = sendto(fd, cstr, strlen(cstr), 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            var buf = [UInt8](repeating: 0, count: 128)
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0, let reply = String(bytes: buf.prefix(n), encoding: .utf8) {
                if reply.hasPrefix("MUTED:") {
                    let m = reply.contains("1")
                    DispatchQueue.main.async { self.isMuted = m }
                }
            }
        }
    }
}

/// Pure UIKit Floating Assistive Ball ViewController (zero SwiftUI hosting view inside overlay window!).
final class NativeFloatingBallViewController: UIViewController {
    private let bridge: IOSGameControlBridge
    private var cancellables = Set<AnyCancellable>()

    let containerView = UIView()
    private let orbBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let orbIcon = UIImageView()
    private let menuBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let menuStack = UIStackView()
    private var muteButton: UIButton?

    private let orbSize: CGFloat = 46
    private let expandedBarWidth: CGFloat = 294
    private let expandedHeight: CGFloat = 52
    private let spacing: CGFloat = 6
    private let edgeMargin: CGFloat = 10

    private var orbCenter: CGPoint = .zero
    private var isInitialized = false
    private var isExpanded = false
    private var isDockedRight = true
    private var dragStartCenter: CGPoint = .zero

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { false }

    init(bridge: IOSGameControlBridge) {
        self.bridge = bridge
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        containerView.backgroundColor = .clear
        containerView.alpha = 0.42
        view.addSubview(containerView)

        // Orb view
        orbBlur.layer.cornerRadius = orbSize / 2
        orbBlur.clipsToBounds = true
        orbBlur.layer.borderWidth = 1
        orbBlur.layer.borderColor = UIColor.white.withAlphaComponent(0.38).cgColor
        containerView.addSubview(orbBlur)

        orbIcon.contentMode = .scaleAspectFit
        orbIcon.tintColor = .white
        orbBlur.contentView.addSubview(orbIcon)
        updateOrbIcon()

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleOrbTap))
        orbBlur.addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleOrbPan(_:)))
        orbBlur.addGestureRecognizer(pan)

        // Expanded bar
        menuBlur.layer.cornerRadius = 22
        menuBlur.clipsToBounds = true
        menuBlur.layer.borderWidth = 1
        menuBlur.layer.borderColor = UIColor.white.withAlphaComponent(0.28).cgColor
        menuBlur.isHidden = true
        containerView.addSubview(menuBlur)

        menuStack.axis = .horizontal
        menuStack.distribution = .fillEqually
        menuStack.alignment = .center
        menuStack.spacing = 2
        menuBlur.contentView.addSubview(menuStack)

        menuStack.addArrangedSubview(makeActionButton(symbol: "arrow.uturn.backward", title: "回退", tint: .white, tag: 1))
        menuStack.addArrangedSubview(makeActionButton(symbol: "forward.fill", title: "快进", tint: .white, tag: 2))
        menuStack.addArrangedSubview(makeActionButton(symbol: "eye.slash", title: "隐藏UI", tint: .white, tag: 3))
        menuStack.addArrangedSubview(makeActionButton(symbol: "list.bullet.rectangle", title: "菜单", tint: .white, tag: 4))
        let mBtn = makeActionButton(symbol: "speaker.wave.2.fill", title: "静音", tint: .white, tag: 5)
        self.muteButton = mBtn
        menuStack.addArrangedSubview(mBtn)
        menuStack.addArrangedSubview(makeActionButton(symbol: "tray.and.arrow.down.fill", title: "收起", tint: .systemTeal, tag: 6))

        bridge.$isMuted
            .receive(on: RunLoop.main)
            .sink { [weak self] muted in
                self?.updateMuteButton(muted: muted)
            }
            .store(in: &cancellables)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds.size
        guard b.width > 0 && b.height > 0 else { return }

        let safe = view.safeAreaInsets
        let minX = max(edgeMargin, safe.left + 4) + orbSize / 2
        let maxX = b.width - max(edgeMargin, safe.right + 4) - orbSize / 2
        let minY = max(edgeMargin, safe.top + 4) + orbSize / 2
        let maxY = b.height - max(edgeMargin, safe.bottom + 4) - orbSize / 2

        if !isInitialized {
            isInitialized = true
            isDockedRight = true
            orbCenter = CGPoint(x: maxX, y: min(max(b.height * 0.72, minY), maxY))
        } else {
            orbCenter.x = isDockedRight ? maxX : minX
            orbCenter.y = min(max(orbCenter.y, minY), maxY)
        }
        layoutPanel(animated: false)
    }

    private func layoutPanel(animated: Bool) {
        let b = view.bounds.size
        guard b.width > 0 && b.height > 0 else { return }
        let safe = view.safeAreaInsets
        let leftLimit = max(edgeMargin, safe.left + 4)
        let rightLimit = b.width - max(edgeMargin, safe.right + 4)
        let topLimit = max(edgeMargin, safe.top + 4)
        let bottomLimit = b.height - max(edgeMargin, safe.bottom + 4)

        let applyLayout = {
            if !self.isExpanded {
                self.menuBlur.isHidden = true
                let x = min(max(self.orbCenter.x - self.orbSize / 2, leftLimit), rightLimit - self.orbSize)
                let y = min(max(self.orbCenter.y - self.orbSize / 2, topLimit), bottomLimit - self.orbSize)
                self.containerView.frame = CGRect(x: x, y: y, width: self.orbSize, height: self.orbSize)
                self.orbBlur.frame = CGRect(x: 0, y: 0, width: self.orbSize, height: self.orbSize)
                self.orbIcon.frame = CGRect(x: 12, y: 12, width: self.orbSize - 24, height: self.orbSize - 24)
                self.containerView.alpha = 0.42
            } else {
                self.menuBlur.isHidden = false
                let maxTotalW = rightLimit - leftLimit
                let barW = min(self.expandedBarWidth, maxTotalW - self.orbSize - self.spacing)
                let totalW = self.orbSize + self.spacing + barW
                let totalH = self.expandedHeight

                var frameX: CGFloat
                if self.isDockedRight {
                    let rightEdge = self.orbCenter.x + self.orbSize / 2
                    frameX = rightEdge - totalW
                } else {
                    frameX = self.orbCenter.x - self.orbSize / 2
                }
                frameX = min(max(frameX, leftLimit), rightLimit - totalW)
                let frameY = min(max(self.orbCenter.y - totalH / 2, topLimit), bottomLimit - totalH)

                self.containerView.frame = CGRect(x: frameX, y: frameY, width: totalW, height: totalH)
                let orbY = (totalH - self.orbSize) / 2
                if self.isDockedRight {
                    self.menuBlur.frame = CGRect(x: 0, y: 0, width: barW, height: totalH)
                    self.orbBlur.frame = CGRect(x: barW + self.spacing, y: orbY, width: self.orbSize, height: self.orbSize)
                } else {
                    self.orbBlur.frame = CGRect(x: 0, y: orbY, width: self.orbSize, height: self.orbSize)
                    self.menuBlur.frame = CGRect(x: self.orbSize + self.spacing, y: 0, width: barW, height: totalH)
                }
                self.orbIcon.frame = CGRect(x: 12, y: 12, width: self.orbSize - 24, height: self.orbSize - 24)
                self.menuStack.frame = self.menuBlur.bounds.insetBy(dx: 6, dy: 4)
                self.containerView.alpha = 0.96
            }
        }

        if animated {
            UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                applyLayout()
            }
        } else {
            applyLayout()
        }
    }

    private func updateOrbIcon() {
        let cfg = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        orbIcon.image = UIImage(systemName: isExpanded ? "xmark" : "circle.grid.cross.fill", withConfiguration: cfg)
    }

    private func makeActionButton(symbol: String, title: String, tint: UIColor, tag: Int) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        config.imagePlacement = .top
        config.imagePadding = 2
        var attr = AttributedString(title)
        attr.font = .systemFont(ofSize: 9, weight: .medium)
        config.attributedTitle = attr
        config.baseForegroundColor = tint
        config.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2)

        let btn = UIButton(configuration: config)
        btn.tag = tag
        btn.addTarget(self, action: #selector(handleMenuButton(_:)), for: .touchUpInside)
        return btn
    }

    private func updateMuteButton(muted: Bool) {
        guard let btn = muteButton, var cfg = btn.configuration else { return }
        cfg.image = UIImage(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        var attr = AttributedString(muted ? "已静音" : "静音")
        attr.font = .systemFont(ofSize: 9, weight: .medium)
        cfg.attributedTitle = attr
        cfg.baseForegroundColor = muted ? .systemOrange : .white
        btn.configuration = cfg
    }

    @objc private func handleOrbTap() {
        isDockedRight = orbCenter.x >= view.bounds.width / 2
        isExpanded.toggle()
        updateOrbIcon()
        layoutPanel(animated: true)
    }

    @objc private func handleOrbPan(_ gr: UIPanGestureRecognizer) {
        let b = view.bounds.size
        let safe = view.safeAreaInsets
        let minX = max(edgeMargin, safe.left + 4) + orbSize / 2
        let maxX = b.width - max(edgeMargin, safe.right + 4) - orbSize / 2
        let minY = max(edgeMargin, safe.top + 4) + orbSize / 2
        let maxY = b.height - max(edgeMargin, safe.bottom + 4) - orbSize / 2

        switch gr.state {
        case .began:
            if isExpanded {
                isExpanded = false
                updateOrbIcon()
            }
            dragStartCenter = orbCenter
            containerView.alpha = 0.95
        case .changed:
            let t = gr.translation(in: view)
            orbCenter = CGPoint(
                x: min(max(dragStartCenter.x + t.x, minX), maxX),
                y: min(max(dragStartCenter.y + t.y, minY), maxY)
            )
            layoutPanel(animated: false)
            containerView.alpha = 0.95
        case .ended, .cancelled:
            isDockedRight = orbCenter.x >= b.width / 2
            orbCenter.x = isDockedRight ? maxX : minX
            layoutPanel(animated: true)
        default:
            break
        }
    }

    @objc private func handleMenuButton(_ sender: UIButton) {
        switch sender.tag {
        case 1: bridge.sendCommand("ROLLBACK")
        case 2: bridge.sendCommand("SKIP")
        case 3: bridge.sendCommand("HIDE")
        case 4: bridge.sendCommand("MENU")
        case 5: bridge.sendCommand("MUTE_TOGGLE")
        case 6:
            isExpanded = false
            updateOrbIcon()
            layoutPanel(animated: false)
            bridge.sendCommand("SUSPEND")
        default: break
        }
    }
}

@MainActor
final class IOSFloatingOverlayManager {
    static let shared = IOSFloatingOverlayManager()

    private var overlayWindow: PassthroughTouchWindow?
    private var privacyWindow: UIWindow?
    private var observers: [NSObjectProtocol] = []

    func installOverlays(bridge: IOSGameControlBridge, showBall: Bool, enablePrivacyBlur: Bool) {
        removeAll()
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return
        }

        if #available(iOS 16.0, *) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
        }

        if showBall {
            let win = PassthroughTouchWindow(windowScene: scene)
            win.windowLevel = .statusBar + 50
            win.backgroundColor = .clear

            let ballVC = NativeFloatingBallViewController(bridge: bridge)
            win.rootViewController = ballVC
            win.interactivePanelView = ballVC.containerView
            win.isHidden = false
            self.overlayWindow = win
        }

        if enablePrivacyBlur {
            let pWin = UIWindow(windowScene: scene)
            pWin.windowLevel = .alert + 50
            pWin.isUserInteractionEnabled = false
            let blurVC = UIViewController()
            let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
            blurView.frame = blurVC.view.bounds
            blurView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            blurVC.view.addSubview(blurView)
            pWin.rootViewController = blurVC
            pWin.isHidden = true
            self.privacyWindow = pWin

            let obs1 = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak pWin] _ in
                pWin?.isHidden = false
            }
            let obs2 = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak pWin] _ in
                pWin?.isHidden = true
            }
            observers = [obs1, obs2]
        }
    }

    func removeAll() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        overlayWindow?.isHidden = true
        overlayWindow = nil
        privacyWindow?.isHidden = true
        privacyWindow = nil
    }
}
