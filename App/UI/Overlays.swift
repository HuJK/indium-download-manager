import DMCore
import SwiftUI

extension View {
    /// The app's short messages at the bottom.
    func banner(offset: CGFloat) -> some View { modifier(BannerOverlay(offset: offset)) }

    /// The new-task window, when `Overlay.newTask` asks for it and this view is the one on top; in
    /// the full build, a side-loaded userscript's install window too (`Overlay.userscriptInstall`).
    func newTaskSheet(active: Bool) -> some View {
        #if STORE_BUILD
        modifier(NewTaskSheet(active: active))
        #else
        modifier(NewTaskSheet(active: active)).modifier(UserscriptInstallSheet(active: active))
        #endif
    }
}

private struct BannerOverlay: ViewModifier {
    @Environment(Overlay.self) private var overlay
    let offset: CGFloat

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let banner = overlay.banner {
                    Text(banner)
                        .font(.callout)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .contentShape(Capsule())
                        .onTapGesture { if overlay.bannerTappable { overlay.tapBanner() } }
                        .accessibilityAddTraits(overlay.bannerTappable ? .isButton : [])
                        .padding(.bottom, offset)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: overlay.banner)
    }
}

#if !STORE_BUILD
private struct UserscriptInstallSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(Overlay.self) private var overlay
    let active: Bool

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { active ? overlay.userscriptInstall : nil }, set: { overlay.userscriptInstall = $0 })) { request in
            UserscriptInstallView(request: request)
                .environment(model)
        }
    }
}
#endif

private struct NewTaskSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(Overlay.self) private var overlay
    let active: Bool

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { active ? overlay.newTask : nil }, set: { if $0 == nil { overlay.newTaskClosed() } }),
                      onDismiss: { overlay.openQueuedNewTask() }) { request in
            NewTaskView(request, model: model)
                .id(request.id)
                .environment(model)
                .onAppear { overlay.newTask(request.id, isVisible: true) }
                .onDisappear { overlay.newTask(request.id, isVisible: false) }
        }
    }
}

extension View {
    func asks(_ deletion: Binding<Deletion?>) -> some View {
        alert(deletion.wrappedValue?.title ?? "", isPresented: Binding(get: { deletion.wrappedValue != nil }, set: { if !$0 { deletion.wrappedValue = nil } }),
              presenting: deletion.wrappedValue) { deletion in
            Button(deletion.button, role: .destructive, action: deletion.action)
            Button("Cancel", role: .cancel) {}
        }
    }
}

extension View {
    /// What deletes a row: swiped from the trailing edge, or in the row's menu.
    /// Not `role: .destructive` when swiped: the row would go before the user confirmed.
    func deletes(_ title: LocalizedStringKey, _ icon: String = "trash", if canDelete: Bool = true, _ action: @escaping @MainActor () -> Void) -> some View {
        swipeActions(allowsFullSwipe: false) {
            if canDelete { Button(action: action) { Label(title, systemImage: icon) }.tint(.red).labelStyle(.iconOnly) }
        }
        .contextMenu { if canDelete { Button(role: .destructive, action: action) { Label(title, systemImage: icon) } } }
    }
}
