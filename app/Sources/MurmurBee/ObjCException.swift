import Foundation
import ObjCTry

/// Objective-C exceptions as Swift errors. AVAudioEngine raises them rather than returning errors: on 10 Dec one was
/// raised while the mic was being restarted inside the meeting clock's Timer, AppKit swallowed it, and that Timer
/// never fired again, so the clock stayed at 0:00 and the mic stayed off for the rest of a 50-minute call.
enum ObjCException {
    static let domain = "ObjCException"

    static func catching<T>(_ body: () throws -> T) throws -> T {
        var result: Result<T, Error>?
        if let problem = MBTry({ result = Result { try body() } }) {
            throw NSError(domain: domain, code: 1, userInfo: [NSLocalizedDescriptionKey: problem])
        }
        return try result!.get()
    }
}
