//
//  AppDelegate.swift
//  AMRMac
//
//  Application Delegate for AMR — Audio & Music Remote macOS Server
//

import AppKit
import Foundation
import Network

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, WebSocketServerDelegate {
    public func applicationDidFinishLaunching(_ notification: Notification) {
        // 0a. Guarantee strictly one active AMR daemon per user session before opening logs, sockets, or CoreAudio taps
        AMRSingleInstanceGuard.shared.enforceSingleInstanceOrExit()
        AMRSingleInstanceGuard.shared.installActivationObserverOnPrimaryInstance()

        // 0b. Initialize Persistent Diagnostic File Logger (if enabled in Settings)
        DiagnosticLogger.shared.setupAtLaunch()

        NSLog("[AppDelegate] Starting AMR — Audio & Music Remote (100%% Pure Swift Server)...")

        // 1. Setup Menu Bar UI
        MenuManager.shared.setup()

        // 2. Start network and system services immediately so clients never wait on ANE warmup,
        //    and preload Neural Engine / NL 512-D / Vision weights asynchronously in the background after cold-launch settles.
        startNetworkAndSystemServices()

        if NativeMusicCuratorService.shared.isEnabled {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6.0) {
                NSLog("[AppDelegate] 🧠 AI functions enabled — warming up model weights in background...")
                NativeMusicCuratorService.shared.preloadModelWeightsSynchronously()
            }
        }
    }

    private func startNetworkAndSystemServices() {
        // 1b. Proactively request all required macOS TCC permissions (Automation for Music.app,
        //     Media & Apple Music Library, and System Audio Process Tap) right at launch so headless
        //     Mac mini setups never stall on unseen TCC dialogs later when controlled from a phone.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.8) {
            SystemPermissionsManager.shared.runLaunchPreflightAsync()
        }

        // 2. Check and enforce 100% volume in Music.app off the main thread if volume lock is enabled
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
            PlaybackTransportController.shared.checkAndEnforceVolumeLock()
        }

        // 3. Setup WebSocket server delegate & start server
        WebSocketServer.shared.delegate = self
        let started = WebSocketServer.shared.start(port: 8080)
        if !started {
            NSLog("[AppDelegate] Warning: Could not start WebSocket server on port 8080")
        }

        // 4. Start UPnP / DLNA MediaRenderer Server & SSDP Discovery (if enabled)
        let upnpStarted = UPnPMediaRendererServer.shared.startIfEnabled(port: 8090)
        if upnpStarted {
            NSLog("[AppDelegate] 📻 UPnP MediaRenderer & SSDP active on port 8090.")
        }

        // 5. Start Bit-Perfect Unified Log Monitoring & CoreAudio Listeners
        BitPerfectLogMonitor.shared.start()
        BitPerfectLogMonitor.shared.addFormatChangedObserver(id: "AppDelegate") { _, _, _ in
            Task { @MainActor in
                MenuManager.shared.updateMenuState()
            }
        }

        CoreAudioDeviceManager.shared.addDevicesChangedObserver(id: "AppDelegate") { _ in
            Task { @MainActor in
                MenuManager.shared.updateMenuState()
            }
        }
        CoreAudioDeviceManager.shared.addSampleRateChangedObserver(id: "AppDelegate") { _, _ in
            Task { @MainActor in
                MenuManager.shared.updateMenuState()
            }
        }

        // 6. Observe System Sleep / Wake to restore network listeners & multicast discovery
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            NSLog("[AppDelegate] ☀️ System woke from sleep. Restoring SSDP multicast and UPnP...")
            if UPnPMediaRendererServer.shared.isEnabled {
                SSDPService.shared.restart()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                    UPnPMediaRendererServer.shared.notifySubscribers(force: true)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                DLNADiscoveryManager.shared.startIfEnabled()
                ExternalAmpTCPController.shared.startIfActive()
                CloudSettingsSyncService.shared.syncIfEnabled(reason: "wake")
                SoftwareUpdateService.shared.checkOnWakeIfStale()
                if AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough {
                    Task(priority: .userInitiated) {
                        _ = await AudioEngineController.shared.startOrReconfigurePipeline()
                        await MainActor.run {
                            MenuManager.shared.updateMenuState()
                        }
                    }
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.2) {
                WebSocketServer.shared.broadcastStatus(includeQueue: true)
            }
        }

        // 7. Start Music.app Lifecycle Watchdog & Fault Tolerance Monitor
        MusicAppProvider.shared.addMusicAppLaunchedObserver {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5) {
                if BitPerfectLogMonitor.shared.isEnabled {
                    BitPerfectLogMonitor.shared.syncMusicAppSmartTransitions(forBitPerfectEnabled: true)
                }
                if BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled {
                    BitPerfectLogMonitor.shared.syncMusicAppStereoMasterPreferences(enabled: true)
                }
            }
        }
        MusicAppLifecycleManager.shared.startWatchdog()

        // 8. Start DLNA Discovery Manager if enabled
        DLNADiscoveryManager.shared.startIfEnabled()

        // 9. Start External Amplifier TCP Socket Controller if active
        ExternalAmpTCPController.shared.onStateChanged = {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            UPnPMediaRendererServer.shared.notifySubscribers()
            DispatchQueue.main.async {
                SettingsWindow.refreshAmpStatusIfVisible()
            }
        }
        ExternalAmpTCPController.shared.startIfActive()

        // 10. Always restore any orphaned virtual bridge output or residual UAC2 hardware mute / Non-Mixable format FIRST,
        //     then start Hybrid DSP Engine (`DSD DoP` / `HQ NOS PCM`) or Local Passthrough Pre-DSP.
        AMRHiResBridgeManager.shared.recoverOrphanedVirtualOutputOnLaunch()
        let persistedDSP = AudioEngineController.shared.currentConfigurationSnapshot()
        let willStartDSPPipeline = (persistedDSP.mode != .bitPerfectPassthrough)
        CoreAudioDeviceManager.shared.sanitizeDefaultOutputDeviceOnLaunch(
            startingDSPPipelineImmediately: willStartDSPPipeline
        )
        if willStartDSPPipeline {
            Task(priority: .userInitiated) {
                _ = await AudioEngineController.shared.startOrReconfigurePipeline()
                await MainActor.run {
                    MenuManager.shared.updateMenuState()
                }
            }
        } else {
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
        }

        // 11. Start Cloud Sync for DSP Presets & Track Normalization (if enabled by user)
        CloudSettingsSyncService.shared.onStatusChanged = {
            DispatchQueue.main.async {
                SettingsWindow.refreshCloudSyncStatusIfVisible()
            }
        }
        CloudSettingsSyncService.shared.startIfEnabled()

        // 12. Start Headless-Safe Software Update Service (GitHub Releases OTA)
        SoftwareUpdateService.shared.onStateChanged = { payload in
            WebSocketServer.shared.broadcastEvent(name: "software_update_status", data: payload)
            DispatchQueue.main.async {
                SettingsWindow.refreshSoftwareUpdateIfVisible()
                MenuManager.shared.updateMenuState()
            }
        }
        SoftwareUpdateService.shared.startPeriodicChecksIfNeeded()

        NSLog("[AppDelegate] AMR — Audio & Music Remote initialized successfully.")
    }

    public func applicationWillTerminate(_ notification: Notification) {
        NSLog("[AppDelegate] Terminating AMR — Audio & Music Remote...")
        // Release Exclusive Hog Mode and restore physical DefaultOutputDevice FIRST (never wait behind AppleScript IPC!)
        let sema = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await AudioEngineController.shared.stopPipeline(restartTapAfterStop: false)
            sema.signal()
        }
        _ = sema.wait(timeout: .now() + 2.2)
        CoreAudioDeviceManager.shared.forceReleaseMutingGuardForTermination()
        AMRHiResBridgeManager.shared.disengageFromHogDSP()
        ExternalAmpTCPController.shared.disconnectForAppTermination()
        CloudSettingsSyncService.shared.stopMonitoring()
        MusicAppLifecycleManager.shared.stopWatchdog()
        BitPerfectLogMonitor.shared.flushTrackFormatCacheToDisk()
        BitPerfectLogMonitor.shared.stop()
        DLNADiscoveryManager.shared.stop()
        SSDPService.shared.stop()
        UPnPMediaRendererServer.shared.stop()
        WebSocketServer.shared.stop()
        AMRSingleInstanceGuard.shared.releaseForTermination()
    }

    // MARK: - WebSocketServerDelegate

    nonisolated public func webSocketServer(_ server: WebSocketServer, didUpdateClientCount count: Int) {
        DispatchQueue.main.async {
            MenuManager.shared.updateClientCount(count)
        }
    }

    nonisolated public func webSocketServer(_ server: WebSocketServer, didChangeState state: NWListener.State) {
        NSLog("[AppDelegate] WebSocket listener state changed to: \(state)")
    }
}
