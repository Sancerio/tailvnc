import SwiftUI

struct ContentView: View {
    @StateObject private var session: RemoteSessionModel
    @StateObject private var store = ComputerStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let session = RemoteSessionModel()
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-remote") {
            session.prepareUITestSession()
        }
#endif
        _session = StateObject(wrappedValue: session)
    }

    var body: some View {
        Group {
            if session.isSessionVisible {
                RemoteDesktopView(session: session)
            } else {
                ComputersView(session: session, store: store)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: session.enterBackground()
            case .active: session.enterForeground()
            default: break
            }
        }
    }
}
