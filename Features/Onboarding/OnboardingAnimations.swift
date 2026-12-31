import AppKit
import SwiftUI

struct OnboardingWindowConfigurator: NSViewRepresentable {
    static let contentSize = CGSize(width: 420, height: 520)

    let restoresMainWindowOnTeardown: Bool
    let showsWindowChrome: Bool
    let shouldClose: @MainActor () -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(
            restoresMainWindowOnTeardown: restoresMainWindowOnTeardown,
            showsWindowChrome: showsWindowChrome,
            shouldClose: shouldClose
        )
    }

    func makeNSView(context: Context) -> OnboardingWindowObserverView {
        let view = OnboardingWindowObserverView()
        view.onAttachToWindow = { [weak coordinator = context.coordinator] window in
            coordinator?.configure(window: window)
        }
        return view
    }

    func updateNSView(_ nsView: OnboardingWindowObserverView, context: Context) {
        context.coordinator.restoresMainWindowOnTeardown = restoresMainWindowOnTeardown
        context.coordinator.shouldClose = shouldClose
        context.coordinator.showsWindowChrome = showsWindowChrome
        if let window = nsView.window {
            context.coordinator.configure(window: window)
        }
    }

    static func dismantleNSView(_ nsView: OnboardingWindowObserverView, coordinator: Coordinator) {
        nsView.onAttachToWindow = nil
        coordinator.teardown()
    }

    @MainActor
    final class OnboardingWindowObserverView: NSView {
        var onAttachToWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onAttachToWindow?(window)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        var restoresMainWindowOnTeardown: Bool
        var shouldClose: @MainActor () -> Bool
        var showsWindowChrome: Bool {
            didSet {
                if showsWindowChrome != oldValue { updateWindowChrome() }
            }
        }

        private struct WindowAppearance {
            let isOpaque: Bool
            let backgroundColor: NSColor
            let hasShadow: Bool
            let isMovableByWindowBackground: Bool
            let styleMask: NSWindow.StyleMask
            let titleVisibility: NSWindow.TitleVisibility
            let titlebarAppearsTransparent: Bool
            let collectionBehavior: NSWindow.CollectionBehavior
            let hiddenButtons: [NSWindow.ButtonType: Bool]

            @MainActor
            init(window: NSWindow) {
                isOpaque = window.isOpaque
                backgroundColor = window.backgroundColor
                hasShadow = window.hasShadow
                isMovableByWindowBackground = window.isMovableByWindowBackground
                styleMask = window.styleMask
                titleVisibility = window.titleVisibility
                titlebarAppearsTransparent = window.titlebarAppearsTransparent
                collectionBehavior = window.collectionBehavior
                hiddenButtons = Dictionary(uniqueKeysWithValues:
                    [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
                        window.standardWindowButton(type).map { (type, $0.isHidden) }
                    }
                )
            }

            @MainActor
            func applyChrome(to window: NSWindow, visible: Bool) {
                window.isOpaque = visible && isOpaque
                window.backgroundColor = visible ? backgroundColor : .clear
                window.hasShadow = visible && hasShadow
                for (type, wasHidden) in hiddenButtons {
                    window.standardWindowButton(type)?.isHidden = !visible || wasHidden
                }
                if visible && hasShadow {
                    window.invalidateShadow()
                }
            }
        }

        private var originalAppearance: WindowAppearance?
        private weak var configuredWindow: NSWindow?
        // AppKit invokes NSWindowDelegate selector queries on the main thread.
        nonisolated(unsafe) private weak var originalDelegate: (any NSWindowDelegate)?

        init(
            restoresMainWindowOnTeardown: Bool = false,
            showsWindowChrome: Bool = true,
            shouldClose: @escaping @MainActor () -> Bool
        ) {
            self.restoresMainWindowOnTeardown = restoresMainWindowOnTeardown
            self.showsWindowChrome = showsWindowChrome
            self.shouldClose = shouldClose
        }

        func configure(window: NSWindow) {
            if configuredWindow === window {
                if window.delegate !== self {
                    originalDelegate = window.delegate
                    window.delegate = self
                }
                return
            }
            teardown()
            configuredWindow = window
            originalAppearance = WindowAppearance(window: window)
            window.isMovableByWindowBackground = true
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.remove([.resizable, .miniaturizable])
            window.styleMask.insert(.fullSizeContentView)
            window.collectionBehavior.insert([.moveToActiveSpace, .fullScreenAuxiliary])
            window.setContentSize(OnboardingWindowConfigurator.contentSize)
            window.center()

            originalDelegate = window.delegate
            window.delegate = self
            updateWindowChrome()
        }

        private func updateWindowChrome() {
            guard let window = configuredWindow, let originalAppearance else { return }
            originalAppearance.applyChrome(to: window, visible: showsWindowChrome)
        }

        func teardown() {
            if let window = configuredWindow, let originalAppearance {
                if window.delegate === self {
                    window.delegate = originalDelegate
                }
                window.styleMask = originalAppearance.styleMask
                window.titleVisibility = originalAppearance.titleVisibility
                window.titlebarAppearsTransparent = originalAppearance.titlebarAppearsTransparent
                window.collectionBehavior = originalAppearance.collectionBehavior
                window.isMovableByWindowBackground = originalAppearance.isMovableByWindowBackground
                originalAppearance.applyChrome(to: window, visible: true)
                if restoresMainWindowOnTeardown {
                    window.setContentSize(NSSize(width: 1080, height: 720))
                    window.center()
                }
            }
            configuredWindow = nil
            originalAppearance = nil
            originalDelegate = nil
        }

        // Intercept close button, Command-W, and File -> Close uniformly while preserving SwiftUI's delegate.
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard shouldClose() else { return false }
            return originalDelegate?.windowShouldClose?(sender) ?? true
        }

        override func responds(to aSelector: Selector!) -> Bool {
            if super.responds(to: aSelector) { return true }
            return originalDelegate?.responds(to: aSelector) ?? false
        }

        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            if let delegate = originalDelegate, delegate.responds(to: aSelector) {
                return delegate
            }
            return super.forwardingTarget(for: aSelector)
        }
    }
}
