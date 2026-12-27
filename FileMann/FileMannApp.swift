import SwiftUI
import UIKit

final class FileMannAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions:
            [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        ArchiveBackgroundTaskScheduler.registerHandlers()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        WebDAVBackgroundUploadManager.shared.setBackgroundCompletionHandler(
            identifier: identifier,
            completionHandler: {
                // A background URLSession callback might be the only
                // reason iOS has relaunched us without a visible scene.
                Task { @MainActor in
                    _ = await ArchiveBackgroundTaskScheduler.runOnce(
                        reason: .session
                    )
                    completionHandler()
                }
            }
        )
    }
}

@main
struct FileMannApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(FileMannAppDelegate.self)
    private var appDelegate

    @StateObject private var viewModel: ArchiveViewModel
    @StateObject private var updater = FileMannUpdateController()

    init() {
        UITestBootstrap.applyIfNeeded()
        _viewModel = StateObject(
            wrappedValue: ArchiveViewModel()
        )
    }

    var body: some Scene {
        WindowGroup {
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["FILEMANN_LIVE_UI_TEST"] == "1" {
                LivePhotoSimulatorCheck()
            } else {
                applicationView
            }
            #else
            applicationView
            #endif
        }
    }

    private var applicationView: some View {
            ContentView()
                .environmentObject(viewModel)
                .environmentObject(updater)
                .preferredColorScheme(.dark)
                .onAppear {
                    _ = try? FileMannShared.inboxDirectory()
                    viewModel.startShareInbox()
                    viewModel.resumeOnForegroundIfNeeded()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        viewModel.startShareInbox()
                        viewModel.resumeOnForegroundIfNeeded()
                        Task { await updater.checkAutomatically() }
                    } else if phase == .background {
                        viewModel.stopShareInbox()
                        ArchiveBackgroundTaskScheduler.scheduleIfNeeded()
                    }
                }
                .task {
                    await FileMannCacheManager.shared
                        .prepareAtLaunch()
                    viewModel.syncConfigCenter(silent: true)
                }
                .task {
                    if scenePhase == .active {
                        await updater.checkAutomatically()
                    }
                }
    }
}
