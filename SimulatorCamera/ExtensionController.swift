//
//  ExtensionController.swift
//  SimulatorCamera
//
//  Owns the OSSystemExtensionRequest lifecycle. The container app loads
//  this on launch and exposes activation state to the UI. The user clicks
//  Activate, the system prompts them to allow in System Settings, then
//  the extension daemon starts and registers the virtual camera.
//

import Foundation
import Observation
import OSLog
import SystemExtensions

private let extensionBundleIdentifier = "com.dautov.SimulatorCamera.Extension"

@Observable
@MainActor
final class ExtensionController: NSObject {

    enum State: Equatable {
        case unknown
        case checking
        case inactive            // installed, not yet activated
        case activating          // OS request in flight
        case awaitingApproval    // user needs to click Allow in System Settings
        case active              // running, virtual camera available
        case deactivating
        case error(String)
    }

    private(set) var state: State = .unknown
    private(set) var lastMessage: String = ""

    private let log = Logger(subsystem: "com.dautov.SimulatorCamera", category: "extension")

    override init() {
        super.init()
        // No automatic check on init. The UI calls .check() once it's on screen
        // so we don't fire OS requests during SwiftUI's @State materialization.
    }

    func activate() {
        state = .activating
        lastMessage = "Requesting activation…"
        log.info("activating extension \(extensionBundleIdentifier, privacy: .public)")

        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: extensionBundleIdentifier,
            queue: .main
        )
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
        log.info("submitted activation request for \(extensionBundleIdentifier, privacy: .public)")
    }

    func markActive() {
        self.state = .active
        self.lastMessage = "Extension is active and responding."
    }

    func markInactive() {
        if self.state == .active || self.state == .unknown {
            self.state = .inactive
            self.lastMessage = "Extension is not responding."
        }
    }

    func deactivate() {
        state = .deactivating
        lastMessage = "Requesting deactivation..."
        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: extensionBundleIdentifier,
            queue: .main
        )
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
        log.info("submitted deactivation request")
    }
}

// MARK: - OSSystemExtensionRequestDelegate

extension ExtensionController: OSSystemExtensionRequestDelegate {

    nonisolated func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        // Replace older with newer version automatically.
        return .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in
            self.state = .awaitingApproval
            self.lastMessage = "Open System Settings → Privacy & Security → click Allow for SimulatorCamera."
        }
    }

    nonisolated func request(
        _ request: OSSystemExtensionRequest,
        didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        Task { @MainActor in
            switch result {
            case .completed:
                self.state = .active
                self.lastMessage = "Extension active. The virtual camera is now available in AVFoundation."
            case .willCompleteAfterReboot:
                self.state = .awaitingApproval
                self.lastMessage = "Activation queued. Reboot to finalize."
            @unknown default:
                self.state = .error("Unexpected activation result.")
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let nsErr = error as NSError
        // Dump the REAL error code + userInfo to a file so we can see what
        // the framework actually returns vs. its misleading localized message.
        // OSSystemExtensionErrorDomain has these codes:
        //  1 OSSystemExtensionErrorUnknown
        //  2 OSSystemExtensionErrorMissingEntitlement
        //  3 OSSystemExtensionErrorUnsupportedParentBundleLocation
        //  4 OSSystemExtensionErrorExtensionNotFound
        //  5 OSSystemExtensionErrorExtensionMissingIdentifier
        //  6 OSSystemExtensionErrorDuplicateExtensionIdentifer
        //  7 OSSystemExtensionErrorUnknownExtensionCategory
        //  8 OSSystemExtensionErrorCodeSignatureInvalid
        //  9 OSSystemExtensionErrorValidationFailed
        // 10 OSSystemExtensionErrorForbiddenBySystemPolicy
        // 11 OSSystemExtensionErrorRequestCanceled
        // 12 OSSystemExtensionErrorRequestSuperseded
        // 13 OSSystemExtensionErrorAuthorizationRequired
        var dump = "=== didFailWithError ===\n"
        dump += "Domain: \(nsErr.domain)\n"
        dump += "Code:   \(nsErr.code)\n"
        dump += "Description: \(nsErr.localizedDescription)\n"
        dump += "FailureReason: \(nsErr.localizedFailureReason ?? "(nil)")\n"
        dump += "RecoverySuggestion: \(nsErr.localizedRecoverySuggestion ?? "(nil)")\n"
        for (k, v) in nsErr.userInfo {
            dump += "  userInfo[\(k)] = \(v)\n"
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError {
            dump += "Underlying: \(underlying.domain) code=\(underlying.code)\n"
            dump += "  desc: \(underlying.localizedDescription)\n"
            for (k, v) in underlying.userInfo {
                dump += "  underlying.userInfo[\(k)] = \(v)\n"
            }
        }
        dump += "=== end didFailWithError ===\n"
        let logFile = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/SimulatorCamera/activate-error.txt")
        try? dump.write(toFile: logFile, atomically: true, encoding: .utf8)
        Task { @MainActor in
            self.state = .error(error.localizedDescription)
            self.lastMessage = "Activation failed (code \(nsErr.code)): \(error.localizedDescription)\nFull error logged to \(logFile)"
            self.log.error("activation failed: domain=\(nsErr.domain, privacy: .public) code=\(nsErr.code, privacy: .public) desc=\(nsErr.localizedDescription, privacy: .public)")
        }
    }
}
