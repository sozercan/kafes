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
                NSLog("Kafes could not keep a printed document: \(error.localizedDescription)")
                return
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { PrintedDocuments.shared.add(document) } }
        }
    }

    private func add(_ document: URL) {
        guard UIPrintInteractionController.canPrint(document) else { return remove(document) }
        waiting.append(document)
        showNext()
    }

    private func remove(_ document: URL) {
        waiting.removeAll { $0 == document }
        try? FileManager.default.removeItem(at: document)
    }

    /// iOS can show the sheet only while the app is in front.
    func showNext() {
        guard !isShown, let document = waiting.first, UIApplication.shared.applicationState == .active else { return }
        let sheet = UIPrintInteractionController()
        let info = UIPrintInfo.printInfo()
        info.jobName = "Windows document"
        sheet.printInfo = info
        sheet.printingItem = document
        let done: UIPrintInteractionController.CompletionHandler = { [weak self] _, _, _ in
            MainActor.assumeIsolated {
                self?.isShown = false
                self?.remove(document)
                self?.showNext()
            }
        }
        // Another window of the app can be out of sight.
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first { $0.activationState == .foregroundActive && $0.keyWindow != nil }?.keyWindow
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
