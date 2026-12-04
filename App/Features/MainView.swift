import Combine
import SwiftUI

struct MainView: View {
    @EnvironmentObject var appState: AppState
    @Environment(PlayerPublisher.self) var player
    @Environment(Router.self) var router: Router
    @Environment(AppSync.self) var appSync: AppSync

    var body: some View {
        Group {
            if appState.registred || ProcessInfo.processInfo.arguments.contains("-skipLogin") {
                mainView
            } else {
                RegistrationView()
            }
        }
        .alert(
            "Error",
            isPresented: Binding(
                get: { appSync.lastFetchError != nil },
                set: { if !$0 { appSync.lastFetchError = nil } }
            )
        ) {
            Button("Ok", role: .cancel) {}
        } message: {
            Text(appSync.lastFetchError ?? "")
        }
    }

    #if os(iOS)
        var mainView: some View {
            ZStack {
                GeometryReader { geometry in
                    @Bindable var router = router
                    TabView {
                        NavigationStack(path: $router.path) {
                            EntriesView()
                                .appRouting()
                        }
                        .tabItem {
                            Label("Entries", systemImage: "book")
                        }

                        NavigationStack(path: $router.tagsPath) {
                            TagsListView()
                                .appRouting()
                        }
                        .tabItem {
                            Label("Tags", systemImage: "tag")
                        }
                    }
                    if player.showPlayer {
                        PlayerView()
                            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topTrailing)
                            .transition(.move(edge: .trailing))
                            .offset(x: 0, y: 60)
                    }
                }
            }
        }
    #endif

    #if os(macOS)
        var mainView: some View {
            NavigationSplitView {
                EntriesView()
                    .appRouting()
            } detail: {
                Text("Choose one entry")
            }.toolbar {
                ToolbarItem {
                    RefreshButton()
                }
            }
        }
    #endif
}

#if DEBUG
    struct MainView_Previews: PreviewProvider {
        static var previews: some View {
            Text("nothing")
        }
    }
#endif
