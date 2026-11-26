import CohortUI
import SwiftUI

@main
struct CohortApp: App {
    @State private var model = AppModel.live()

    var body: some Scene {
        Window("Cohort", id: "main") {
            RootView()
                .environment(model)
                .task {
                    #if COHORT_DEV_SEED
                    await model.seedFromDevFileIfNeeded()
                    #endif
                    model.start()
                }
        }
        .defaultSize(width: 1180, height: 760)
        .windowToolbarStyle(.unified)
        .commands { CohortCommands(model: model) }
    }
}
