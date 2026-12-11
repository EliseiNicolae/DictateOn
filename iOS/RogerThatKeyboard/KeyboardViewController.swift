import SwiftUI
import UIKit

/// The keyboard's root view; it lets keys play the system's key click (when Keyboard Clicks is on in Settings).
final class KeyboardInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

final class KeyboardViewController: UIInputViewController {
    private let model = KeyboardModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let inputView = KeyboardInputView(frame: .zero, inputViewStyle: .keyboard)
        inputView.allowsSelfSizing = true
        self.inputView = inputView
        self.model.controller = self
        let hosting = UIHostingController(rootView: KeyboardView(model: self.model, controller: self))
        hosting.view.backgroundColor = .clear
        // The keys are laid out from the top of the keyboard, without the safe-area padding SwiftUI would add.
        hosting.safeAreaRegions = []
        // Key previews over the top row may reach into the system's margin above the keyboard.
        hosting.view.clipsToBounds = false
        inputView.clipsToBounds = false
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        self.addChild(hosting)
        inputView.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: inputView.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: inputView.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: inputView.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: inputView.bottomAnchor),
        ])
        hosting.didMove(toParent: self)
        let height = inputView.heightAnchor.constraint(equalToConstant: KeyboardView.height)
        height.priority = UILayoutPriority(999)
        height.isActive = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.model.appeared()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        self.model.textChanged()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.model.disappeared()
    }

    /// Keyboards cannot open URLs through their extension context, so this walks the responder chain to the
    /// application, as other dictation keyboards do.
    func openContainingApp(_ url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) { opened in
                    DiagnosticLog.note("open app: \(opened ? "done" : "refused by iOS")", from: "keyboard")
                }
                return
            }
            responder = current.next
        }
        DiagnosticLog.note("open app: no application in the responder chain", from: "keyboard")
    }
}
