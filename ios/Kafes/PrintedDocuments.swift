import CKafes
import UIKit

/// Shows what Windows prints in the print sheet of iOS, one document at a time. It can also be
/// saved or shared from there.
@MainActor
final class PrintedDocuments {
    static let shared = PrintedDocuments()

    private var waiting: [Data] = []
    private var isShown = false

    static func register() {
        // On a worker thread. The file is gone once this returns.
        kafes_set_print_handler { path in
            guard let path, let document = try? Data(contentsOf: URL(fileURLWithPath: String(cString: path))) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { PrintedDocuments.shared.add(document) } }
        }
    }

    func add(_ document: Data) {
        guard UIPrintInteractionController.canPrint(document) else { return }
        waiting.append(document)
        showNext()
    }

    /// iOS can show the sheet only while the app is in front.
    func showNext() {
        guard !isShown, let document = waiting.first, UIApplication.shared.applicationState == .active else { return }
        waiting.removeFirst()
        let sheet = UIPrintInteractionController()
        let info = UIPrintInfo.printInfo()
        info.jobName = "Windows document"
        sheet.printInfo = info
        sheet.printingItem = document
        let done: UIPrintInteractionController.CompletionHandler = { [weak self] _, _, _ in
            MainActor.assumeIsolated {
                self?.isShown = false
                self?.showNext()
            }
        }
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        if UIDevice.current.userInterfaceIdiom == .pad, let window {
            let middle = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
            isShown = sheet.present(from: middle, in: window, animated: true, completionHandler: done)
        } else {
            isShown = sheet.present(animated: true, completionHandler: done)
        }
    }
}
