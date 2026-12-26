//
//  main.swift
//  AMRMac
//
//  Entry point for AMR — Audio & Music Remote pure Swift daemon
//

import AppKit

@main
public struct AudioMusicRemoteApp {
    private static var strongDelegate: AppDelegate?

    public static func main() {
        AMRSingleInstanceGuard.shared.enforceSingleInstanceOrExit()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        self.strongDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
