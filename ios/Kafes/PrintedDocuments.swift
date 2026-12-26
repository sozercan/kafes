import CKafes
import UIKit

/// Shows what Windows prints in the print sheet of iOS, one document at a time. It can also be
/// saved or shared from there.
@MainActor
final class PrintedDocuments {
    static let shared = PrintedDocuments()

    /// The documents wait here as files, as there can be many and large ones.
    private nonisolated static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Printed", isDirectory: true)
    private var waiting: [URL] = []
    private var isShown = false

    static func register() {
        // Nothing prints them once the app has ended.
        try? FileManager.default.removeItem(at: folder)
        // On a worker thread. The file is gone once this returns.
        kafes_set_print_handler { path in
            guard let path else { return }
            let document = PrintedDocuments.folder.appendingPathComponent(UUID().uuidString + ".pdf")
            do {
                try FileManager.default.createDirectory(at: PrintedDocuments.folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: URL(fileURLWithPath: String(cString: path)), to: document)
            } catch {
                // The file of the core goes away now, so only Windows can bring it again.
                let reason = error.localizedDescription
                DispatchQueue.main.async { MainActor.assumeIsolated { Connection.shared.printingFailed(reason) } }
                return
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { PrintedDocuments.shared.add(document) } }
        }
    }

    private func add(_ document: URL) {
        guard UIPrintInteractionController.canPrint(document) else {
            remove(document)
            return Connection.shared.printingFailed("iOS cannot read it.")
        }
        waiting.append(document)
        showNext()
    }

    private func remove(_ document: URL) {
        waiting.removeAll { $0 == document }
        try? FileManager.default.removeItem(at: document)
    }

    /// Another window of the app can be out of sight.
    private static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive && $0.keyWindow != nil }?.keyWindow
    }

    /// Windows cannot print it again, so it stays until the user has decided.
    private func failed(_ document: URL, _ error: Error) {
        guard var top = Self.window?.rootViewController else { return }
        while let shown = top.presentedViewController, !shown.isBeingDismissed { top = shown }
        isShown = true
        let question = UIAlertController(title: "Could not print the document", message: error.localizedDescription, preferredStyle: .alert)
        question.addAction(UIAlertAction(title: "Try Again", style: .default) { [weak self] _ in
            self?.isShown = false
            self?.showNext()
        })
        question.addAction(UIAlertAction(title: "Discard", style: .destructive) { [weak self] _ in
            self?.isShown = false
            self?.remove(document)
            self?.showNext()
        })
        top.present(question, animated: true)
    }

    /// iOS can show the sheet only while the app is in front.
    func showNext() {
        guard !isShown, let document = waiting.first, UIApplication.shared.applicationState == .active else { return }
        let sheet = UIPrintInteractionController()
        let info = UIPrintInfo.printInfo()
        info.jobName = "Windows document"
        sheet.printInfo = info
        sheet.printingItem = document
        let done: UIPrintInteractionController.CompletionHandler = { [weak self] _, _, error in
            MainActor.assumeIsolated {
                self?.isShown = false
                if let error { return self?.failed(document, error) ?? () }
                self?.remove(document)
                self?.showNext()
            }
        }
        let window = Self.window
        // If iOS does not show it, the document waits for the next time the app comes to the front.
        if UIDevice.current.userInterfaceIdiom == .pad {
            guard let window else { return }
            let middle = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
            isShown = sheet.present(from: middle, in: window, animated: true, completionHandler: done)
        } else {
            isShown = sheet.present(animated: true, completionHandler: done)
        }
    }
}
