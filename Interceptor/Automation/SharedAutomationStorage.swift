import AutomationCore
import Foundation

/// The parts of the automation that live in the App Group container, built once it can be reached.
struct SharedAutomationStorage {
    let activationStore: PluginActivationStore
    let installationCoordinator: any InstallationCoordinating

    init(catalogURL: URL, activationURL: URL) {
        activationStore = PluginActivationStore(fileURL: activationURL, catalogURL: catalogURL)
        installationCoordinator = InstallationCoordinator(catalogURL: catalogURL, activationURL: activationURL)
    }
}
