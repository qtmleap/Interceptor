//
//  PacketTunnelProvider.swift
//  packet-tunnel
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import AutomationCore
import Mudmouth
import MudmouthHTTPHooks
import NetworkExtension
import SwiftData
import SwiftyLogger

class PacketTunnelProvider: NEPacketTunnelProvider {
    private var consentMonitor: Timer?
    private var authorizationMonitor: TunnelAuthorizationMonitor?
    @MainActor private var pluginProcessor: HTTPPluginProcessor?
    #if DEBUG
    @MainActor private var outboundProbe: HTTPPluginOutboundProbe?
    #endif
    private let lifecycle = TunnelLifecycle()

    /// どういうときに呼ばれるの、これ
    /// NOTE: startVPNTunnelが実行されたときのオプションがここで渡される
    /// - Parameter options: <#options description#>
    override func startTunnel(options: [String: NSObject]? = nil) async throws {
        // Issued synchronously before any suspension so a later stop/start invalidates it at once.
        let start = lifecycle.start { [self] ticket in try await runStart(ticket: ticket, options: options) }
        try await start.task.value
    }

    private func runStart(ticket: UUID, options: [String: NSObject]?) async throws {
        var startingProcessor: HTTPPluginProcessor?
        // Ends the proxy of this run, and no other, at any point of its start.
        let runHandle = MITM.makeRunHandle()
        #if DEBUG
        var startingProbe: HTTPPluginOutboundProbe?
        #endif
        do {
            try requireCurrent(ticket)
            // Previous starts and their observer callbacks finish before a new
            // global MITM instance can be installed by this serialized operation.
            await teardown(monitorID: nil)
            try requireCurrent(ticket)
            try CaptureAuthorization.requireConsent()
            // Fail closed before routing anything if the target list is missing or invalid.
            let hosts = try CaptureHostList.decodeTargets(from: options).map(\.host)
            // An unreadable history store only costs the recording; it is left for the app to recover.
            do {
                _ = try ModelContainer.openShared()
            } catch {
                SwiftyLogger.error("History store unavailable, proxying without recording: \(error)")
            }
            guard let activationURL = AutomationSharedConfiguration.activationURL() else { throw AutomationError.corruptStore }
            let activationStore = PluginActivationStore(fileURL: activationURL)
            // A corrupt grant file disables plugin processing. It is preserved for user recovery.
            let activation = try? await activationStore.snapshot()
            try requireCurrent(ticket)
            let lifecycle = lifecycle
            #if DEBUG
            let probe = HTTPPluginOutboundProbe.make(options: options, snapshot: activation, activationURL: activationURL,
                                                     isCurrent: { lifecycle.isCurrent(ticket) })
            startingProbe = probe
            let observer = probe?.observer
            #else
            let observer: HTTPPluginOutboundDispatcher.Observer? = nil
            #endif
            let pendingRevocations = PendingRevocationStore.shared
            // Created now, so that it has read the latest clear before the first outcome arrives on an event loop.
            _ = PluginExecutionDiagnosticsStore.shared
            let processor = activation.flatMap {
                $0.revisions.isEmpty ? nil : HTTPPluginProcessor(
                    store: activationStore, snapshot: $0,
                    hasCaptureConsent: { CaptureAuthorization.isGranted && lifecycle.isCurrent(ticket) },
                    outboundObserver: observer,
                    // While the list cannot be read or a write of it has failed, no plugin runs; only a listed one for good.
                    revocationStatus: { pendingRevocations.status(for: $0) },
                    revocationStamp: { pendingRevocations.permitStamp },
                    diagnostics: { PluginExecutionDiagnosticsStore.shared.record($0, $1) },
                )
            }
            startingProcessor = processor
            // Atomic with ticket validity: stop/newer start now shuts this processor down immediately.
            let shutdown: @Sendable () -> Void = { processor?.shutdown() }
            guard lifecycle.attach(ticket, shutdown: shutdown) else { throw CancellationError() }
            let installed = await MainActor.run {
                lifecycle.installIfCurrent(ticket) {
                    pluginProcessor = processor
                    #if DEBUG
                    outboundProbe = probe
                    #endif
                }
            }
            guard installed else { throw CancellationError() }
            // Before the proxy begins to start: from here on a stop, or a newer start, takes it down at once.
            guard lifecycle.attachProxy(ticket, run: runHandle) else { throw CancellationError() }
            try await lifecycle.startProxyThenSubmitSettings(
                ticket, run: runHandle, requireConsent: { try CaptureAuthorization.requireConsent() },
                startProxy: {
                    try await MITM.startTunnel(options: options, pluginProcessor: processor, runHandle: runHandle) { diagnostic in
                        PluginExecutionDiagnosticsStore.shared.record(
                            PluginDiagnosticSubject(host: diagnostic.host, pluginID: nil), PluginExecutionOutcome(diagnostic.kind),
                        )
                    }
                },
                submitSettings: { try await setTunnelNetworkSettings(CaptureHostList.tunnelSettings(hosts: hosts)) },
            )
            try requireCurrent(ticket)
            try CaptureAuthorization.requireConsent()
            let monitored = await MainActor.run {
                lifecycle.installIfCurrent(ticket) {
                    installMonitor(activation: activation, store: activationStore, id: ticket)
                }
            }
            guard monitored else { throw CancellationError() }
            #if DEBUG
            // Local readiness only (never lifecycle callbacks): startup fully succeeded; replies still check isCurrent.
            startingProbe?.markReady()
            #endif
        } catch {
            // Own failed startup is cleaned before the next serialized global operation runs.
            lifecycle.invalidate(ticket)
            startingProcessor?.shutdown()
            // The lifecycle has let go of the handle by now.
            await runHandle.stop()
            await teardown(monitorID: nil)
            #if DEBUG
            await finishFailedProbe(startingProbe, processor: startingProcessor)
            #endif
            try? await setTunnelNetworkSettings(nil)
            throw error
        }
    }

