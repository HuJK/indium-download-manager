import DMCore
import Foundation

/// Something the app has in it: its name, what it is and its license, and the file with the text (`Licenses/` of the app's files).
typealias License = (name: String, summary: String, file: String)

@MainActor
extension RowsProgram {
    /// - Parameter all: of what this program has in it.
    func licensesPage(_ all: [License]) -> FormPage {
        var page: FormPage!
        page = FormPage { [unowned self] in
            Form(L("Open Source Licenses")) {
                Group {
                    all.map { license in
                        Row.link(license.name, detail: license.summary) {
                            let file = self.licenseText(license.file)
                            self.places.push(FormPage { Form(license.name).with { $0.file = file?.nativePath ?? "" } }, over: page.id)
                        }
                    }
                }
            }
        }
        return page
    }

    /// (Not of `Bundle.app`: on the desktop that is one language's texts.)
    func licenseText(_ name: String) -> URL? { model.platform.resources?.appendingPathComponent("Licenses/\(name).txt") }
}
