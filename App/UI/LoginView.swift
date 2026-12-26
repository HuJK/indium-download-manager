import SwiftUI
import DMCore
import DMWeb

/// The app's login window (plan section 1.7): the address and lock are drawn by the app, the page is
/// the real site, in the plugin's own website data. It closes by itself once the cookie the plugin
/// declared (`doneWhenCookie`) appears or changes. No plugin script runs here: the user types passwords.
struct LoginView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeWindow) private var closeWindow
    let request: LoginRequest
    @State private var session: LoginSession?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let session {
                    addressBar(session)
                    if session.isLoading {
                        ProgressView(value: session.progress).progressViewStyle(.linear)
                    } else {
                        Divider()
                    }
                    if let page = session.pages.last {
                        WebViewHolder(page: page).id(ObjectIdentifier(page))
                    }
                } else {
                    Spacer()
                }
            }
            .navigationTitle(request.account.title.map { "Sign In to \($0)" } ?? "Sign In to \"\(request.plugin.manifest.name)\"")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { close() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { Task { await finishByHand() } }
                }
            }
        }
        .task {
            guard session == nil else { return }
            let session = LoginSession(model, request)
            session.onSignedIn = { succeed(known: true) }
            self.session = session
            await session.start()
        }
        .interactiveDismissDisabled(session?.pages.count ?? 0 > 1)
        // Closed with the window's own button.
        .onDisappear {
            guard closeWindow != nil else { return }
            session?.stop()
            Task { await model.refreshAccounts(request.plugin) }
        }
    }

    private func addressBar(_ session: LoginSession) -> some View {
        HStack(spacing: 6) {
            Image(systemName: session.isSecure ? "lock.fill" : "exclamationmark.triangle")
                .foregroundStyle(session.isSecure ? Color.secondary : Color.orange)
            Text(session.url?.host ?? "")
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if session.pages.count > 1 {
                Button("Close Window") { session.closeTop() }.font(.callout)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.raised)
    }

    /// The user pressed "Done": signed in if the cookie is there (or the plugin declared none to watch).
    private func finishByHand() async {
        guard let session else { return close() }
        switch await session.check() {
        case true?: succeed(known: true)
        case nil: succeed(known: false)
        case false?: close()
        }
    }

    private func succeed(known: Bool) {
        session?.stop()
        model.accountSignedIn(request.plugin, request.account, known: known)
        request.onSignedIn?()
        leave()
    }

    private func close() {
        session?.stop()
        Task { await model.refreshAccounts(request.plugin) }
        leave()
    }

    private func leave() {
        if let closeWindow { closeWindow() } else { dismiss() }
    }
}
