import Foundation
import SharedLib

enum WallabagError: Error {
    case syncError(String)
    case wallabagKitError(Error)
    case articleUnavailable
}

extension WallabagError: LocalizedError {
    var localizedDescription: String {
        switch self {
        case let .syncError(error):
            "\(error)"
        case let .wallabagKitError(error):
            switch error {
            // case let .jsonError(json):
            //    return json.errorDescription
            default:
                error.localizedDescription
            }
        case .articleUnavailable:
            "The article content could not be retrieved. It may require a subscription or sign-in.".localized
        }
    }
}