    #if DEBUG
    private func finishFailedProbe(_ probe: HTTPPluginOutboundProbe?, processor: HTTPPluginProcessor?) async {
        let timeout = lifecycle.budget(TunnelLifecycle.pluginDrainTimeout, reserving: TunnelLifecycle.flushReserve)
        // Apart from the cancellation of the start, as `teardown` is.
        await Task {
            let drained = await processor?.waitUntilStopped(timeout: timeout / .seconds(1)) ?? true
            _ = await probe?.finish(drained: drained)
        }.value
    }
    #endif

    private func requireCurrent(_ ticket: UUID) throws {
        guard lifecycle.isCurrent(ticket) else { throw CancellationError() }
    }

    @MainActor
    private func installMonitor(activation: PluginActivationSnapshot?, store activationStore: PluginActivationStore, id monitorID: UUID) {
        consentMonitor?.invalidate()
        authorizationMonitor = TunnelAuthorizationMonitor(admitted: activation, id: monitorID)
        consentMonitor = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, var monitor = self.authorizationMonitor else { return }
                let admission = monitor.begin(id: monitorID, consent: CaptureAuthorization.isGranted)
                self.authorizationMonitor = monitor
                if case let .stop(reason) = admission {
                    await self.stopForAuthorizationChange(reason, id: monitorID)
                    return
                }
                guard admission == .proceed else { return }
                let current = try? await activationStore.snapshot()
                guard var latest = self.authorizationMonitor, latest.id == monitorID else { return }
                let decision = latest.finish(current: current, consent: CaptureAuthorization.isGranted, id: monitorID)
                self.authorizationMonitor = latest
                guard case let .stop(reason) = decision else { return }
                await self.stopForAuthorizationChange(reason, id: monitorID)
            }
        }
    }

    @MainActor
    private func stopForAuthorizationChange(_ reason: TunnelAuthorizationMonitor.StopReason, id: UUID) async {
        guard authorizationMonitor?.id == id else { return }
        // Only the current ticket may stop; a stale monitor must not cancel a newer session.
        guard let stop = lifecycle.stop(expected: id, cleanup: { [self] in
            await teardown(monitorID: id)
            cancelTunnelWithError(reason)
        }) else { return }
        await stop.value
    }

    #if DEBUG
    /// Read-only identity query for the physical harness: answers only a fully started, still-current probe.
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        Task { @MainActor [weak self] in
            completionHandler?(HTTPPluginOutboundProbe.reply(request: messageData, probe: self?.outboundProbe))
        }
    }
    #endif

    override func stopTunnel(with reason: NEProviderStopReason) async {
        // Taken on entry: it covers a start that is still running as well as the cleanup.
        let deadline = ContinuousClock.now + TunnelLifecycle.stopBudget
        await lifecycle.stopAndWait(until: deadline, flushDiagnostics: Self.flushDiagnostics) { [self] in
            await teardown(monitorID: nil)
        }
    }

    /// A stop is waited for only so long, and the lock of the diagnostics may be held by a suspended app.
    private static func flushDiagnostics(timeout: Duration) {
        PluginExecutionDiagnosticsStore.shared.flush(timeout: timeout)
    }

    /// Runs serialized. `monitorID` nil clears any monitor (explicit stop). A stop cancels the start it interrupts, whose
    /// cleanup must still wait for its records and plugins, so this runs apart from the cancellation of the caller.
    private func teardown(monitorID: UUID?) async {
        await Task { await cleanUp(monitorID: monitorID) }.value
    }

    private func cleanUp(monitorID: UUID?) async {
        #if DEBUG
        let probe = await MainActor.run {
            let probe = outboundProbe
            outboundProbe = nil
            return probe
        }
        #endif
        let processor = await MainActor.run {
            if monitorID == nil || authorizationMonitor?.id == monitorID {
                authorizationMonitor = nil
                consentMonitor?.invalidate(); consentMonitor = nil
            }
            let processor = pluginProcessor
            processor?.shutdown()
            pluginProcessor = nil
            return processor
        }
        let drained = await lifecycle.cleanUp(
            stopProxy: { await MITM.stopTunnel() },
            drainPlugins: { await processor?.waitUntilStopped(timeout: $0) ?? true },
            flushDiagnostics: Self.flushDiagnostics,
        )
        #if DEBUG
        _ = await probe?.finish(drained: drained)
        #else
        _ = drained
        #endif
    }
}

private extension PluginExecutionOutcome {
    init(_ kind: HTTPHookDiagnostic.Kind) {
        switch kind {
            case .executed: self = .executed
            case .failed: self = .failed
            case .timedOut: self = .timedOut
            case .skippedCompressed: self = .skippedCompressed
            case .skippedBodyTooLarge: self = .skippedBodyTooLarge
            case .skippedNonJSON: self = .skippedNonJSON
            case .rejectedBusy: self = .rejectedBusy
        }
    }
}
