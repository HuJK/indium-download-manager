import DMCore
import DMMarket
import Foundation

extension Error {
    /// What the app says: DMMarket's own texts are English, for `market-tool` and logs.
    var marketText: String {
        switch self as? SourceAddressError {
        case .keyNeeded: return L("This list comes without a public key. Ask whoever runs it for the key and enter it below")
        case .notADirectory: return L("This address isn't a plug-in source")
        case nil: break
        }
        guard let error = self as? MarketError else { return localizedDescription }
        switch error {
        case .httpStatus(_, 404): return L("Plug-in list not found (HTTP 404). It may not be online yet, or it has moved")
        case .httpStatus(_, let status): return L("The plug-in list's server returned an error (HTTP \(status)). Try again later")
        case .network(_, let message): return L("Couldn't connect to the plug-in list's server: \(message)")
        case .invalidPublicKey: return L("The plug-in list's public key has the wrong format")
        case .malformedSignature, .signatureMismatch: return L("The plug-in list's signature is wrong, so it wasn't used. The list may have been altered, or the public key is wrong")
        case .expired: return L("The plug-in list hasn't been updated for too long and has expired, so it wasn't used")
        case .rollback: return L("The server's plug-in list is older than the one seen last time, so it wasn't used")
        case .marketMismatch(_, let found): return L("Wrong ID: this plug-in list's ID is \"\(found)\"")
        case .unsupportedSchema: return L("This plug-in list's format isn't known. Please update the app")
        case .invalidIndex: return L("The plug-in list has errors, so it wasn't used")
        case .sizeMismatch, .hashMismatch: return L("The downloaded file isn't the one the plug-in list describes, so it wasn't installed")
        case .allMirrorsFailed(let errors):
            guard let last = errors.last else { return L("Couldn't download the package") }
            return L("Couldn't download the package: \(last.marketText)")
        case .revoked: return L("The plug-in list has withdrawn this version")
        case .unsafePath, .unsupportedEntry, .duplicateEntry, .tooManyEntries, .malformedArchive: return L("The package breaks the rules, so it wasn't installed")
        case .archiveTooLarge, .responseTooLarge: return L("The file is too large, so it wasn't used")
        case .invalidURL, .noBundleURLs: return L("The download address in the plug-in list is wrong")
        case .invalidPrivateKey, .invalidRegistryEntry, .fileSystem: return error.localizedDescription
        }
    }
}
