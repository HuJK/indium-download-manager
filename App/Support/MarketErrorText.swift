import DMMarket
import Foundation

extension Error {
    /// What the app says: DMMarket's own texts are English, for `market-tool` and logs.
    var marketText: String {
        switch self as? SourceAddressError {
        case .keyNeeded: return "這份清單沒有附上公鑰，請向經營者要，填在下面"
        case .notADirectory: return "這個網址不是插件的更新源"
        case nil: break
        }
        guard let error = self as? MarketError else { return localizedDescription }
        switch error {
        case .httpStatus(_, 404): return "找不到插件清單（HTTP 404），可能還沒上線或已經搬走"
        case .httpStatus(_, let status): return "插件清單的網站回應錯誤（HTTP \(status)），晚一點再試"
        case .network(_, let message): return "連不上插件清單的網站：\(message)"
        case .invalidPublicKey: return "插件清單的公鑰格式不對"
        case .malformedSignature, .signatureMismatch: return "插件清單的簽章不對，沒有採用。清單可能被改過，或公鑰填錯了"
        case .expired: return "插件清單太久沒有更新，已經過期，沒有採用"
        case .rollback: return "伺服器給的插件清單比上次看到的舊，沒有採用"
        case .marketMismatch(_, let found): return "ID 不對：這份插件清單的 ID 是「\(found)」"
        case .unsupportedSchema: return "看不懂這份插件清單的格式，請更新 App"
        case .invalidIndex: return "插件清單的內容有錯，沒有採用"
        case .sizeMismatch, .hashMismatch: return "下載到的檔案和插件清單寫的不一樣，沒有安裝"
        case .allMirrorsFailed(let errors):
            guard let last = errors.last else { return "下載不到插件包" }
            return "下載不到插件包：\(last.marketText)"
        case .revoked: return "插件清單已經撤下這個版本"
        case .unsafePath, .unsupportedEntry, .duplicateEntry, .tooManyEntries, .malformedArchive: return "插件包的內容不合規定，沒有安裝"
        case .archiveTooLarge, .responseTooLarge: return "檔案太大，沒有採用"
        case .invalidURL, .noBundleURLs: return "插件清單裡的下載網址不對"
        case .invalidPrivateKey, .invalidRegistryEntry, .fileSystem: return error.localizedDescription
        }
    }
}
