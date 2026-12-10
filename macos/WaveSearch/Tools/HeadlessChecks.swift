import Foundation

/// One executable for the headless checks that compile the app sources, so
/// `scripts/build-swift-checks.sh` builds them once. The first argument names
/// the check; the rest are that check's flags.
@main
enum HeadlessChecks {
    @MainActor static func main() async throws {
        switch CommandLine.arguments.dropFirst().first {
        case "lifecycle": try await AppStoreLifecycleCheck.main()
        case "clap-installer": try await CLAPInstallerCheck.main()
        case "library-watching": try await LibraryWatchCheck.main()
        case "preview-inspection": try await PreviewInspectionCheck.main()
        default:
            FileHandle.standardError.write(Data("usage: checks lifecycle|clap-installer|library-watching|preview-inspection [flags]\n".utf8))
            exit(64)
        }
    }
}
