import Foundation

/// What Windows says about the user's sessions on the PC. It keeps one for the apps and one for
/// the desktop, and disconnecting signs out of neither. What still runs in the other one can keep
/// a program, such as Microsoft Edge, from opening here.
struct WindowsSessions: Equatable {
    /// The numbers of the others.
    var others: Set<UInt32>
    /// Only the session that the user signed in to first gets notifications. The next one gets
    /// none even after the first is gone.
    var getsNotifications: Bool

    static let timeout: TimeInterval = 60
    private static let accepted: Substring = "OK", quiet: Substring = "quiet"
    enum Request {
        case list, signOut(Set<UInt32>), signOutHere
    }

    init(answer: Data) throws {
        let text = String(decoding: answer, as: UTF8.self)
        var words = text.split(separator: " ")[...]
        guard words.popFirst() == Self.accepted else { throw SessionError(message: text) }
        getsNotifications = words.first != Self.quiet
        if !getsNotifications { words.removeFirst() }
        others = Set(words.compactMap { UInt32($0) })
        guard others.count == words.count else { throw SessionError(message: text) }
    }

    /// Ask only while a Windows app is open. Windows can sign out after the last program ends.
    @MainActor
    static func run(
        _ request: Request, folder: URL, with helper: PCHelper,
        completion: @escaping (Result<WindowsSessions, Error>) -> Void
    ) -> Bool {
        let (command, arguments): (String, [String]) = switch request {
        case .list: ("sessions", [])
        case .signOutHere: ("sign-out-here", [])
        // The helper signs out only those of them that are still the user's.
        case let .signOut(sessions): ("sign-out", sessions.sorted().map(String.init))
        }
        let file = PCHelper.file("sessions-", ".txt", in: folder)
        return helper.run(command, arguments, file: file, limit: 1 << 12, timeout: timeout) { result in
            completion(Result { try WindowsSessions(answer: result.get()) })
        }
    }
}
