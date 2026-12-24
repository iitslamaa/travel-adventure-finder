import SwiftUI
import Combine

/// One in-flight revalidation per page and identity. Both automatic and manual
/// requests await the same work, so the native refresh indicator stays truthful.
@MainActor
final class PageRefreshCoordinator: ObservableObject {
    @Published private(set) var isRefreshing = false
    private var flight: (id: UUID, scope: String, task: Task<Void, Never>)?

    func run(scope: String, action: @escaping @MainActor () async -> Void) async {
        if let flight, flight.scope == scope {
            await flight.task.value
            return
        }
        flight?.task.cancel()
        let id = UUID()
        let task = Task { await action() }
        flight = (id, scope, task)
        isRefreshing = true
        await task.value
        if flight?.id == id {
            flight = nil
            isRefreshing = false
        }
    }
}

private struct PageRefreshModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var coordinator = PageRefreshCoordinator()
    let scope: String
    let showsButton: Bool
    let page: String
    let action: @MainActor () async -> Void

    func body(content: Content) -> some View {
        content
            .scrollBounceBehavior(.always, axes: .vertical)
            .refreshable {
                await revalidate(reason: "pull")
            }
            .overlay(alignment: .topTrailing) {
                if showsButton {
                    Button {
                        Task { await revalidate(reason: "button") }
                    } label: {
                        Group {
                            if coordinator.isRefreshing {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 17, weight: .semibold))
                            }
                        }
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(coordinator.isRefreshing)
                    .accessibilityLabel(Text("common.refresh"))
                    .padding(.trailing, 16)
                    .padding(.top, 12)
                }
            }
            .task(id: scenePhase == .active ? scope : nil) {
                guard scenePhase == .active else { return }
                // Allows the already-rendered cache to appear before network work.
                await Task.yield()
                guard !Task.isCancelled else { return }
                await revalidate(reason: "appearance/foreground")
            }
    }

    private func revalidate(reason: String) async {
        await coordinator.run(scope: scope) {
            #if DEBUG
            print("[PageRefresh] start \(page) trigger=\(reason)")
            defer { print("[PageRefresh] finish \(page) trigger=\(reason)") }
            #endif
            await action()
        }
    }
}

extension View {
    /// Attach once to a server-backed page, not individual rows or nested forms.
    /// The action must revalidate the server and preserve cached content on error.
    func pageRefresh(scope: String = "", showsButton: Bool = false, file: String = #fileID, line: UInt = #line, action: @escaping @MainActor () async -> Void) -> some View {
        modifier(PageRefreshModifier(scope: scope, showsButton: showsButton, page: "\(file):\(line)", action: action))
    }
}
