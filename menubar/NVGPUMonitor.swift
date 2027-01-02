import Cocoa
import CryptoKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import UniformTypeIdentifiers

private struct SteamWrapper: Equatable {
    let appPath: String
    let displayName: String
    let wineBin: String
    let wineserverBin: String
    let prefixPath: String
    let steamExe: String?
}

private struct SteamGame: Equatable {
    let appid: String
    let name: String
}

private struct GitHubReleaseInfo: Equatable {
    let tagName: String
    let version: String
    let title: String
    let notes: String
    let htmlURL: String
    let pkgName: String
    let pkgDownloadURL: URL
    let sha256DownloadURL: URL?
    let inlineSHA256: String?
}

final class NVGPUMonitorApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var mainMenu: NSMenu!
    private var pollTimer: Timer?
    private var updateTimer: Timer?

    private let statusHeaderItem = NSMenuItem(title: "Checking eGPU status…", action: nil, keyEquivalent: "")
    private let hwDetailItem = NSMenuItem(title: "Hardware: —", action: nil, keyEquivalent: "")
    private let fwDetailItem = NSMenuItem(title: "Runtime: —", action: nil, keyEquivalent: "")

    private let launchSteamItem = NSMenuItem(title: "Launch Steam on eGPU", action: #selector(launchSteamOnEGPU), keyEquivalent: "")
    private let launchGameMenuItem = NSMenuItem(title: "Launch Game on eGPU", action: nil, keyEquivalent: "")
    private let launchGameSub = NSMenu()
    private let steamInstallMenuItem = NSMenuItem(title: "Steam Installation: Auto", action: nil, keyEquivalent: "")
    private let steamInstallSub = NSMenu()
    private let computeMenuItem = NSMenuItem(title: "Compute (PyTorch / CUDA 13)", action: nil, keyEquivalent: "")
    private let computeSub = NSMenu()
    private let computeStartStopItem = NSMenuItem(title: "Start Compute VM", action: #selector(toggleComputeVM), keyEquivalent: "")
    private let computeInitItem = NSMenuItem(title: "Initialize Python/PyTorch Compute Runtime…", action: #selector(initComputeRuntime), keyEquivalent: "")
    private let computeShellItem = NSMenuItem(title: "Open Compute Shell (Terminal)", action: #selector(openComputeShell), keyEquivalent: "")
    private let computeJupyterItem = NSMenuItem(title: "Launch JupyterLab (localhost:8888)", action: #selector(launchJupyterLab), keyEquivalent: "")
    private let computeComfyItem = NSMenuItem(title: "Launch ComfyUI (localhost:8188)", action: #selector(launchComfyUI), keyEquivalent: "")
    private let copyCudaEnvItem = NSMenuItem(title: "Copy CUDA 13 Shell Environment", action: #selector(copyCudaEnv), keyEquivalent: "")
    private let stopEgpuItem = NSMenuItem(title: "Stop eGPU Safely (SIGTERM)", action: #selector(stopEgpuSafely), keyEquivalent: "")
    private let setupFwItem = NSMenuItem(title: "Install / Update NVIDIA Runtime & Firmware…", action: #selector(setupFirmwareManual), keyEquivalent: "")
    private let checkUpdatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdatesManual), keyEquivalent: "")
    private let autoUpdateItem = NSMenuItem(title: "Automatic Updates", action: #selector(toggleAutoUpdate), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")

    private let upscaleMenuItem = NSMenuItem(title: "MetalFX Upscaling: Auto", action: nil, keyEquivalent: "")
    private let fgMenuItem = NSMenuItem(title: "Laptop Frame Generation: Auto", action: nil, keyEquivalent: "")
    private let hudMenuItem = NSMenuItem(title: "Performance Overlay (HUD): Off", action: nil, keyEquivalent: "")

    private var upscaleItems: [(String, NSMenuItem)] = []
    private var casItems: [(String, NSMenuItem)] = []
    private var fgItems: [(String, NSMenuItem)] = []
    private var hudItems: [(String, NSMenuItem)] = []

    private var detectedWrappers: [SteamWrapper] = []
    private var activeWrapper: SteamWrapper?
    private var activeGames: [SteamGame] = []

    private var settings: [String: String] = [
        "upscale": "auto",
        "cas": "auto",
        "framegen": "auto",
        "hud": "off",
        "auto_update": "on",
    ]

    private var isStartingSession = false
    private var isInstallingRuntime = false
    private var isCheckingOrInstallingUpdate = false
    private var didAttemptStartupSetup = false
    private var userInitiatedStop = false
    private var activeSessionProc: Process?

    private var availableUpdate: GitHubReleaseInfo?
    private var stagedUpdatePkgPath: String?
    private var stagedUpdateDirPath: String?
    private var stagedUpdateTag: String?
    private var skippedAutoPromptTag: String?

    private var rootPort: io_connect_t = 0
    private var notifyPortRef: IONotificationPortRef?
    private var notifierObject: io_object_t = 0

    private let nvgpuHome = "/Library/Application Support/NVGPU"
    private let nvgpuCli = "/usr/local/bin/nvgpu"
    private let kextInfoPlist = "/Library/Extensions/NVGPUDirect.kext/Contents/Info.plist"
    private let sessionLog = "/tmp/nvgpu_session.log"
    private let setupLog = "/tmp/nvgpu_setup.log"
    private let updateLog = "/tmp/nvgpu_update.log"
    private let computeSock = "/tmp/nvgpu_compute.sock"
    private let candidateLogs = [
        "/tmp/nvgpu_session.log",
        "/tmp/nvvm_compute.log",
        "/tmp/nvvm_vkd.log",
        "/tmp/sikarugir-rtx5070-nv-vm.log",
        "/tmp/nvgpu_broker.log",
        "/tmp/nvgpu_broker_sikarugir.log",
        "/tmp/nvgpu_setup.log",
        "/tmp/nvgpu_update.log",
    ]
    private let releaseAPIEndpoints = [
        "https://api.github.com/repos/roman01la/nvgpu-installer/releases/latest",
        "https://api.github.com/repos/roman01la/nvgpu-apple-kext/releases/latest",
    ]

    private enum StatusIconState: Hashable {
        case disconnected
        case ready
        case active
        case setupNeeded
        case installing
    }

    private var iconCache: [StatusIconState: NSImage] = [:]

    private let settingsPath = (NSHomeDirectory() as NSString).appendingPathComponent(".config/nvgpu/settings.conf")
    private let launchAgentPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/com.local.nvgpu.monitor.plist")
    private let cacheDirPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/com.local.nvgpu.monitor")
    private var updatedFromMarkerPath: String {
        return (cacheDirPath as NSString).appendingPathComponent("updated_from.txt")
    }

    private var currentAppVersion: String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            return v
        }
        return "1.3.0"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        loadSettings()
        refreshSteamDiscovery()
        setupMenu()
        registerSleepProtection()
        refreshStatus()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 21600.0, repeats: true) { [weak self] _ in
            self?.performBackgroundUpdateTick()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self = self else { return }
            self.handlePostUpdateBannerIfNeeded()
            self.triggerInitialRuntimeSetupIfNeeded()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        updateTimer?.invalidate()
        if let dir = stagedUpdateDirPath {
            try? FileManager.default.removeItem(atPath: dir)
        }
        if notifierObject != 0 {
            IODeregisterForSystemPower(&notifierObject)
            notifierObject = 0
        }
        if let port = notifyPortRef {
            IONotificationPortDestroy(port)
            notifyPortRef = nil
        }
        if rootPort != 0 {
            IOServiceClose(rootPort)
            rootPort = 0
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === mainMenu {
            loadSettings()
            refreshSteamDiscovery()
            syncSettingsMenuState()
            rebuildSteamMenus()
        }
    }

    // MARK: - Settings (~/.config/nvgpu/settings.conf)

    private func loadSettings() {
        var loaded: [String: String] = [
            "upscale": "auto",
            "cas": "auto",
            "framegen": "auto",
            "hud": "off",
            "auto_update": "on",
        ]
        if let text = try? String(contentsOfFile: settingsPath, encoding: .utf8) {
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                guard let eq = line.firstIndex(of: "=") else { continue }
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty && !val.isEmpty {
                    loaded[key] = val
                }
            }
        }
        settings = loaded
    }

    private func saveSettings() {
        let dir = (settingsPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var lines = [
            "# Live NVGPU display, frame-generation & update settings (hot-reloaded every ~500 ms)",
            "upscale=\(settings["upscale"] ?? "auto")",
            "cas=\(settings["cas"] ?? "auto")",
            "framegen=\(settings["framegen"] ?? "auto")",
            "hud=\(settings["hud"] ?? "off")",
            "auto_update=\(settings["auto_update"] ?? "on")",
        ]
        if let customApp = settings["steam_app"], !customApp.isEmpty {
            lines.append("steam_app=\(customApp)")
        }
        let body = lines.joined(separator: "\n") + "\n"
        try? body.write(toFile: settingsPath, atomically: true, encoding: .utf8)
        syncSettingsMenuState()
    }

    private func isAutoUpdateEnabled() -> Bool {
        let v = (settings["auto_update"] ?? "on").lowercased()
        return v != "off" && v != "0" && v != "false"
    }

    private func makeSettingItem(_ title: String, key: String, value: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(selectSetting(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = [key, value]
        return item
    }

    @objc private func selectSetting(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        settings[pair[0]] = pair[1]
        saveSettings()
    }

    @objc private func toggleAutoUpdate() {
        let next = isAutoUpdateEnabled() ? "off" : "on"
        settings["auto_update"] = next
        saveSettings()
        if next == "on" {
            performBackgroundUpdateTick()
        }
    }

    private func syncSettingsMenuState() {
        let up = settings["upscale"] ?? "auto"
        let cas = settings["cas"] ?? "auto"
        let fg = settings["framegen"] ?? "auto"
        let hud = settings["hud"] ?? "off"

        let upLabel: String
        switch up {
        case "dlss": upLabel = "DLSS Only"
        case "2x":   upLabel = "2×"
        case "off":  upLabel = "Off"
        default:     upLabel = "Auto"
        }
        upscaleMenuItem.title = "MetalFX Upscaling: \(upLabel)"
        for (val, item) in upscaleItems { item.state = (up == val) ? .on : .off }
        for (val, item) in casItems { item.state = (cas == val) ? .on : .off }

        let fgLabel: String
        switch fg {
        case "on":  fgLabel = "Always On"
        case "off": fgLabel = "Off"
        default:    fgLabel = "Auto"
        }
        fgMenuItem.title = "Laptop Frame Generation: \(fgLabel)"
        for (val, item) in fgItems { item.state = (fg == val) ? .on : .off }

        let hudLabel: String
        switch hud {
        case "tl": hudLabel = "Top-Left"
        case "tr": hudLabel = "Top-Right"
        case "bl": hudLabel = "Bottom-Left"
        case "br": hudLabel = "Bottom-Right"
        default:   hudLabel = "Off"
        }
        hudMenuItem.title = "Performance Overlay (HUD): \(hudLabel)"
        for (val, item) in hudItems { item.state = (hud == val) ? .on : .off }

        autoUpdateItem.state = isAutoUpdateEnabled() ? .on : .off
        syncUpdateMenuItemTitle()
    }

    private func syncUpdateMenuItemTitle() {
        if isCheckingOrInstallingUpdate {
            checkUpdatesItem.title = "Updating NVGPU…"
            checkUpdatesItem.isEnabled = false
        } else if let rel = availableUpdate {
            checkUpdatesItem.title = "Update Available (v\(rel.version)) — Install…"
            checkUpdatesItem.isEnabled = !isInstallingRuntime
        } else {
            checkUpdatesItem.title = "Check for Updates… (v\(currentAppVersion))"
            checkUpdatesItem.isEnabled = !isInstallingRuntime
        }
    }

    // MARK: - Steam Wrapper & Installed Game Auto-Detection

    private func resolveWrapper(at appPath: String, requireSteam: Bool) -> SteamWrapper? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: appPath, isDirectory: &isDir), isDir.boolValue else { return nil }

        let wineCandidates = [
            "\(appPath)/Contents/SharedSupport/wine",
            "\(appPath)/Contents/Frameworks/wine",
            "\(appPath)/Contents/Resources/wine",
        ]
        var foundWine: String?
        var foundServer: String?
        for wd in wineCandidates {
            let ws = "\(wd)/bin/wineserver"
            guard fm.isExecutableFile(atPath: ws) else { continue }
            if fm.isExecutableFile(atPath: "\(wd)/bin/wine") {
                foundWine = "\(wd)/bin/wine"
                foundServer = ws
                break
            } else if fm.isExecutableFile(atPath: "\(wd)/bin/wine64") {
                foundWine = "\(wd)/bin/wine64"
                foundServer = ws
                break
            }
        }
        guard let wineBin = foundWine, let wsBin = foundServer else { return nil }

        let prefixCandidates = [
            "\(appPath)/Contents/SharedSupport/prefix",
            "\(appPath)/Contents/Resources",
            appPath,
        ]
        guard let prefix = prefixCandidates.first(where: {
            var d: ObjCBool = false
            return fm.fileExists(atPath: "\($0)/drive_c", isDirectory: &d) && d.boolValue
        }) else { return nil }

        let steamCandidates = [
            "\(prefix)/drive_c/Program Files (x86)/Steam/steam.exe",
            "\(prefix)/drive_c/Program Files/Steam/steam.exe",
        ]
        let steamExe = steamCandidates.first(where: { fm.fileExists(atPath: $0) })
        if requireSteam && steamExe == nil { return nil }

        let appName = ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
        let parentName = ((appPath as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let display = (parentName == "Applications") ? appName : "\(appName) (\(parentName))"
        return SteamWrapper(
            appPath: appPath,
            displayName: display,
            wineBin: wineBin,
            wineserverBin: wsBin,
            prefixPath: prefix,
            steamExe: steamExe
        )
    }

    private func discoverSteamWrappers() -> [SteamWrapper] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let searchDirs = [
            "\(home)/Applications/Sikarugir",
            "/Applications/Sikarugir",
            "\(home)/Applications/Kegworks",
            "/Applications/Kegworks",
            "\(home)/Applications/Games",
            "\(home)/Applications/Wineskin",
            "\(home)/Applications",
            "/Applications",
        ]
        var results: [SteamWrapper] = []
        var seen = Set<String>()
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in items.sorted() where name.hasSuffix(".app") {
                let full = (dir as NSString).appendingPathComponent(name)
                if seen.contains(full) { continue }
                if let w = resolveWrapper(at: full, requireSteam: true) {
                    seen.insert(full)
                    results.append(w)
                }
            }
        }
        return results.enumerated().sorted { a, b in
            let aSteam = (a.element.appPath as NSString).lastPathComponent.lowercased().contains("steam")
            let bSteam = (b.element.appPath as NSString).lastPathComponent.lowercased().contains("steam")
            if aSteam != bSteam { return aSteam && !bSteam }
            return a.offset < b.offset
        }.map { $0.element }
    }

    private func mapWinePath(_ raw: String, prefix: String) -> String? {
        let cleaned = raw.replacingOccurrences(of: "\\\\", with: "\\").trimmingCharacters(in: .whitespaces)
        guard cleaned.count >= 3 else { return nil }
        let idx1 = cleaned.index(after: cleaned.startIndex)
        let idx2 = cleaned.index(after: idx1)
        guard cleaned[idx1] == ":" && (cleaned[idx2] == "\\" || cleaned[idx2] == "/") else { return nil }
        let drive = cleaned[cleaned.startIndex].lowercased()
        let rest = String(cleaned[cleaned.index(after: idx2)...]).replacingOccurrences(of: "\\", with: "/")
        if drive == "z" { return "/" + rest }
        if drive == "c" { return "\(prefix)/drive_c/\(rest)" }
        let dos = "\(prefix)/dosdevices/\(drive):"
        if FileManager.default.fileExists(atPath: dos) {
            return "\(dos)/\(rest)"
        }
        return nil
    }

    private func firstCapture(pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = re.firstMatch(in: text, range: range), match.numberOfRanges >= 2,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private func allCaptures(pattern: String, in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, range: range).compactMap { m in
            guard m.numberOfRanges >= 2, let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    private func discoverInstalledGames(for wrapper: SteamWrapper?) -> [SteamGame] {
        guard let wrapper = wrapper, let steamExe = wrapper.steamExe else { return [] }
        let fm = FileManager.default
        let steamDir = (steamExe as NSString).deletingLastPathComponent
        var steamappsDirs = ["\(steamDir)/steamapps"]

        let vdfPath = "\(steamDir)/steamapps/libraryfolders.vdf"
        if let vdf = try? String(contentsOfFile: vdfPath, encoding: .utf8) {
            for winPath in allCaptures(pattern: "\"path\"\\s+\"([^\"]+)\"", in: vdf) {
                if let hostPath = mapWinePath(winPath, prefix: wrapper.prefixPath) {
                    let sa = "\(hostPath)/steamapps"
                    var d: ObjCBool = false
                    if fm.fileExists(atPath: sa, isDirectory: &d), d.boolValue, !steamappsDirs.contains(sa) {
                        steamappsDirs.append(sa)
                    }
                }
            }
        }

        let skipIDs: Set<String> = ["228980"]
        let skipPrefixes = ["proton ", "steam linux runtime", "steamworks "]
        var gamesById: [String: String] = [:]

        for sdir in steamappsDirs {
            guard let files = try? fm.contentsOfDirectory(atPath: sdir) else { continue }
            for fn in files where fn.hasPrefix("appmanifest_") && fn.hasSuffix(".acf") {
                let path = "\(sdir)/\(fn)"
                guard let txt = try? String(contentsOfFile: path, encoding: .utf8),
                      let appid = firstCapture(pattern: "\"appid\"\\s+\"(\\d+)\"", in: txt),
                      let name = firstCapture(pattern: "\"name\"\\s+\"([^\"]+)\"", in: txt) else { continue }
                let low = name.lowercased()
                if skipIDs.contains(appid) || skipPrefixes.contains(where: { low.hasPrefix($0) }) { continue }
                gamesById[appid] = name
            }
        }
        return gamesById.map { SteamGame(appid: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func refreshSteamDiscovery() {
        detectedWrappers = discoverSteamWrappers()
        if let saved = settings["steam_app"], !saved.isEmpty,
           let custom = resolveWrapper(at: saved, requireSteam: false) {
            activeWrapper = custom
        } else {
            activeWrapper = detectedWrappers.first
        }
        activeGames = discoverInstalledGames(for: activeWrapper)
    }

    private func rebuildSteamMenus() {
        let busy = isInstallingRuntime || isCheckingOrInstallingUpdate
        if let w = activeWrapper, w.steamExe != nil {
            launchSteamItem.title = "Launch Steam on eGPU"
            launchSteamItem.toolTip = w.appPath
            launchSteamItem.isEnabled = !busy
        } else {
            launchSteamItem.title = "Steam Wrapper Not Found — Select Below…"
            launchSteamItem.toolTip = "Install Sikarugir/Kegworks Steam.app or select a wrapper under Steam Installation"
            launchSteamItem.isEnabled = false
        }

        launchGameSub.removeAllItems()
        if activeGames.isEmpty {
            let empty = NSMenuItem(title: "No Steam Games Found", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            launchGameSub.addItem(empty)
        } else {
            for game in activeGames {
                let gi = NSMenuItem(title: game.name, action: #selector(launchSteamGame(_:)), keyEquivalent: "")
                gi.target = self
                gi.representedObject = game.appid
                gi.isEnabled = !busy
                launchGameSub.addItem(gi)
            }
        }
        launchGameSub.addItem(NSMenuItem.separator())
        let runExeItem = NSMenuItem(title: "Run Windows .exe on eGPU…", action: #selector(runWindowsExe), keyEquivalent: "")
        runExeItem.target = self
        runExeItem.isEnabled = !busy && activeWrapper != nil
        launchGameSub.addItem(runExeItem)

        steamInstallSub.removeAllItems()
        let savedPath = settings["steam_app"] ?? ""
        let autoTitle: String
        if let first = detectedWrappers.first {
            autoTitle = "Automatic (\(first.displayName))"
        } else {
            autoTitle = "Automatic (None Detected)"
        }
        let autoItem = NSMenuItem(title: autoTitle, action: #selector(selectAutomaticSteam), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = savedPath.isEmpty ? .on : .off
        steamInstallSub.addItem(autoItem)

        if !detectedWrappers.isEmpty {
            steamInstallSub.addItem(NSMenuItem.separator())
            for w in detectedWrappers {
                let wi = NSMenuItem(title: w.displayName, action: #selector(selectSteamWrapper(_:)), keyEquivalent: "")
                wi.target = self
                wi.representedObject = w.appPath
                wi.toolTip = w.appPath
                wi.state = (savedPath == w.appPath) ? .on : .off
                steamInstallSub.addItem(wi)
            }
        }

        if !savedPath.isEmpty && !detectedWrappers.contains(where: { $0.appPath == savedPath }) {
            let short = ((savedPath as NSString).lastPathComponent as NSString).deletingPathExtension
            let customItem = NSMenuItem(title: "\(short) (Custom)", action: nil, keyEquivalent: "")
            customItem.state = .on
            customItem.toolTip = savedPath
            steamInstallSub.addItem(customItem)
        }

        steamInstallSub.addItem(NSMenuItem.separator())
        let chooseItem = NSMenuItem(title: "Choose Steam / Wine Wrapper (.app)…", action: #selector(chooseSteamWrapper), keyEquivalent: "")
        chooseItem.target = self
        steamInstallSub.addItem(chooseItem)

        if let w = activeWrapper {
            steamInstallMenuItem.title = "Steam Installation: \(w.displayName)"
        } else {
            steamInstallMenuItem.title = "Steam Installation: Not Found"
        }
    }

    // MARK: - Menu Setup

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setStatusIcon(state: .disconnected, tooltip: "Checking eGPU status…")

        let menu = NSMenu()
        menu.delegate = self
        mainMenu = menu

        statusHeaderItem.isEnabled = false
        hwDetailItem.isEnabled = false
        fwDetailItem.isEnabled = false
        menu.addItem(statusHeaderItem)
        menu.addItem(hwDetailItem)
        menu.addItem(fwDetailItem)
        menu.addItem(NSMenuItem.separator())

        launchSteamItem.target = self
        menu.addItem(launchSteamItem)
        launchGameMenuItem.submenu = launchGameSub
        menu.addItem(launchGameMenuItem)
        steamInstallMenuItem.submenu = steamInstallSub
        menu.addItem(steamInstallMenuItem)
        rebuildSteamMenus()

        // Compute (PyTorch / Triton / CUDA 13) submenu
        computeStartStopItem.target = self
        computeInitItem.target = self
        computeShellItem.target = self
        computeJupyterItem.target = self
        computeComfyItem.target = self
        copyCudaEnvItem.target = self
        computeSub.addItem(computeStartStopItem)
        computeSub.addItem(computeShellItem)
        computeSub.addItem(NSMenuItem.separator())
        computeSub.addItem(computeJupyterItem)
        computeSub.addItem(computeComfyItem)
        computeSub.addItem(NSMenuItem.separator())
        computeSub.addItem(computeInitItem)
        computeSub.addItem(copyCudaEnvItem)
        computeMenuItem.submenu = computeSub
        menu.addItem(computeMenuItem)

        stopEgpuItem.target = self
        stopEgpuItem.isEnabled = false
        menu.addItem(stopEgpuItem)
        menu.addItem(NSMenuItem.separator())

        // Live MetalFX Upscaling + CAS submenu
        let upscaleSub = NSMenu()
        upscaleItems = [
            ("auto", makeSettingItem("Automatic (Sub-Native → Retina)", key: "upscale", value: "auto")),
            ("dlss", makeSettingItem("Only When DLSS Upscaling Is On", key: "upscale", value: "dlss")),
            ("2x",   makeSettingItem("Always 2× Supersample", key: "upscale", value: "2x")),
            ("off",  makeSettingItem("Off", key: "upscale", value: "off")),
        ]
        for (_, it) in upscaleItems { upscaleSub.addItem(it) }
        upscaleSub.addItem(NSMenuItem.separator())
        casItems = [
            ("auto", makeSettingItem("Sharpening: Auto (DLSS-Aware)", key: "cas", value: "auto")),
            ("0.25", makeSettingItem("Sharpening: Low (0.25)", key: "cas", value: "0.25")),
            ("0.45", makeSettingItem("Sharpening: Default (0.45)", key: "cas", value: "0.45")),
            ("0.70", makeSettingItem("Sharpening: High (0.70)", key: "cas", value: "0.70")),
            ("0.0",  makeSettingItem("Sharpening: Off", key: "cas", value: "0.0")),
        ]
        for (_, it) in casItems { upscaleSub.addItem(it) }
        upscaleMenuItem.submenu = upscaleSub
        menu.addItem(upscaleMenuItem)

        // Live Laptop Frame Generation submenu
        let fgSub = NSMenu()
        fgItems = [
            ("auto", makeSettingItem("Automatic (Non-DLSS-FG Games)", key: "framegen", value: "auto")),
            ("on",   makeSettingItem("Always On (Force 2× When DLSS-FG Off)", key: "framegen", value: "on")),
            ("off",  makeSettingItem("Off", key: "framegen", value: "off")),
        ]
        for (_, it) in fgItems { fgSub.addItem(it) }
        fgMenuItem.submenu = fgSub
        menu.addItem(fgMenuItem)

        // Live HUD Overlay submenu
        let hudSub = NSMenu()
        hudItems = [
            ("off", makeSettingItem("Off", key: "hud", value: "off")),
            ("tl",  makeSettingItem("Top-Left", key: "hud", value: "tl")),
            ("tr",  makeSettingItem("Top-Right", key: "hud", value: "tr")),
            ("bl",  makeSettingItem("Bottom-Left", key: "hud", value: "bl")),
            ("br",  makeSettingItem("Bottom-Right", key: "hud", value: "br")),
        ]
        for (_, it) in hudItems { hudSub.addItem(it) }
        hudMenuItem.submenu = hudSub
        menu.addItem(hudMenuItem)

        menu.addItem(NSMenuItem.separator())

        let doctorItem = NSMenuItem(title: "Run Diagnostics…", action: #selector(runDoctor), keyEquivalent: "")
        doctorItem.target = self
        menu.addItem(doctorItem)

        setupFwItem.target = self
        menu.addItem(setupFwItem)

        let openLogItem = NSMenuItem(title: "Open eGPU Log", action: #selector(openEgpuLog), keyEquivalent: "")
        openLogItem.target = self
        menu.addItem(openLogItem)

        menu.addItem(NSMenuItem.separator())

        checkUpdatesItem.target = self
        menu.addItem(checkUpdatesItem)

        autoUpdateItem.target = self
        menu.addItem(autoUpdateItem)

        loginItem.target = self
        loginItem.state = FileManager.default.fileExists(atPath: launchAgentPath) ? .on : .off
        menu.addItem(loginItem)

        syncSettingsMenuState()

        let uninstallItem = NSMenuItem(title: "Uninstall / Rollback NVGPU…", action: #selector(openUninstaller), keyEquivalent: "")
        uninstallItem.target = self
        menu.addItem(uninstallItem)

        let quitItem = NSMenuItem(title: "Quit NVGPU Monitor", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    // MARK: - Helpers & Alerts

    private func runShell(_ args: [String], logFile: String? = nil) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["LANG"] = "en_US.UTF-8"
        p.environment = env

        if let logPath = logFile {
            FileManager.default.createFile(atPath: logPath, contents: nil, attributes: nil)
            if let lh = FileHandle(forWritingAtPath: logPath) {
                p.standardOutput = lh
                p.standardError = lh
                do {
                    try p.run()
                    p.waitUntilExit()
                    try? lh.close()
                    let text = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
                    return (p.terminationStatus, text)
                } catch {
                    try? lh.close()
                    return (-1, error.localizedDescription)
                }
            }
        }

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            p.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    private func showAlert(title: String, message: String, style: NSAlert.Style = .informational, buttonTitle: String = "OK") {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = style
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: buttonTitle)
            alert.runModal()
        }
    }

    private func tailFile(_ path: String, maxLines: Int = 25) -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(maxLines).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func pidsForProcess(_ exactName: String) -> [Int32] {
        let (rc, out) = runShell(["/usr/bin/pgrep", "-x", exactName])
        guard rc == 0 else { return [] }
        return out.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    private func sessionSupervisorPids() -> [Int32] {
        let (rc, out) = runShell(["/usr/bin/pgrep", "-f", "nvgpu_session\\.py|rtx5070_session\\.py"])
        guard rc == 0 else { return [] }
        return out.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    private func vmPids() -> [Int32] { return pidsForProcess("nv-vm") }
    private func brokerPids() -> [Int32] { return pidsForProcess("nvgpu-brokerd") }

    private func isEgpuIdleForMaintenance() -> Bool {
        return vmPids().isEmpty && brokerPids().isEmpty && !isStartingSession && !isInstallingRuntime && !isCheckingOrInstallingUpdate
    }

    private func kextAttached() -> Bool {
        let (rc, out) = runShell(["/usr/sbin/ioreg", "-c", "NVGPUDriver", "-r", "-l"])
        return rc == 0 && out.contains("NVGPUDriver")
    }

    private func installedKextVersion() -> String {
        guard let dict = NSDictionary(contentsOfFile: kextInfoPlist),
              let ver = (dict["CFBundleShortVersionString"] as? String) ?? (dict["CFBundleVersion"] as? String) else {
            return ""
        }
        return ver
    }

    private func firmwareReady() -> Bool {
        let fm = FileManager.default
        let fw = "\(nvgpuHome)/firmware"
        return fm.fileExists(atPath: "\(fw)/gsp_ga10x.bin") && fm.fileExists(atPath: "\(fw)/gb202_fmc_image.bin")
    }

    private func vmReady() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "\(nvgpuHome)/bin/nv-vm")
            && fm.fileExists(atPath: "\(nvgpuHome)/vm/Image")
            && fm.fileExists(atPath: "\(nvgpuHome)/vm/initrd_vkd.cpio")
    }

    private func latestSetupProgressSummary() -> String {
        let last = tailFile(setupLog, maxLines: 6)
        guard !last.isEmpty else { return "Installing NVIDIA Runtime & Firmware…" }
        let lines = last.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }
        if let prog = lines.last(where: { !$0.isEmpty }) {
            let clean = prog.replacingOccurrences(of: "[nvgpu-fw]", with: "").trimmingCharacters(in: .whitespaces)
            if !clean.isEmpty {
                let clipped = clean.count > 56 ? String(clean.prefix(55)) + "…" : clean
                return "Setup: \(clipped)"
            }
        }
        return "Installing NVIDIA Runtime & Firmware…"
    }

    private func drawStatusIcon(for state: StatusIconState) -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let bracket = NSBezierPath()
            bracket.move(to: NSPoint(x: 1.0, y: 15.5))
            bracket.line(to: NSPoint(x: 2.75, y: 15.5))
            bracket.line(to: NSPoint(x: 2.75, y: 2.25))
            bracket.lineWidth = 1.45
            bracket.lineCapStyle = .round
            bracket.lineJoinStyle = .round
            bracket.stroke()

            NSBezierPath(roundedRect: NSRect(x: 5.4, y: 2.4, width: 2.0, height: 1.9), xRadius: 0.45, yRadius: 0.45).fill()
            NSBezierPath(roundedRect: NSRect(x: 8.6, y: 2.4, width: 6.6, height: 1.9), xRadius: 0.45, yRadius: 0.45).fill()

            let shroud = NSBezierPath(roundedRect: NSRect(x: 2.75, y: 4.25, width: 15.75, height: 10.0), xRadius: 2.0, yRadius: 2.0)
            let cx: CGFloat = 13.0
            let cy: CGFloat = 9.25

            if state == .active {
                shroud.fill()
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .destinationOut

                let vents = NSBezierPath()
                vents.move(to: NSPoint(x: 5.1, y: 10.75))
                vents.line(to: NSPoint(x: 6.9, y: 10.75))
                vents.move(to: NSPoint(x: 5.1, y: 7.75))
                vents.line(to: NSPoint(x: 6.9, y: 7.75))
                vents.lineWidth = 1.35
                vents.lineCapStyle = .round
                vents.stroke()

                let bolt = NSBezierPath()
                bolt.move(to: NSPoint(x: 13.65, y: 12.85))
                bolt.line(to: NSPoint(x: 10.65, y: 9.0))
                bolt.line(to: NSPoint(x: 12.65, y: 9.0))
                bolt.line(to: NSPoint(x: 12.05, y: 5.65))
                bolt.line(to: NSPoint(x: 15.05, y: 9.5))
                bolt.line(to: NSPoint(x: 13.05, y: 9.5))
                bolt.close()
                bolt.fill()

                NSGraphicsContext.restoreGraphicsState()
            } else {
                shroud.lineWidth = 1.45
                shroud.stroke()

                let vents = NSBezierPath()
                vents.move(to: NSPoint(x: 5.1, y: 10.75))
                vents.line(to: NSPoint(x: 6.9, y: 10.75))
                vents.move(to: NSPoint(x: 5.1, y: 7.75))
                vents.line(to: NSPoint(x: 6.9, y: 7.75))
                vents.lineWidth = 1.3
                vents.lineCapStyle = .round
                vents.stroke()

                switch state {
                case .ready, .disconnected:
                    let ring = NSBezierPath(ovalIn: NSRect(x: cx - 3.05, y: cy - 3.05, width: 6.1, height: 6.1))
                    ring.lineWidth = 1.2
                    ring.stroke()

                    NSBezierPath(ovalIn: NSRect(x: cx - 0.9, y: cy - 0.9, width: 1.8, height: 1.8)).fill()

                    let blades = NSBezierPath()
                    for deg in [35.0, 125.0, 215.0, 305.0] {
                        let a0 = CGFloat(deg * .pi / 180.0)
                        let a1 = CGFloat((deg + 22.0) * .pi / 180.0)
                        blades.move(to: NSPoint(x: cx + cos(a0) * 0.85, y: cy + sin(a0) * 0.85))
                        blades.line(to: NSPoint(x: cx + cos(a1) * 2.75, y: cy + sin(a1) * 2.75))
                    }
                    blades.lineWidth = 1.15
                    blades.lineCapStyle = .round
                    blades.stroke()

                case .setupNeeded:
                    let mark = NSBezierPath()
                    mark.move(to: NSPoint(x: cx, y: 11.85))
                    mark.line(to: NSPoint(x: cx, y: 8.65))
                    mark.lineWidth = 1.6
                    mark.lineCapStyle = .round
                    mark.stroke()
                    NSBezierPath(ovalIn: NSRect(x: cx - 0.85, y: 6.7 - 0.85, width: 1.7, height: 1.7)).fill()

                case .installing:
                    let arrow = NSBezierPath()
                    arrow.move(to: NSPoint(x: cx, y: 11.95))
                    arrow.line(to: NSPoint(x: cx, y: 6.85))
                    arrow.move(to: NSPoint(x: 11.15, y: 8.65))
                    arrow.line(to: NSPoint(x: cx, y: 6.75))
                    arrow.line(to: NSPoint(x: 14.85, y: 8.65))
                    arrow.lineWidth = 1.45
                    arrow.lineCapStyle = .round
                    arrow.lineJoinStyle = .round
                    arrow.stroke()

                case .active:
                    break
                }
            }
            return true
        }
        img.isTemplate = true
        return img
    }

    private func setStatusIcon(state: StatusIconState, tooltip: String) {
        guard let btn = statusItem.button else { return }
        let icon: NSImage
        if let cached = iconCache[state] {
            icon = cached
        } else {
            let built = drawStatusIcon(for: state)
            iconCache[state] = built
            icon = built
        }
        btn.title = ""
        btn.attributedTitle = NSAttributedString()
        btn.imagePosition = .imageOnly
        btn.imageScaling = .scaleNone
        btn.image = icon
        btn.appearsDisabled = (state == .disconnected)
        btn.setAccessibilityLabel("NVGPU Monitor")
        btn.toolTip = tooltip
    }

    private func refreshStatus() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let vPids = self.vmPids()
            let bPids = self.brokerPids()
            let isComputeMode = !vPids.isEmpty && FileManager.default.fileExists(atPath: self.computeSock)
            let attached = self.kextAttached()
            let fwOk = self.firmwareReady()
            let vmOk = self.vmReady()
            let setupSummary = self.isInstallingRuntime ? self.latestSetupProgressSummary() : ""

            DispatchQueue.main.async {
                let ver = self.currentAppVersion
                if fwOk && vmOk {
                    self.fwDetailItem.title = "Runtime: Ready (v\(ver) · NVIDIA 620.85.02)"
                } else if fwOk && !vmOk {
                    self.fwDetailItem.title = "Runtime: v\(ver) · GSP OK · Linux VM Setup Needed"
                } else if !fwOk && vmOk {
                    self.fwDetailItem.title = "Runtime: v\(ver) · Linux VM OK · GSP Missing"
                } else {
                    self.fwDetailItem.title = self.isInstallingRuntime
                        ? "Runtime: v\(ver) · Downloading NVIDIA 620.85.02…"
                        : "Runtime: v\(ver) · Missing (click Install / Update Runtime)"
                }

                self.syncUpdateMenuItemTitle()
                let busyMaint = self.isInstallingRuntime || self.isCheckingOrInstallingUpdate
                self.computeStartStopItem.title = isComputeMode ? "Stop Compute VM (SIGTERM)" : "Start Compute VM"
                self.computeStartStopItem.isEnabled = !busyMaint && (isComputeMode || (vPids.isEmpty && bPids.isEmpty))
                self.computeInitItem.isEnabled = !busyMaint && vPids.isEmpty && bPids.isEmpty
                self.computeShellItem.isEnabled = !busyMaint && (isComputeMode || (vPids.isEmpty && bPids.isEmpty))
                self.computeJupyterItem.isEnabled = !busyMaint && (isComputeMode || (vPids.isEmpty && bPids.isEmpty))
                self.computeComfyItem.isEnabled = !busyMaint && (isComputeMode || (vPids.isEmpty && bPids.isEmpty))

                if self.isCheckingOrInstallingUpdate {
                    self.setStatusIcon(
                        state: .installing,
                        tooltip: "Downloading or installing NVGPU update"
                    )
                    self.statusHeaderItem.title = "Updating NVGPU for macOS…"
                    self.stopEgpuItem.isEnabled = false
                    self.setupFwItem.isEnabled = false
                    return
                }

                if self.isInstallingRuntime {
                    self.setStatusIcon(
                        state: .installing,
                        tooltip: "Downloading & extracting NVIDIA 620.85.02 GSP firmware and Linux VM overlay"
                    )
                    self.statusHeaderItem.title = setupSummary
                    self.stopEgpuItem.isEnabled = false
                    self.setupFwItem.isEnabled = false
                    return
                }
                self.setupFwItem.isEnabled = true

                if !vPids.isEmpty || !bPids.isEmpty {
                    self.isStartingSession = false
                    var parts: [String] = []
                    if !vPids.isEmpty {
                        let modeTag = isComputeMode ? "Compute (nv-vm)" : "Gaming (nv-vm)"
                        parts.append("\(modeTag) · PID \(vPids.map(String.init).joined(separator: ", "))")
                    }
                    if !bPids.isEmpty {
                        parts.append("Bare-Metal CUDA (nvgpu-brokerd) · PID \(bPids.map(String.init).joined(separator: ", "))")
                    }
                    let summary = parts.joined(separator: " + ")
                    self.setStatusIcon(
                        state: .active,
                        tooltip: "\(summary) — do NOT hot-unplug USB4 cable"
                    )
                    self.statusHeaderItem.title = "eGPU ACTIVE: \(summary)"
                    self.hwDetailItem.title = attached ? "Hardware: Blackwell eGPU Attached" : "Hardware: Active Session"
                    self.stopEgpuItem.isEnabled = true
                } else if self.isStartingSession {
                    self.setStatusIcon(
                        state: .active,
                        tooltip: "Booting ARM64 Linux VM and initializing RTX 50-series GPU"
                    )
                    self.statusHeaderItem.title = "Starting eGPU Session…"
                    self.hwDetailItem.title = attached ? "Hardware: Blackwell eGPU Attached" : "Hardware: Starting"
                    self.stopEgpuItem.isEnabled = true
                } else {
                    if attached {
                        let ready = fwOk && vmOk
                        self.setStatusIcon(
                            state: ready ? .ready : .setupNeeded,
                            tooltip: ready ? "eGPU idle — safe to sleep or unplug" : "eGPU attached — click Install / Update NVIDIA Runtime"
                        )
                        self.statusHeaderItem.title = ready ? "eGPU Idle — Safe to Unplug" : "eGPU Attached — Runtime Setup Needed"
                        self.hwDetailItem.title = "Hardware: Blackwell eGPU Attached"
                        self.stopEgpuItem.isEnabled = false
                    } else {
                        self.setStatusIcon(
                            state: .disconnected,
                            tooltip: "No NVGPUDriver device attached (plug in eGPU or reboot after kext install)"
                        )
                        self.statusHeaderItem.title = "No eGPU Detected — Safe"
                        self.hwDetailItem.title = "Hardware: Not Attached"
                        self.stopEgpuItem.isEnabled = false
                    }

                    // If an automatic update finished staging while a game was active, prompt once idle
                    if self.isAutoUpdateEnabled(),
                       let rel = self.availableUpdate,
                       self.stagedUpdateTag == rel.tagName,
                       self.stagedUpdatePkgPath != nil,
                       self.skippedAutoPromptTag != rel.tagName {
                        self.promptToInstallStagedAutoUpdate(rel)
                    }
                }
            }
        }
    }

    // MARK: - Sleep Protection & Clean Shutdown

    private func registerSleepProtection() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(
            selfPtr,
            &notifyPortRef,
            { refCon, _, messageType, messageArgument in
                guard let refCon = refCon else { return }
                let app = Unmanaged<NVGPUMonitorApp>.fromOpaque(refCon).takeUnretainedValue()
                app.handlePowerMessage(messageType: messageType, messageArgument: messageArgument)
            },
            &notifierObject
        )
        if rootPort != 0, let port = notifyPortRef {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        }
    }

    private func handlePowerMessage(messageType: UInt32, messageArgument: UnsafeMutableRawPointer?) {
        let arg = Int(bitPattern: messageArgument)
        switch messageType {
        case UInt32(bitPattern: Int32(bitPattern: 0xe0000270)): // kIOMessageCanSystemSleep
            IOAllowPowerChange(rootPort, arg)
        case UInt32(bitPattern: Int32(bitPattern: 0xe0000280)): // kIOMessageSystemWillSleep
            gracefulStopEgpu(timeoutSeconds: 15.0)
            IOAllowPowerChange(rootPort, arg)
        default:
            break
        }
    }

    private func gracefulStopEgpu(timeoutSeconds: Double) {
        userInitiatedStop = true
        let supPids = sessionSupervisorPids()
        for pid in supPids {
            kill(pid, SIGTERM)
        }
        let halfDeadline = Date().addingTimeInterval(supPids.isEmpty ? 0.0 : timeoutSeconds * 0.5)
        while Date() < halfDeadline {
            if vmPids().isEmpty && brokerPids().isEmpty {
                break
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        let remaining = vmPids() + brokerPids()
        for pid in remaining {
            kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds * 0.5)
        while Date() < deadline {
            if vmPids().isEmpty && brokerPids().isEmpty {
                break
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        DispatchQueue.main.async {
            self.isStartingSession = false
        }
        refreshStatus()
    }

    // MARK: - Direct Zero-Terminal Launching

    private func launchNvgpuRun(args: [String], label: String) {
        guard !isInstallingRuntime && !isCheckingOrInstallingUpdate else { return }
        if !FileManager.default.isExecutableFile(atPath: nvgpuCli) {
            showAlert(title: "NVGPU CLI Missing", message: "Expected \(nvgpuCli) to be installed. Re-run the NVGPU .pkg installer.", style: .critical)
            return
        }
        if !vmReady() || !firmwareReady() {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "NVIDIA Runtime Setup Needed"
            alert.informativeText = "The NVIDIA 620.85.02 GSP firmware and Linux VM overlay have not finished installing yet. Set them up now?"
            alert.addButton(withTitle: "Install Now")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                startRuntimeSetup(automatic: false)
            }
            return
        }

        userInitiatedStop = false
        isStartingSession = true
        setStatusIcon(state: .active, tooltip: "Starting \(label) on RTX 50-series eGPU")

        let fm = FileManager.default
        let sessionActive = !vmPids().isEmpty || !brokerPids().isEmpty
        if !sessionActive || !fm.fileExists(atPath: sessionLog) {
            fm.createFile(atPath: sessionLog, contents: nil, attributes: nil)
        }
        let logHandle = FileHandle(forWritingAtPath: sessionLog)
        if sessionActive {
            logHandle?.seekToEndOfFile()
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: nvgpuCli)
        p.arguments = ["run"] + args
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = NSHomeDirectory()
        env["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["LANG"] = "en_US.UTF-8"
        env["LC_CTYPE"] = "UTF-8"
        if let w = activeWrapper {
            env["SIKARUGIR_APP"] = w.appPath
        }
        p.environment = env
        if let lh = logHandle {
            p.standardOutput = lh
            p.standardError = lh
        }

        p.terminationHandler = { [weak self] proc in
            try? logHandle?.close()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.activeSessionProc = nil
                self.isStartingSession = false
                let stoppedByUser = self.userInitiatedStop
                self.userInitiatedStop = false
                self.refreshStatus()

                let rc = proc.terminationStatus
                if !stoppedByUser && rc != 0 && rc != 130 && rc != 143 {
                    let snippet = self.tailFile(self.sessionLog, maxLines: 18)
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "\(label) Exited (Code \(rc))"
                    alert.informativeText = snippet.isEmpty ? "See \(self.sessionLog) for details." : snippet
                    alert.addButton(withTitle: "OK")
                    alert.addButton(withTitle: "Open Log")
                    if alert.runModal() == .alertSecondButtonReturn {
                        NSWorkspace.shared.open(URL(fileURLWithPath: self.sessionLog))
                    }
                }
            }
        }

        do {
            try p.run()
            activeSessionProc = p
        } catch {
            try? logHandle?.close()
            isStartingSession = false
            refreshStatus()
            showAlert(title: "Failed to Launch \(label)", message: error.localizedDescription, style: .critical)
        }
    }

    @objc private func stopEgpuSafely() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.gracefulStopEgpu(timeoutSeconds: 25.0)
        }
    }

    // MARK: - Compute (PyTorch / CUDA 13) Actions

    private func openInTerminal(_ command: String) {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var errInfo: NSDictionary?
        if let script = NSAppleScript(source: source) {
            script.executeAndReturnError(&errInfo)
        }
    }

    @objc private func toggleComputeVM() {
        let isComputeRunning = !vmPids().isEmpty && FileManager.default.fileExists(atPath: computeSock)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let sub = isComputeRunning ? "stop" : "start"
            let (rc, out) = self.runShell([self.nvgpuCli, "compute", sub])
            DispatchQueue.main.async {
                self.refreshStatus()
                if rc != 0 {
                    self.showAlert(
                        title: isComputeRunning ? "Failed to Stop Compute VM" : "Failed to Start Compute VM",
                        message: out.trimmingCharacters(in: .whitespacesAndNewlines),
                        style: .warning
                    )
                }
            }
        }
    }

    @objc private func initComputeRuntime() {
        openInTerminal("\(nvgpuCli) compute init")
    }

    @objc private func openComputeShell() {
        openInTerminal("\(nvgpuCli) sh")
    }

    @objc private func launchJupyterLab() {
        openInTerminal("\(nvgpuCli) jupyter")
    }

    @objc private func launchComfyUI() {
        openInTerminal("\(nvgpuCli) comfyui")
    }

    @objc private func copyCudaEnv() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("eval \"$(\(nvgpuCli) cuda-env)\"", forType: .string)
        showAlert(
            title: "Copied CUDA 13 Environment",
            message: "Paste `eval \"$(nvgpu cuda-env)\"` into your Terminal to point native macOS apps at universal libcuda.dylib (or use `--bare-metal` for libcudart/libcublas)."
        )
    }

    @objc private func launchSteamOnEGPU() {
        refreshSteamDiscovery()
        guard activeWrapper?.steamExe != nil else {
            showAlert(
                title: "Steam Wrapper Not Found",
                message: "No Windows Wine Steam wrapper (such as Sikarugir Steam.app) was detected. Choose one under Steam Installation.",
                style: .warning
            )
            return
        }
        launchNvgpuRun(args: ["--steam"], label: "Steam")
    }

    @objc private func launchSteamGame(_ sender: NSMenuItem) {
        guard let appid = sender.representedObject as? String, !appid.isEmpty else { return }
        launchNvgpuRun(args: ["--steam-app", appid], label: sender.title)
    }

    @objc private func runWindowsExe() {
        refreshSteamDiscovery()
        guard activeWrapper != nil else {
            showAlert(title: "No Wine Wrapper Found", message: "Choose a Sikarugir or Wine wrapper under Steam Installation first.", style: .warning)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Select Windows Executable (.exe)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if #available(macOS 11.0, *), let exeType = UTType(filenameExtension: "exe") {
            panel.allowedContentTypes = [exeType]
        }
        if panel.runModal() == .OK, let url = panel.url {
            launchNvgpuRun(args: ["--wine", url.path], label: url.lastPathComponent)
        }
    }

    @objc private func selectAutomaticSteam() {
        settings.removeValue(forKey: "steam_app")
        saveSettings()
        refreshSteamDiscovery()
        rebuildSteamMenus()
    }

    @objc private func selectSteamWrapper(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        settings["steam_app"] = path
        saveSettings()
        refreshSteamDiscovery()
        rebuildSteamMenus()
    }

    @objc private func chooseSteamWrapper() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose Steam / Wine Wrapper (.app)"
        panel.message = "Select a Sikarugir, Kegworks, or Wineskin .app wrapper containing Windows Wine (not the native macOS Steam.app)."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [.applicationBundle]
        }
        if panel.runModal() == .OK, let url = panel.url {
            guard resolveWrapper(at: url.path, requireSteam: false) != nil else {
                showAlert(
                    title: "Not a Wine Wrapper",
                    message: "\"\(url.lastPathComponent)\" does not contain an embedded Windows Wine runtime and drive_c prefix.\n\nIf you selected the native macOS Steam.app, please select your Sikarugir/Kegworks Steam wrapper (usually in ~/Applications/Sikarugir/).",
                    style: .warning
                )
                return
            }
            settings["steam_app"] = url.path
            saveSettings()
            refreshSteamDiscovery()
            rebuildSteamMenus()
        }
    }

    // MARK: - Automatic Initial Runtime Setup & Manual Setup

    private func triggerInitialRuntimeSetupIfNeeded() {
        guard !didAttemptStartupSetup else { return }
        didAttemptStartupSetup = true

        if !firmwareReady() || !vmReady() {
            startRuntimeSetup(automatic: true)
        } else {
            scheduleInitialAutoUpdateCheck(delaySeconds: 8.0)
        }
    }

    private func scheduleInitialAutoUpdateCheck(delaySeconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
            self?.performBackgroundUpdateTick()
        }
    }

    @objc private func setupFirmwareManual() {
        startRuntimeSetup(automatic: false)
    }

    private func startRuntimeSetup(automatic: Bool) {
        guard !isInstallingRuntime && !isCheckingOrInstallingUpdate else { return }
        if !vmPids().isEmpty || !brokerPids().isEmpty {
            if !automatic {
                showAlert(title: "eGPU Is Active", message: "Click \"Stop eGPU Safely (SIGTERM)\" before updating the NVIDIA runtime and firmware.", style: .warning)
            }
            return
        }
        guard FileManager.default.isExecutableFile(atPath: nvgpuCli) else {
            if !automatic {
                showAlert(title: "NVGPU CLI Missing", message: "Expected \(nvgpuCli) to be installed.", style: .critical)
            }
            return
        }

        isInstallingRuntime = true
        rebuildSteamMenus()
        refreshStatus()

        let fm = FileManager.default
        let canWriteDirectly = fm.isWritableFile(atPath: "\(nvgpuHome)/firmware") && fm.isWritableFile(atPath: "\(nvgpuHome)/vm")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let ok: Bool
            let errMsg: String
            if canWriteDirectly {
                let (rc, out) = self.runShell([self.nvgpuCli, "setup"], logFile: self.setupLog)
                ok = (rc == 0) && self.firmwareReady() && self.vmReady()
                errMsg = ok ? "" : (out.isEmpty ? "nvgpu setup exited with status \(rc)" : out)
            } else {
                let cmd = "\(self.nvgpuCli) setup > \(self.setupLog) 2>&1"
                let res = self.runAdminShell(cmd)
                ok = res.0 && self.firmwareReady() && self.vmReady()
                errMsg = res.1
            }

            DispatchQueue.main.async {
                self.isInstallingRuntime = false
                self.rebuildSteamMenus()
                self.refreshStatus()

                if ok {
                    if !automatic {
                        self.showAlert(
                            title: "NVIDIA Runtime & Firmware Ready",
                            message: "Successfully installed Blackwell GSP firmware and Linux VM 620.85.02 runtime. You can now launch Steam or games directly from the menu bar."
                        )
                    }
                    if automatic {
                        self.scheduleInitialAutoUpdateCheck(delaySeconds: 6.0)
                    }
                } else if errMsg.lowercased().contains("canceled") || errMsg.lowercased().contains("cancelled") {
                    return
                } else {
                    let snippet = self.tailFile(self.setupLog, maxLines: 14)
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.alertStyle = automatic ? .warning : .critical
                    alert.messageText = automatic ? "Automatic NVIDIA Runtime Setup Incomplete" : "Runtime Setup Failed"
                    alert.informativeText = snippet.isEmpty ? errMsg : snippet
                    alert.addButton(withTitle: "Retry")
                    alert.addButton(withTitle: "Later")
                    alert.addButton(withTitle: "Open Log")
                    let resp = alert.runModal()
                    if resp == .alertFirstButtonReturn {
                        self.startRuntimeSetup(automatic: false)
                    } else if resp == .alertThirdButtonReturn {
                        NSWorkspace.shared.open(URL(fileURLWithPath: self.setupLog))
                    }
                }
            }
        }
    }

    // MARK: - Manual & Automatic Self-Update (GitHub Releases)

    private func parseVersionComponents(_ raw: String) -> [Int] {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        if let dash = s.firstIndex(of: "-") {
            s = String(s[..<dash])
        }
        return s.split(separator: ".").map { Int($0) ?? 0 }
    }

    private func isNewerVersion(remote: String, than current: String) -> Bool {
        let r = parseVersionComponents(remote)
        let c = parseVersionComponents(current)
        let n = max(r.count, c.count)
        for i in 0..<n {
            let rv = i < r.count ? r[i] : 0
            let cv = i < c.count ? c[i] : 0
            if rv != cv { return rv > cv }
        }
        return false
    }

    private func fetchDataSync(from url: URL, acceptJSON: Bool = false, timeout: TimeInterval = 30.0) throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("NVGPUMonitor/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")
        if acceptJSON {
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        }
        let sem = DispatchSemaphore(value: 0)
        var outData: Data?
        var outErr: Error?
        var statusCode = 0
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            if let http = resp as? HTTPURLResponse {
                statusCode = http.statusCode
            }
            outData = data
            outErr = err
            sem.signal()
        }
        task.resume()
        sem.wait()
        if let err = outErr {
            throw err
        }
        guard (200..<300).contains(statusCode), let data = outData else {
            throw NSError(domain: "NVGPUUpdate", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(statusCode) from \(url.host ?? "GitHub")"])
        }
        return data
    }

    private func downloadFileSync(from url: URL, to dstURL: URL, timeout: TimeInterval = 600.0) throws {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("NVGPUMonitor/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var tmpURL: URL?
        var outErr: Error?
        var statusCode = 0
        let task = URLSession.shared.downloadTask(with: req) { loc, resp, err in
            if let http = resp as? HTTPURLResponse {
                statusCode = http.statusCode
            }
            if let loc = loc, err == nil, (200..<300).contains(statusCode) {
                do {
                    try? FileManager.default.removeItem(at: dstURL)
                    try FileManager.default.moveItem(at: loc, to: dstURL)
                    tmpURL = dstURL
                } catch {
                    outErr = error
                }
            } else {
                outErr = err
            }
            sem.signal()
        }
        task.resume()
        sem.wait()
        if let err = outErr {
            throw err
        }
        guard (200..<300).contains(statusCode), tmpURL != nil else {
            throw NSError(domain: "NVGPUUpdate", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(statusCode))"])
        }
    }

    private func fetchLatestGitHubRelease() throws -> GitHubReleaseInfo {
        var lastError: Error?
        for endpoint in releaseAPIEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            do {
                let data = try fetchDataSync(from: url, acceptJSON: true, timeout: 20.0)
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tagName = obj["tag_name"] as? String,
                      let assets = obj["assets"] as? [[String: Any]] else {
                    throw NSError(domain: "NVGPUUpdate", code: -1, userInfo: [NSLocalizedDescriptionKey: "Malformed GitHub release response"])
                }
                var ver = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
                if ver.hasPrefix("v") || ver.hasPrefix("V") { ver.removeFirst() }
                let title = (obj["name"] as? String) ?? "NVGPU for macOS v\(ver)"
                let notes = (obj["body"] as? String) ?? ""
                let htmlURL = (obj["html_url"] as? String) ?? "https://github.com/roman01la/nvgpu-installer/releases"

                var foundPkgName: String?
                var foundPkgURL: URL?
                var foundInlineSHA: String?
                var shaAssetMap: [String: URL] = [:]

                for asset in assets {
                    guard let name = asset["name"] as? String,
                          let dlStr = asset["browser_download_url"] as? String,
                          let dlURL = URL(string: dlStr) else { continue }
                    if name.hasSuffix(".pkg.sha256") {
                        shaAssetMap[name] = dlURL
                    } else if name.hasPrefix("NVGPU-macOS-") && name.hasSuffix(".pkg") && !name.hasSuffix("-full.pkg") {
                        foundPkgName = name
                        foundPkgURL = dlURL
                        if let dig = asset["digest"] as? String, dig.lowercased().hasPrefix("sha256:") {
                            let hex = String(dig.dropFirst("sha256:".count)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            if hex.count == 64 {
                                foundInlineSHA = hex
                            }
                        }
                    }
                }

                guard let pkgName = foundPkgName, let pkgURL = foundPkgURL else {
                    throw NSError(domain: "NVGPUUpdate", code: -2, userInfo: [NSLocalizedDescriptionKey: "No macOS .pkg asset attached to release \(tagName)"])
                }
                return GitHubReleaseInfo(
                    tagName: tagName,
                    version: ver,
                    title: title,
                    notes: notes,
                    htmlURL: htmlURL,
                    pkgName: pkgName,
                    pkgDownloadURL: pkgURL,
                    sha256DownloadURL: shaAssetMap["\(pkgName).sha256"],
                    inlineSHA256: foundInlineSHA
                )
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(domain: "NVGPUUpdate", code: -3, userInfo: [NSLocalizedDescriptionKey: "Unable to reach GitHub Releases"])
    }

    private func sha256Hex(ofFile path: String) throws -> String {
        let url = URL(fileURLWithPath: path)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func stageAndVerifyRelease(_ rel: GitHubReleaseInfo) throws -> (String, String) {
        if stagedUpdateTag == rel.tagName,
           let existingPkg = stagedUpdatePkgPath,
           let existingDir = stagedUpdateDirPath,
           FileManager.default.fileExists(atPath: existingPkg) {
            return (existingPkg, existingDir)
        }

        var expectedSHA = rel.inlineSHA256
        if expectedSHA == nil, let shaURL = rel.sha256DownloadURL {
            let shaData = try fetchDataSync(from: shaURL, acceptJSON: false, timeout: 20.0)
            if let shaTxt = String(data: shaData, encoding: .utf8),
               let tok = shaTxt.split(whereSeparator: { $0.isWhitespace }).first {
                let cand = String(tok).lowercased()
                if cand.count == 64 {
                    expectedSHA = cand
                }
            }
        }

        let fm = FileManager.default
        try fm.createDirectory(atPath: cacheDirPath, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stageDir = (cacheDirPath as NSString).appendingPathComponent("update-\(UUID().uuidString)")
        try fm.createDirectory(atPath: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let pkgPath = (stageDir as NSString).appendingPathComponent(rel.pkgName)

        do {
            try downloadFileSync(from: rel.pkgDownloadURL, to: URL(fileURLWithPath: pkgPath))
            let actualSHA = try sha256Hex(ofFile: pkgPath)
            if let exp = expectedSHA, actualSHA.lowercased() != exp.lowercased() {
                throw NSError(
                    domain: "NVGPUUpdate",
                    code: -10,
                    userInfo: [NSLocalizedDescriptionKey: "SHA-256 mismatch for \(rel.pkgName) (expected \(exp.prefix(12))…, got \(actualSHA.prefix(12))…)"]
                )
            }
        } catch {
            try? fm.removeItem(atPath: stageDir)
            throw error
        }

        if let oldDir = stagedUpdateDirPath, oldDir != stageDir {
            try? fm.removeItem(atPath: oldDir)
        }
        stagedUpdateDirPath = stageDir
        stagedUpdatePkgPath = pkgPath
        stagedUpdateTag = rel.tagName
        return (pkgPath, stageDir)
    }

    @objc private func checkForUpdatesManual() {
        guard !isInstallingRuntime && !isCheckingOrInstallingUpdate else { return }

        if let rel = availableUpdate {
            presentUpdateDialog(rel, isAutomatic: false)
            return
        }

        isCheckingOrInstallingUpdate = true
        syncUpdateMenuItemTitle()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let rel = try self.fetchLatestGitHubRelease()
                DispatchQueue.main.async {
                    self.isCheckingOrInstallingUpdate = false
                    if self.isNewerVersion(remote: rel.version, than: self.currentAppVersion) {
                        self.availableUpdate = rel
                        self.syncUpdateMenuItemTitle()
                        self.presentUpdateDialog(rel, isAutomatic: false)
                    } else {
                        self.availableUpdate = nil
                        self.syncUpdateMenuItemTitle()
                        self.showAlert(
                            title: "You're Up to Date",
                            message: "NVGPU for macOS v\(self.currentAppVersion) is currently the latest version available."
                        )
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.isCheckingOrInstallingUpdate = false
                    self.syncUpdateMenuItemTitle()
                    self.showAlert(
                        title: "Update Check Failed",
                        message: error.localizedDescription,
                        style: .warning
                    )
                }
            }
        }
    }

    private func performBackgroundUpdateTick() {
        guard isAutoUpdateEnabled() else { return }
        guard !isInstallingRuntime && !isCheckingOrInstallingUpdate else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            guard let rel = try? self.fetchLatestGitHubRelease(),
                  self.isNewerVersion(remote: rel.version, than: self.currentAppVersion) else {
                return
            }

            DispatchQueue.main.async {
                self.availableUpdate = rel
                self.syncUpdateMenuItemTitle()
            }

            // Stage & verify silently in the background so installation is instant when idle
            guard let _ = try? self.stageAndVerifyRelease(rel) else { return }

            DispatchQueue.main.async {
                if self.isEgpuIdleForMaintenance() && self.skippedAutoPromptTag != rel.tagName {
                    self.promptToInstallStagedAutoUpdate(rel)
                }
            }
        }
    }

    private func promptToInstallStagedAutoUpdate(_ rel: GitHubReleaseInfo) {
        guard skippedAutoPromptTag != rel.tagName else { return }
        skippedAutoPromptTag = rel.tagName
        presentUpdateDialog(rel, isAutomatic: true)
    }

    private func presentUpdateDialog(_ rel: GitHubReleaseInfo, isAutomatic: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        let stagedReady = (stagedUpdateTag == rel.tagName && stagedUpdatePkgPath != nil)
        alert.messageText = isAutomatic
            ? "NVGPU Update Ready to Install (v\(rel.version))"
            : "NVGPU Update Available — v\(rel.version)"
        alert.informativeText = stagedReady
            ? "Installed: v\(currentAppVersion) → New: v\(rel.version) (downloaded & SHA-256 verified)."
            : "Installed: v\(currentAppVersion) → New: v\(rel.version)."

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 210))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 505, height: 210))
        tv.isEditable = false
        tv.font = NSFont.systemFont(ofSize: 12.0)
        tv.string = rel.notes.isEmpty ? rel.title : rel.notes
        scroll.documentView = tv
        alert.accessoryView = scroll

        alert.addButton(withTitle: "Install Update")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "View on GitHub")

        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            installReleaseUpdate(rel)
        } else if resp == .alertSecondButtonReturn {
            skippedAutoPromptTag = rel.tagName
        } else if resp == .alertThirdButtonReturn, let u = URL(string: rel.htmlURL) {
            skippedAutoPromptTag = rel.tagName
            NSWorkspace.shared.open(u)
        }
    }

    private func installReleaseUpdate(_ rel: GitHubReleaseInfo) {
        guard !isCheckingOrInstallingUpdate && !isInstallingRuntime else { return }
        if !vmPids().isEmpty || !brokerPids().isEmpty {
            showAlert(
                title: "eGPU Is Active",
                message: "Click \"Stop eGPU Safely (SIGTERM)\" and wait for the eGPU to become idle before installing NVGPU v\(rel.version).",
                style: .warning
            )
            return
        }

        isCheckingOrInstallingUpdate = true
        rebuildSteamMenus()
        refreshStatus()

        let oldAppVer = currentAppVersion
        let oldKextVer = installedKextVersion()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let (pkgPath, stageDir) = try self.stageAndVerifyRelease(rel)
                if !self.vmPids().isEmpty || !self.brokerPids().isEmpty {
                    throw NSError(domain: "NVGPUUpdate", code: -20, userInfo: [NSLocalizedDescriptionKey: "eGPU became active during download. Stop the active session safely before installing."])
                }

                try? FileManager.default.createDirectory(atPath: self.cacheDirPath, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let markerBody = "\(oldAppVer)\n\(oldKextVer)\n"
                try? markerBody.write(toFile: self.updatedFromMarkerPath, atomically: true, encoding: .utf8)

                // Run installer under nohup so menubar postinstall relaunching NVGPU Monitor never interrupts installer
                let sqPkg = pkgPath.replacingOccurrences(of: "'", with: "'\\''")
                let sqDir = stageDir.replacingOccurrences(of: "'", with: "'\\''")
                let sqLog = self.updateLog.replacingOccurrences(of: "'", with: "'\\''")
                let cmd = "/usr/bin/nohup /bin/sh -c '/usr/sbin/installer -pkg '\\''\(sqPkg)'\\'' -target / > '\\''\(sqLog)'\\'' 2>&1; rc=$?; rm -rf '\\''\(sqDir)'\\''; exit $rc'"
                let (ok, errMsg) = self.runAdminShell(cmd)

                DispatchQueue.main.async {
                    self.isCheckingOrInstallingUpdate = false
                    self.rebuildSteamMenus()
                    self.refreshStatus()
                    if !ok {
                        try? FileManager.default.removeItem(atPath: self.updatedFromMarkerPath)
                        if !errMsg.lowercased().contains("canceled") && !errMsg.lowercased().contains("cancelled") {
                            let snippet = self.tailFile(self.updateLog, maxLines: 14)
                            self.showAlert(
                                title: "Update Installation Failed",
                                message: snippet.isEmpty ? errMsg : snippet,
                                style: .critical
                            )
                        }
                    } else {
                        // Normally menubar postinstall has already replaced this process with the new build
                        self.stagedUpdatePkgPath = nil
                        self.stagedUpdateDirPath = nil
                        self.stagedUpdateTag = nil
                        self.availableUpdate = nil
                        self.syncUpdateMenuItemTitle()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.isCheckingOrInstallingUpdate = false
                    self.rebuildSteamMenus()
                    self.refreshStatus()
                    self.showAlert(
                        title: "Update Download / Verification Failed",
                        message: error.localizedDescription,
                        style: .critical
                    )
                }
            }
        }
    }

    private func handlePostUpdateBannerIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: updatedFromMarkerPath),
              let raw = try? String(contentsOfFile: updatedFromMarkerPath, encoding: .utf8) else {
            return
        }
        try? fm.removeItem(atPath: updatedFromMarkerPath)
        let parts = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let oldAppVer = parts.first ?? ""
        let oldKextVer = parts.count > 1 ? parts[1] : ""
        guard !oldAppVer.isEmpty, oldAppVer != currentAppVersion else { return }

        let newKextVer = installedKextVersion()
        if !oldKextVer.isEmpty && !newKextVer.isEmpty && oldKextVer != newKextVer {
            showAlert(
                title: "Updated to NVGPU v\(currentAppVersion) — Reboot Required",
                message: "NVGPUDirect.kext was updated (v\(oldKextVer) → v\(newKextVer)). Reboot macOS once to activate the updated kernel extension.",
                style: .informational
            )
        } else {
            showAlert(
                title: "Updated to NVGPU v\(currentAppVersion)",
                message: "Update complete (from v\(oldAppVer)). NVGPUDirect.kext v\(newKextVer.isEmpty ? "1.2.4" : newKextVer) did not change, so no reboot is required."
            )
        }
    }

    // MARK: - Native Admin & Diagnostics Actions

    private func runAdminShell(_ shellCmd: String) -> (Bool, String) {
        let escaped = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"
        var errInfo: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            return (false, "Could not create AppleScript.")
        }
        let result = script.executeAndReturnError(&errInfo)
        if let err = errInfo {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? "Authentication cancelled or command failed."
            return (false, msg)
        }
        return (true, result.stringValue ?? "")
    }

    @objc private func runDoctor() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let (rc, out) = self.runShell([self.nvgpuCli, "doctor"])
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = (rc == 0) ? .informational : .warning
                alert.messageText = (rc == 0) ? "NVGPU Diagnostics — READY" : "NVGPU Diagnostics — Action Required"
                alert.informativeText = "System check report:"

                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 240))
                scroll.hasVerticalScroller = true
                scroll.borderType = .bezelBorder
                let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 505, height: 240))
                tv.isEditable = false
                tv.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
                tv.string = out.trimmingCharacters(in: .whitespacesAndNewlines)
                scroll.documentView = tv
                alert.accessoryView = scroll

                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Copy Report")
                if alert.runModal() == .alertSecondButtonReturn {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(out, forType: .string)
                }
            }
        }
    }

    @objc private func openEgpuLog() {
        let fm = FileManager.default
        var newestPath: String?
        var newestDate: Date = .distantPast
        for path in candidateLogs {
            guard fm.fileExists(atPath: path),
                  let attrs = try? fm.attributesOfItem(atPath: path),
                  let mdate = attrs[.modificationDate] as? Date else { continue }
            if mdate > newestDate {
                newestDate = mdate
                newestPath = path
            }
        }
        if let logPath = newestPath {
            NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
        } else {
            showAlert(title: "No eGPU Logs Yet", message: "Logs will appear after you launch Steam, a game, or runtime setup.")
        }
    }

    @objc private func openUninstaller() {
        if !vmPids().isEmpty || !brokerPids().isEmpty {
            showAlert(
                title: "eGPU Is Active",
                message: "Click \"Stop eGPU Safely (SIGTERM)\" and wait until the eGPU is idle before uninstalling NVGPU.",
                style: .warning
            )
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Uninstall NVGPU for macOS?"
        confirm.informativeText = "This will unload and remove NVGPUDirect.kext, rebuild the Auxiliary Kernel Collection, and delete /Library/Application Support/NVGPU, /usr/local/bin/nvgpu, and NVGPU Monitor.app."
        confirm.addButton(withTitle: "Uninstall")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let (ok, errMsg) = self.runAdminShell("\(self.nvgpuCli) uninstall --from-gui")
            DispatchQueue.main.async {
                if ok {
                    try? FileManager.default.removeItem(atPath: self.launchAgentPath)
                    try? FileManager.default.removeItem(atPath: self.cacheDirPath)
                    self.showAlert(
                        title: "NVGPU Uninstalled",
                        message: "All NVGPU files were removed. Reboot macOS to finish removing NVGPUDirect.kext from the Auxiliary Kernel Collection."
                    )
                    NSApp.terminate(nil)
                } else if !errMsg.lowercased().contains("canceled") && !errMsg.lowercased().contains("cancelled") {
                    self.showAlert(title: "Uninstall Failed", message: errMsg, style: .critical)
                }
            }
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let fm = FileManager.default
        if fm.fileExists(atPath: launchAgentPath) {
            try? fm.removeItem(atPath: launchAgentPath)
            loginItem.state = .off
        } else {
            let dir = (launchAgentPath as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key>
                <string>com.local.nvgpu.monitor</string>
                <key>ProgramArguments</key>
                <array>
                    <string>/Applications/NVGPU Monitor.app/Contents/MacOS/NVGPU Monitor</string>
                </array>
                <key>RunAtLoad</key>
                <true/>
            </dict>
            </plist>
            """
            try? plist.write(toFile: launchAgentPath, atomically: true, encoding: .utf8)
            loginItem.state = .on
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = NVGPUMonitorApp()
app.delegate = delegate
app.run()
