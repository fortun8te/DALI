import Foundation
import Network

/// Opens and closes one connection to a speaker, without sending anything.
///
/// macOS refuses the first local connection of a program it has not seen before, so right after an
/// update the first Play failed on both speakers and cost about 7 s. Asking at launch gets that over with.
enum SpeakerGreeting {
    static func reach(_ name: String, attempts: Int = 40) async -> Bool {
        let connection = NWConnection(
            to: .service(name: name, type: "_airplay._tcp", domain: "local.", interface: nil), using: .tcp)
        connection.start(queue: .global(qos: .utility))
        defer { connection.cancel() }
        for _ in 0..<attempts {
            switch connection.state {
            case .ready: return true
            case .failed, .cancelled: return false
            case .waiting: connection.restart()
            default: break
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
        }
        return false
    }
}
