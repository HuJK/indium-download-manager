import DMCore
import DMWeb
import Foundation

extension Bridge {
    /// The app's sign-in window (App/UI/LoginView.swift): the address and the lock are drawn by the app, the page is the real
    /// site, in the plug-in's own website data. It closes by itself once the cookie the plug-in named appears or changes.
    func signIn(_ request: LoginRequest, isAbove: Bool = false) {
        let session = LoginSession(model, request)
        var page: FormPage!
        func leave() { places.close(page.id) }
        func succeed(known: Bool) {
            session.stop()
            model.accountSignedIn(request.plugin, request.account, known: known)
            request.onSignedIn?()
            leave()
        }
        session.onSignedIn = { succeed(known: true) }
        page = FormPage(gone: { [model] in
            session.stop()
            Task { await model.refreshAccounts(request.plugin) }
        }) {
            var form = Form(request.account.title.map { L("Sign In to \($0)") } ?? L("Sign In to \"\(request.plugin.manifest.name)\""), leading: Action(L("Cancel")) { leave() }, bar: [
                // Signed in if the cookie is there (or the plug-in declared none to watch).
                Action(L("Done"), isBold: true) {
                    Task {
                        switch await session.check() {
                        case true?: succeed(known: true)
                        case nil: succeed(known: false)
                        case false?: leave()
                        }
                    }
                },
            ])
            form.web = WebPart(page: (session.pages.last as? WebViewPage)?.number, host: session.url?.host ?? "", isSecure: session.isSecure, isLoading: session.isLoading, progress: session.progress,
                               action: session.pages.count > 1 ? Action(L("Close Window")) { session.closeTop() } : nil)
            return form
        }
        places.open(page, above: isAbove)
        Task { await session.start() }
    }
}
