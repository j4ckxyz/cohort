import CohortUI
import SwiftUI

@main
struct CohortApp: App {
    @State private var model: AppModel
    /// Created at launch so Sparkle can schedule its background checks.
    private let updater: Updater

    init() {
        let updater = Updater()
        let model = AppModel.live()
        model.updater = updater
        model.notifier = SystemNotifier { [weak model] in model?.selection = $0 }
        self.updater = updater
        _model = State(initialValue: model)
    }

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
