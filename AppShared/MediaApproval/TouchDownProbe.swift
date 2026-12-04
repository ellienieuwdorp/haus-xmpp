import SwiftUI
import UIKit

enum TypedText {
    // Added text (dictation finishing) or a change reaching past the last word returns nil, so it stands.
    static func uncorrected(typed: String, current: String) -> String? {
        let shared = zip(typed, current).prefix { $0 == $1 }.count
        let word = typed.dropFirst(shared)
        guard !word.isEmpty, !word.contains(where: \.isWhitespace) else { return nil }
        return typed
    }
}

// Watches the window and never takes part in the touch, so the button on top of it behaves normally.
struct TouchDownProbe: UIViewRepresentable {
    let onTouchDown: () -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onTouchDown = onTouchDown
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) { view.onTouchDown = onTouchDown }

    final class ProbeView: UIView {
        var onTouchDown: () -> Void = {}
        private lazy var watcher = TouchWatcher(probe: self)

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            window?.removeGestureRecognizer(watcher)
            newWindow?.addGestureRecognizer(watcher)
        }
    }

    // Fails on the first touch, so it never delays, cancels or claims one.
    final class TouchWatcher: UIGestureRecognizer {
        private unowned let probe: ProbeView

        init(probe: ProbeView) {
            self.probe = probe
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if touches.contains(where: { probe.bounds.contains($0.location(in: probe)) }) { probe.onTouchDown() }
            state = .failed
        }
    }
}
