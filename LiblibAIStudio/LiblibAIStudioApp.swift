import SwiftUI

@main
struct LiblibAIStudioApp: App {
    var body: some Scene {
        WindowGroup {
            WebHostView()
                .ignoresSafeArea(.container, edges: .bottom)
                .preferredColorScheme(.light)
        }
    }
}
