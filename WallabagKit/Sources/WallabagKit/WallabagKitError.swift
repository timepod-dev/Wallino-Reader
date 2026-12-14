//
//  WallabagKitError.swift
//  wallabag
//
//  Created by Marinel Maxime on 13/10/2019.
//

import Foundation

public enum WallabagKitError: Error {
    case authenticationRequired
    case serverError
    case invalidApiEndpoint
    case jsonError(json: WallabagJsonError)
    case decodingJSON
    case invalidToken
    case wrap(error: Error)
}

extension WallabagKitError {
    public var isAuthenticationFailure: Bool {
        switch self {
        case .authenticationRequired, .invalidToken:
            return true
        case let .jsonError(json):
            return ["access_denied", "invalid_token", "invalid_grant", "expired_token"].contains(json.error)
        default:
            return false
        }
    }
}

extension WallabagKitError: LocalizedError {
    /// User-facing message for each failure, so the raw bridged description
    /// ("The operation couldn't be completed. … error 3.") is never shown.
    public var errorDescription: String? {
        switch self {
        case .authenticationRequired:
            return NSLocalizedString("Wrong credentials or not authorized", comment: "")
        case .serverError:
            return NSLocalizedString("The server returned an error. Please try again later.", comment: "")
        case .invalidApiEndpoint:
            return NSLocalizedString("Invalid server URL or API endpoint.", comment: "")
        case let .jsonError(json):
            return json.errorDescription.isEmpty ? nil : json.errorDescription
        case .decodingJSON:
            return NSLocalizedString("The server returned a malformed response.", comment: "")
        case .invalidToken:
            return NSLocalizedString("Your session has expired, please log in again.", comment: "")
        case let .wrap(error):
            return error.localizedDescription
        }
    }
}

public struct WallabagJsonError: Decodable {
    public let error: String
    public let errorDescription: String
}
