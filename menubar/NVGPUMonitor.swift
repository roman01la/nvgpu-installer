import Cocoa
import CryptoKit
import Darwin
import Foundation
import IOKit
import IOKit.kext
import IOKit.pwr_mgt
import MachO
import ServiceManagement
import UniformTypeIdentifiers

private struct ProblemReport: Equatable {
    let title: String
    let summary: String
    let detail: String
    let logPath: String?
    let isPersistentKextNotice: Bool
}

private struct KextInspectionResult: Equatable {
    let attached: Bool
    let pciPresent: Bool
    let gpuModelName: String
    let needsRebootForUpdate: Bool
    let needsLoadOrReboot: Bool
    let detailMessage: String?
    let directClientNames: [String]
}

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
    private var openMenuTelemetryTimer: Timer?
    private var updateTimer: Timer?

    private var hotplugNotifyPort: IONotificationPortRef?
    private var hotplugAddedIter: io_iterator_t = 0
    private var hotplugRemovedIter: io_iterator_t = 0

    private var tmpWatchFD: Int32 = -1
    private var tmpWatchSource: DispatchSourceFileSystemObject?
    private var lastSocketSignature: String = ""
    private var pendingSocketRefreshWork: DispatchWorkItem?

    private var hudShmPtr: UnsafeMutableRawPointer?
    private var hudShmSize: Int = 0
    private var hudActiveIncremented = false
    private var prevPsoCompiledTotal: UInt32?
    private var psoCompilingHoldUntil: Date?
    private var isPsoCurrentlyCompiling = false
    private var baseActiveStatusHeader: String?
    private var startingClearWork: DispatchWorkItem?
    private var bootCrashPausedAutoStart = false
    private var lastProblem: ProblemReport?
    private var kextProblem: ProblemReport?
    private var isMenuCurrentlyOpen = false

    private let mainMenuFixedWidth: CGFloat = 336.0
    private let subMenuFixedWidth: CGFloat = 268.0
    private lazy var calibratedMainChromePad: CGFloat = measureMenuChromePad(hasState: true, hasKeyEq: true, hasSubmenu: true)
    private lazy var calibratedSubChromePad: CGFloat = measureMenuChromePad(hasState: true, hasKeyEq: false, hasSubmenu: false)
    private lazy var calibratedNestedSubChromePad: CGFloat = measureMenuChromePad(hasState: true, hasKeyEq: false, hasSubmenu: true)

    private let statusHeaderItem = NSMenuItem(title: "Checking eGPU status…", action: nil, keyEquivalent: "")
    private let hwDetailItem = NSMenuItem(title: "Hardware: —", action: nil, keyEquivalent: "")
    private let telemetryDetailItem = NSMenuItem(title: "Telemetry: —", action: nil, keyEquivalent: "")
    private let shaderDetailItem = NSMenuItem(title: "Shaders: —", action: nil, keyEquivalent: "")
    private let inUseDetailItem = NSMenuItem(title: "In use by —", action: nil, keyEquivalent: "")
    private let fwDetailItem = NSMenuItem(title: "Runtime: —", action: nil, keyEquivalent: "")
    private let kextNoticeItem = NSMenuItem(title: "Restart Mac to finish NVGPUDirect.kext update", action: nil, keyEquivalent: "")
    private let whatWentWrongItem = NSMenuItem(title: "What Went Wrong…", action: #selector(showWhatWentWrong), keyEquivalent: "")

    private let launchSteamItem = NSMenuItem(title: "Launch Steam on eGPU", action: #selector(launchSteamOnEGPU), keyEquivalent: "")
    private let launchGameMenuItem = NSMenuItem(title: "Launch Game on eGPU", action: nil, keyEquivalent: "")
    private let launchGameSub = NSMenu()
    private let steamInstallMenuItem = NSMenuItem(title: "Steam Installation: Auto", action: nil, keyEquivalent: "")
    private let steamInstallSub = NSMenu()
    private let computeMenuItem = NSMenuItem(title: "Compute (PyTorch / CUDA 13)", action: nil, keyEquivalent: "")
    private let computeSub = NSMenu()
    private let computeStartStopItem = NSMenuItem(title: "Start Compute VM", action: #selector(toggleComputeVM), keyEquivalent: "")
    private let computeInitItem = NSMenuItem(title: "Initialize Python/PyTorch Compute Runtime…", action: #selector(initComputeRuntime), keyEquivalent: "")
    private let computeProfileMenuItem = NSMenuItem(title: "Install Compute Profile", action: nil, keyEquivalent: "")
    private let computeProfileSub = NSMenu()
    private let computeLlamaServerItem = NSMenuItem(title: "Launch Hybrid LLM Server (8080)…", action: #selector(launchHybridLLMServer), keyEquivalent: "")
    private let computeShellItem = NSMenuItem(title: "Open Compute Shell (Terminal)", action: #selector(openComputeShell), keyEquivalent: "")
    private let computeJupyterItem = NSMenuItem(title: "Launch JupyterLab (localhost:8888)", action: #selector(launchJupyterLab), keyEquivalent: "")
    private let computeComfyItem = NSMenuItem(title: "Launch ComfyUI (localhost:8188)", action: #selector(launchComfyUI), keyEquivalent: "")
    private let copyCudaEnvItem = NSMenuItem(title: "Copy CUDA 13 Shell Environment", action: #selector(copyCudaEnv), keyEquivalent: "")
    private let displayAudioMenuItem = NSMenuItem(title: "External Monitor & Audio", action: nil, keyEquivalent: "")
    private let displayAudioSub = NSMenu()
    private let extendDesktopItem = NSMenuItem(title: "Extend Desktop to eGPU Monitor", action: #selector(toggleExternalDesktop), keyEquivalent: "")
    private let probeMonitorsItem = NSMenuItem(title: "List Connected eGPU Monitors…", action: #selector(probeExternalMonitors), keyEquivalent: "")
    private let cleanDisplaysItem = NSMenuItem(title: "Clean Stale Virtual Displays…", action: #selector(cleanStaleDisplays), keyEquivalent: "")
    private let toggleSoundItem = NSMenuItem(title: "Enable HDMI / DisplayPort Audio", action: #selector(toggleHdmiDpAudio), keyEquivalent: "")
    private let copyVideoCmdItem = NSMenuItem(title: "Copy VideoToolbox (NVENC/NVDEC) Command", action: #selector(copyVideoToolboxCmd), keyEquivalent: "")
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
    private let kextBundleId = "com.local.driver.NVGPUDirect"
    private let kextInfoPlist = "/Library/Extensions/NVGPUDirect.kext/Contents/Info.plist"
    private let kextExecutablePath = "/Library/Extensions/NVGPUDirect.kext/Contents/MacOS/NVGPUDirect"
    private let sessionLog = "/tmp/nvgpu_session.log"
    private let setupLog = "/tmp/nvgpu_setup.log"
    private let updateLog = "/tmp/nvgpu_update.log"
    private let vkdSock = "/tmp/nvk_vkd.sock"
    private let brokerSock = "/tmp/nvgpu_rtx5070.sock"
    private let computeSock = "/tmp/nvgpu_compute.sock"
    private let candidateLogs = [
        "/tmp/nvgpu_session.log",
        "/tmp/nvvm_compute.log",
        "/tmp/nvvm_vkd.log",
        "/tmp/sikarugir-rtx5070-nv-vm.log",
        "/tmp/nvgpu_broker.log",
        "/tmp/nvgpu_broker_sikarugir.log",
        "/tmp/nvgpu_desktop.log",
        "/tmp/nvgpu_audiod.log",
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
        case warning
    }

    private var iconCache: [StatusIconState: NSImage] = [:]

    private let settingsPath = (NSHomeDirectory() as NSString).appendingPathComponent(".config/nvgpu/settings.conf")
    private let launchAgentPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/com.local.nvgpu.monitor.plist")
    private let cacheDirPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/com.local.nvgpu.monitor")
    private var updatedFromMarkerPath: String {
        return (cacheDirPath as NSString).appendingPathComponent("updated_from.txt")
    }
    private var startingBootMarkerPath: String {
        return (cacheDirPath as NSString).appendingPathComponent("starting_boot_session.txt")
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
        migrateAndSyncLoginItemOnLaunch()
        checkBootCrashCircuitBreaker()
        refreshSteamDiscovery()
        setupMenu()
        registerSleepProtection()
        registerHotplugNotifications()
        registerSocketDirectoryMonitor()
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWorkspaceWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        refreshStatus()
        updateTimer = Timer.scheduledTimer(withTimeInterval: 21600.0, repeats: true) { [weak self] _ in
            self?.performBackgroundUpdateTick()
        }
        updateTimer?.tolerance = 600.0

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self = self else { return }
            self.handlePostUpdateBannerIfNeeded()
            if !self.bootCrashPausedAutoStart {
                self.triggerInitialRuntimeSetupIfNeeded()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopOpenMenuTelemetry()
        clearGpuStartingMarker()
        updateTimer?.invalidate()
        pendingSocketRefreshWork?.cancel()
        tmpWatchSource?.cancel()
        tmpWatchSource = nil
        if hotplugAddedIter != 0 {
            IOObjectRelease(hotplugAddedIter)
            hotplugAddedIter = 0
        }
        if hotplugRemovedIter != 0 {
            IOObjectRelease(hotplugRemovedIter)
            hotplugRemovedIter = 0
        }
        if let hpPort = hotplugNotifyPort {
            IONotificationPortDestroy(hpPort)
            hotplugNotifyPort = nil
        }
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

    @objc private func handleWorkspaceWake() {
        refreshStatus()
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === mainMenu {
            isMenuCurrentlyOpen = true
            loadSettings()
            syncLoginItemMenuState()
            syncSettingsMenuState()
            rebuildSteamMenus()
            refreshSteamDiscoveryAsync()
            refreshStatus()
            startOpenMenuTelemetry()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === mainMenu {
            isMenuCurrentlyOpen = false
            stopOpenMenuTelemetry()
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
        if let loginPref = settings["launch_at_login"], !loginPref.isEmpty {
            lines.append("launch_at_login=\(loginPref)")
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
        setMenuTitle(upscaleMenuItem, "MetalFX Upscaling: \(upLabel)")
        for (val, item) in upscaleItems { item.state = (up == val) ? .on : .off }
        for (val, item) in casItems { item.state = (cas == val) ? .on : .off }

        let fgLabel: String
        switch fg {
        case "on":  fgLabel = "Always On"
        case "off": fgLabel = "Off"
        default:    fgLabel = "Auto"
        }
        setMenuTitle(fgMenuItem, "Laptop Frame Generation: \(fgLabel)")
        for (val, item) in fgItems { item.state = (fg == val) ? .on : .off }

        let hudLabel: String
        switch hud {
        case "tl": hudLabel = "Top-Left"
        case "tr": hudLabel = "Top-Right"
        case "bl": hudLabel = "Bottom-Left"
        case "br": hudLabel = "Bottom-Right"
        default:   hudLabel = "Off"
        }
        setMenuTitle(hudMenuItem, "Performance Overlay: \(hudLabel)", tooltip: "Performance Overlay (HUD): \(hudLabel)")
        for (val, item) in hudItems { item.state = (hud == val) ? .on : .off }

        autoUpdateItem.state = isAutoUpdateEnabled() ? .on : .off
        syncUpdateMenuItemTitle()
    }

    private func syncUpdateMenuItemTitle() {
        if isCheckingOrInstallingUpdate {
            setMenuTitle(checkUpdatesItem, "Updating NVGPU…")
            checkUpdatesItem.isEnabled = false
        } else if let rel = availableUpdate {
            setMenuTitle(checkUpdatesItem, "Update Available (v\(rel.version)) — Install…")
            checkUpdatesItem.isEnabled = !isInstallingRuntime
        } else {
            setMenuTitle(checkUpdatesItem, "Check for Updates… (v\(currentAppVersion))")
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

    private func refreshSteamDiscoveryAsync() {
        let savedSteamApp = settings["steam_app"] ?? ""
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let wrappers = self.discoverSteamWrappers()
            let chosen: SteamWrapper?
            if !savedSteamApp.isEmpty,
               let custom = self.resolveWrapper(at: savedSteamApp, requireSteam: false) {
                chosen = custom
            } else {
                chosen = wrappers.first
            }
            let games = self.discoverInstalledGames(for: chosen)
            DispatchQueue.main.async {
                self.detectedWrappers = wrappers
                self.activeWrapper = chosen
                self.activeGames = games
                self.rebuildSteamMenus()
            }
        }
    }

    private func rebuildSteamMenus() {
        let busy = isInstallingRuntime || isCheckingOrInstallingUpdate
        if let w = activeWrapper, w.steamExe != nil {
            setMenuTitle(launchSteamItem, "Launch Steam on eGPU", tooltip: w.appPath)
            launchSteamItem.isEnabled = !busy
        } else {
            setMenuTitle(
                launchSteamItem,
                "Steam Wrapper Not Found — Select Below…",
                tooltip: "Install Sikarugir/Kegworks Steam.app or select a wrapper under Steam Installation"
            )
            launchSteamItem.isEnabled = false
        }

        launchGameSub.removeAllItems()
        launchGameSub.minimumWidth = subMenuFixedWidth
        if activeGames.isEmpty {
            let empty = NSMenuItem(title: "No Steam Games Found", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            setMenuTitle(empty, "No Steam Games Found", menuWidth: subMenuFixedWidth)
            launchGameSub.addItem(empty)
        } else {
            for game in activeGames {
                let gi = NSMenuItem(title: game.name, action: #selector(launchSteamGame(_:)), keyEquivalent: "")
                gi.target = self
                gi.representedObject = [game.appid, game.name]
                gi.isEnabled = !busy
                setMenuTitle(gi, game.name, menuWidth: subMenuFixedWidth, tooltip: "\(game.name) (AppID \(game.appid))")
                launchGameSub.addItem(gi)
            }
        }
        launchGameSub.addItem(NSMenuItem.separator())
        let runExeItem = NSMenuItem(title: "Run Windows .exe on eGPU…", action: #selector(runWindowsExe), keyEquivalent: "")
        runExeItem.target = self
        runExeItem.isEnabled = !busy && activeWrapper != nil
        setMenuTitle(runExeItem, "Run Windows .exe on eGPU…", menuWidth: subMenuFixedWidth)
        launchGameSub.addItem(runExeItem)

        steamInstallSub.removeAllItems()
        steamInstallSub.minimumWidth = subMenuFixedWidth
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
        setMenuTitle(autoItem, autoTitle, menuWidth: subMenuFixedWidth)
        steamInstallSub.addItem(autoItem)

        if !detectedWrappers.isEmpty {
            steamInstallSub.addItem(NSMenuItem.separator())
            for w in detectedWrappers {
                let wi = NSMenuItem(title: w.displayName, action: #selector(selectSteamWrapper(_:)), keyEquivalent: "")
                wi.target = self
                wi.representedObject = w.appPath
                wi.state = (savedPath == w.appPath) ? .on : .off
                setMenuTitle(wi, w.displayName, menuWidth: subMenuFixedWidth, tooltip: w.appPath)
                steamInstallSub.addItem(wi)
            }
        }

        if !savedPath.isEmpty && !detectedWrappers.contains(where: { $0.appPath == savedPath }) {
            let short = ((savedPath as NSString).lastPathComponent as NSString).deletingPathExtension
            let customTitle = "\(short) (Custom)"
            let customItem = NSMenuItem(title: customTitle, action: nil, keyEquivalent: "")
            customItem.state = .on
            setMenuTitle(customItem, customTitle, menuWidth: subMenuFixedWidth, tooltip: savedPath)
            steamInstallSub.addItem(customItem)
        }

        steamInstallSub.addItem(NSMenuItem.separator())
        let chooseItem = NSMenuItem(title: "Choose Steam / Wine Wrapper (.app)…", action: #selector(chooseSteamWrapper), keyEquivalent: "")
        chooseItem.target = self
        setMenuTitle(chooseItem, "Choose Steam / Wine Wrapper (.app)…", menuWidth: subMenuFixedWidth)
        steamInstallSub.addItem(chooseItem)

        if let w = activeWrapper {
            setMenuTitle(steamInstallMenuItem, "Steam Installation: \(w.displayName)", tooltip: w.appPath)
        } else {
            setMenuTitle(steamInstallMenuItem, "Steam Installation: Not Found")
        }
    }

    // MARK: - Fixed-Width Menu Sizing & Truncation

    private func measureMenuChromePad(hasState: Bool, hasKeyEq: Bool, hasSubmenu: Bool) -> CGFloat {
        let probeMenu = NSMenu()
        if hasState {
            let st = NSMenuItem(title: "x", action: nil, keyEquivalent: "")
            st.state = .on
            probeMenu.addItem(st)
        }
        if hasKeyEq {
            probeMenu.addItem(NSMenuItem(title: "x", action: nil, keyEquivalent: "q"))
        }
        let sample = String(repeating: "M", count: 24)
        let row = NSMenuItem(title: sample, action: nil, keyEquivalent: "")
        if hasSubmenu {
            row.submenu = NSMenu()
        }
        probeMenu.addItem(row)
        let font = NSFont.menuFont(ofSize: 0)
        let textW = (sample as NSString).size(withAttributes: [.font: font]).width
        let rawPad = max(36.0, probeMenu.size.width - textW)
        return ceil(rawPad) + 4.0
    }

    private func fitMenuText(_ text: String, maxTextWidth: CGFloat, font: NSFont) -> String {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        if (text as NSString).size(withAttributes: attrs).width <= maxTextWidth {
            return text
        }
        let chars = Array(text)
        var lo = 0
        var hi = chars.count
        var best = "…"
        while lo <= hi {
            let mid = (lo + hi) / 2
            let prefix = String(chars.prefix(mid)).trimmingCharacters(in: .whitespaces)
            let candidate = prefix.isEmpty ? "…" : "\(prefix)…"
            if (candidate as NSString).size(withAttributes: attrs).width <= maxTextWidth {
                best = candidate
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best
    }

    private func setMenuTitle(_ item: NSMenuItem, _ fullTitle: String, menuWidth: CGFloat? = nil, tooltip: String? = nil) {
        let targetWidth = menuWidth ?? mainMenuFixedWidth
        let chromePad: CGFloat
        if targetWidth == mainMenuFixedWidth {
            chromePad = calibratedMainChromePad
        } else if item.hasSubmenu || item.submenu != nil {
            chromePad = calibratedNestedSubChromePad
        } else {
            chromePad = calibratedSubChromePad
        }
        let font = NSFont.menuFont(ofSize: 0)
        let fitted = fitMenuText(fullTitle, maxTextWidth: max(80.0, targetWidth - chromePad), font: font)
        item.title = fitted
        if let tip = tooltip {
            item.toolTip = tip
        } else if fitted != fullTitle {
            item.toolTip = fullTitle
        } else {
            item.toolTip = nil
        }
    }

    private func clampAllMenuItems(_ menu: NSMenu, width: CGFloat) {
        menu.minimumWidth = width
        for item in menu.items where !item.isSeparatorItem {
            let existingTip = item.toolTip
            setMenuTitle(item, item.title, menuWidth: width, tooltip: existingTip)
        }
    }

    // MARK: - Menu Setup

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setStatusIcon(state: .disconnected, tooltip: "Checking eGPU status…")

        let menu = NSMenu()
        menu.minimumWidth = mainMenuFixedWidth
        menu.delegate = self
        mainMenu = menu

        statusHeaderItem.isEnabled = false
        hwDetailItem.isEnabled = false
        telemetryDetailItem.isEnabled = false
        telemetryDetailItem.isHidden = true
        shaderDetailItem.isEnabled = false
        shaderDetailItem.isHidden = true
        inUseDetailItem.isEnabled = false
        inUseDetailItem.isHidden = true
        fwDetailItem.isEnabled = false
        kextNoticeItem.target = self
        kextNoticeItem.action = #selector(showWhatWentWrong)
        kextNoticeItem.isEnabled = true
        kextNoticeItem.isHidden = true
        whatWentWrongItem.target = self
        whatWentWrongItem.isHidden = true
        menu.addItem(statusHeaderItem)
        menu.addItem(hwDetailItem)
        menu.addItem(telemetryDetailItem)
        menu.addItem(shaderDetailItem)
        menu.addItem(inUseDetailItem)
        menu.addItem(fwDetailItem)
        menu.addItem(kextNoticeItem)
        menu.addItem(whatWentWrongItem)
        menu.addItem(NSMenuItem.separator())

        launchSteamItem.target = self
        menu.addItem(launchSteamItem)
        launchGameMenuItem.submenu = launchGameSub
        menu.addItem(launchGameMenuItem)
        steamInstallMenuItem.submenu = steamInstallSub
        menu.addItem(steamInstallMenuItem)
        rebuildSteamMenus()

        // Compute (PyTorch / Triton / CUDA 13 / Hybrid LLM) submenu
        computeStartStopItem.target = self
        computeInitItem.target = self
        computeLlamaServerItem.target = self
        computeShellItem.target = self
        computeJupyterItem.target = self
        computeComfyItem.target = self
        copyCudaEnvItem.target = self

        let profileSpecs: [(String, String)] = [
            ("Core PyTorch + Triton", "default"),
            ("ComfyUI", "comfyui"),
            ("JupyterLab", "jupyter"),
            ("vLLM", "vllm"),
        ]
        for (label, prof) in profileSpecs {
            let pItem = NSMenuItem(title: label, action: #selector(installComputeProfile(_:)), keyEquivalent: "")
            pItem.target = self
            pItem.representedObject = prof
            computeProfileSub.addItem(pItem)
        }
        computeProfileMenuItem.submenu = computeProfileSub

        computeSub.addItem(computeStartStopItem)
        computeSub.addItem(computeShellItem)
        computeSub.addItem(NSMenuItem.separator())
        computeSub.addItem(computeLlamaServerItem)
        computeSub.addItem(computeJupyterItem)
        computeSub.addItem(computeComfyItem)
        computeSub.addItem(NSMenuItem.separator())
        computeSub.addItem(computeInitItem)
        computeSub.addItem(computeProfileMenuItem)
        computeSub.addItem(copyCudaEnvItem)
        computeMenuItem.submenu = computeSub
        menu.addItem(computeMenuItem)

        // External Monitor (HDMI/DP Scanout) & CoreAudio HDA + VideoToolbox submenu
        extendDesktopItem.target = self
        probeMonitorsItem.target = self
        cleanDisplaysItem.target = self
        toggleSoundItem.target = self
        copyVideoCmdItem.target = self
        displayAudioSub.addItem(extendDesktopItem)
        displayAudioSub.addItem(probeMonitorsItem)
        displayAudioSub.addItem(cleanDisplaysItem)
        displayAudioSub.addItem(NSMenuItem.separator())
        displayAudioSub.addItem(toggleSoundItem)
        displayAudioSub.addItem(NSMenuItem.separator())
        displayAudioSub.addItem(copyVideoCmdItem)
        displayAudioMenuItem.submenu = displayAudioSub
        menu.addItem(displayAudioMenuItem)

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
        syncLoginItemMenuState()
        menu.addItem(loginItem)

        syncSettingsMenuState()

        let uninstallItem = NSMenuItem(title: "Uninstall / Rollback NVGPU…", action: #selector(openUninstaller), keyEquivalent: "")
        uninstallItem.target = self
        menu.addItem(uninstallItem)

        let quitItem = NSMenuItem(title: "Quit NVGPU Monitor", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        clampAllMenuItems(computeProfileSub, width: subMenuFixedWidth)
        clampAllMenuItems(computeSub, width: subMenuFixedWidth)
        clampAllMenuItems(displayAudioSub, width: subMenuFixedWidth)
        if let upSub = upscaleMenuItem.submenu { clampAllMenuItems(upSub, width: subMenuFixedWidth) }
        if let fSub = fgMenuItem.submenu { clampAllMenuItems(fSub, width: subMenuFixedWidth) }
        if let hSub = hudMenuItem.submenu { clampAllMenuItems(hSub, width: subMenuFixedWidth) }
        clampAllMenuItems(menu, width: mainMenuFixedWidth)
        rebuildSteamMenus()
        syncSettingsMenuState()
        syncLoginItemMenuState()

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
            // Drain stdout/stderr pipe BEFORE waitUntilExit() so outputs >64 KB
            // (e.g. `ps -axo comm=,args=` with long Chromium command lines) never deadlock.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            try? pipe.fileHandleForReading.close()
            p.waitUntilExit()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            try? pipe.fileHandleForReading.close()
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
        guard let fh = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? fh.close() }
        let endOffset = (try? fh.seekToEnd()) ?? 0
        let startOffset = endOffset > 65536 ? endOffset - 65536 : 0
        try? fh.seek(toOffset: startOffset)
        let data = fh.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).filter { raw in
            let s = raw.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { return false }
            return !s.allSatisfy { $0 == "#" || $0 == "=" || $0 == "-" || $0 == " " }
        }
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
    private func desktopPids() -> [Int32] { return pidsForProcess("nvgpu-desktop") }
    private func audiodPids() -> [Int32] { return pidsForProcess("nvgpu-audiod") }

    private func isEgpuIdleForMaintenance() -> Bool {
        return vmPids().isEmpty && brokerPids().isEmpty && !isStartingSession && !isInstallingRuntime && !isCheckingOrInstallingUpdate
    }

    // MARK: - Boot-Crash Circuit Breaker (kern.bootsessionuuid), Problems & Native IOKit/Kext Inspection

    @_silgen_name("proc_pidpath")
    private static func c_proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32

    @_silgen_name("OSAtomicAdd32Barrier")
    private static func c_atomic_add32(_ amount: Int32, _ value: UnsafeMutablePointer<Int32>) -> Int32

    private func currentBootSessionUUID() -> String {
        var buf = [CChar](repeating: 0, count: 64)
        var size = buf.count - 1
        if sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 {
            return String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private func markGpuStarting(_ operationLabel: String) {
        startingClearWork?.cancel()
        startingClearWork = nil
        let bootId = currentBootSessionUUID()
        guard !bootId.isEmpty else { return }
        try? FileManager.default.createDirectory(atPath: cacheDirPath, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let payload = "\(bootId)\n\(operationLabel)\n"
        let fd = Darwin.open(startingBootMarkerPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if fd >= 0 {
            payload.withCString { ptr in
                _ = Darwin.write(fd, ptr, strlen(ptr))
            }
            _ = Darwin.fsync(fd)
            Darwin.close(fd)
        }
    }

    private func scheduleClearGpuStartingMarker(afterSeconds delay: TimeInterval) {
        startingClearWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.clearGpuStartingMarker()
        }
        startingClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func clearGpuStartingMarker() {
        startingClearWork?.cancel()
        startingClearWork = nil
        if FileManager.default.fileExists(atPath: startingBootMarkerPath) {
            try? FileManager.default.removeItem(atPath: startingBootMarkerPath)
        }
    }

    private func checkBootCrashCircuitBreaker() {
        guard FileManager.default.fileExists(atPath: startingBootMarkerPath),
              let raw = try? String(contentsOfFile: startingBootMarkerPath, encoding: .utf8) else {
            return
        }
        try? FileManager.default.removeItem(atPath: startingBootMarkerPath)
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let savedBoot = (lines.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedOp = lines.count > 1 && !lines[1].isEmpty ? lines[1] : "eGPU initialization"
        let curBoot = currentBootSessionUUID()
        if !savedBoot.isEmpty && !curBoot.isEmpty && savedBoot != curBoot {
            bootCrashPausedAutoStart = true
            recordProblem(
                title: "macOS Restarted While Starting the eGPU",
                summary: "Automatic startup paused after unexpected restart during \(savedOp)",
                detail: "macOS went down during \"\(savedOp)\" in the previous boot session.\n\nAutomatic startup actions were paused for this boot to prevent a crash loop. Check your USB4/Thunderbolt cable and GPU power supply, then start manually from the menu when ready.",
                logPath: newestExistingLogPath()
            )
        }
    }

    private func newestExistingLogPath() -> String? {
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
        return newestPath
    }

    private func recordProblem(title: String, summary: String, detail: String, logPath: String? = nil) {
        DispatchQueue.main.async {
            self.lastProblem = ProblemReport(
                title: title,
                summary: summary,
                detail: detail,
                logPath: logPath,
                isPersistentKextNotice: false
            )
            self.syncProblemMenuState()
            self.refreshStatus()
        }
    }

    private func clearTransientProblem() {
        DispatchQueue.main.async {
            if self.lastProblem != nil {
                self.lastProblem = nil
                self.bootCrashPausedAutoStart = false
                self.syncProblemMenuState()
            }
        }
    }

    private func activeProblem() -> ProblemReport? {
        return lastProblem ?? kextProblem
    }

    private func syncProblemMenuState() {
        if let kp = kextProblem {
            setMenuTitle(kextNoticeItem, kp.summary, tooltip: kp.summary)
            kextNoticeItem.isHidden = false
        } else {
            kextNoticeItem.isHidden = true
        }
        if let prob = activeProblem() {
            setMenuTitle(whatWentWrongItem, "What Went Wrong…", tooltip: prob.summary)
            whatWentWrongItem.isHidden = false
        } else {
            whatWentWrongItem.isHidden = true
        }
    }

    private func requestKextApprovalAndOpenPrivacySettings() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            _ = self.runAdminShell("/usr/bin/kmutil load -p /Library/Extensions/NVGPUDirect.kext || true")
            DispatchQueue.main.async {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
                    NSWorkspace.shared.open(url)
                }
                self.refreshStatus()
            }
        }
    }

    @objc private func showWhatWentWrong() {
        guard let prob = activeProblem() else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prob.title
        alert.informativeText = prob.summary

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 505, height: 200))
        tv.isEditable = false
        tv.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        tv.string = prob.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        scroll.documentView = tv
        alert.accessoryView = scroll

        let logToOpen = prob.logPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? newestExistingLogPath()

        if prob.isPersistentKextNotice {
            alert.addButton(withTitle: "Approve in System Settings…")
            alert.addButton(withTitle: "Close")
            if logToOpen != nil {
                alert.addButton(withTitle: "Open Full Log")
            }
            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                requestKextApprovalAndOpenPrivacySettings()
            } else if let logPath = logToOpen, resp == .alertThirdButtonReturn {
                NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
            }
            return
        }

        alert.addButton(withTitle: "OK")
        let hasDismiss = lastProblem != nil
        if hasDismiss {
            alert.addButton(withTitle: "Dismiss Warning")
        }
        if logToOpen != nil {
            alert.addButton(withTitle: "Open Full Log")
        }

        let resp = alert.runModal()
        if hasDismiss && resp == .alertSecondButtonReturn {
            clearTransientProblem()
            refreshStatus()
        } else if let logPath = logToOpen,
                  (hasDismiss && resp == .alertThirdButtonReturn) || (!hasDismiss && resp == .alertSecondButtonReturn) {
            NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
        }
    }

    private func blackwellModelName(deviceId: UInt32) -> String? {
        switch deviceId & 0xffff {
        case 0x2b85: return "NVIDIA GeForce RTX 5090"
        case 0x2b87: return "NVIDIA GeForce RTX 5090 D"
        case 0x2bb1: return "NVIDIA RTX PRO 6000 Blackwell"
        case 0x2bb4: return "NVIDIA RTX PRO 6000 Blackwell Max-Q"
        case 0x2bb3: return "NVIDIA RTX PRO 5000 Blackwell"
        case 0x2c02: return "NVIDIA GeForce RTX 5080"
        case 0x2c05: return "NVIDIA GeForce RTX 5070 Ti"
        case 0x2c31: return "NVIDIA RTX PRO 4500 Blackwell"
        case 0x2c34: return "NVIDIA RTX PRO 4000 Blackwell"
        case 0x2f04: return "NVIDIA GeForce RTX 5070"
        case 0x2d04: return "NVIDIA GeForce RTX 5060 Ti"
        case 0x2d05: return "NVIDIA GeForce RTX 5060"
        case 0x2d30: return "NVIDIA RTX PRO 2000 Blackwell"
        case 0x2d83: return "NVIDIA GeForce RTX 5050"
        default:     return nil
        }
    }

    private func readRegistryUInt32(_ entry: io_registry_entry_t, key: String, searchParents: Bool) -> UInt32 {
        let cfObj: AnyObject?
        if searchParents {
            cfObj = IORegistryEntrySearchCFProperty(
                entry,
                kIOServicePlane,
                key as CFString,
                kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
            ) as AnyObject?
        } else {
            cfObj = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        guard let data = cfObj as? Data, !data.isEmpty else { return 0 }
        var val: UInt32 = 0
        let count = min(data.count, 4)
        _ = withUnsafeMutableBytes(of: &val) { dst in
            data.copyBytes(to: UnsafeMutableRawBufferPointer(start: dst.baseAddress, count: count))
        }
        return val & 0xffff
    }

    private func extractDiskKextMachOUUID() -> Data? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: kextExecutablePath), options: .mappedIfSafe),
              data.count >= 32 else { return nil }
        let u32LE = { (off: Int) -> UInt32 in
            guard off + 4 <= data.count else { return 0 }
            return data.subdata(in: off..<(off + 4)).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        }
        let u32BE = { (off: Int) -> UInt32 in
            guard off + 4 <= data.count else { return 0 }
            return UInt32(bigEndian: data.subdata(in: off..<(off + 4)).withUnsafeBytes { $0.load(as: UInt32.self) })
        }

        var sliceOff = 0
        let magic = u32LE(0)
        if magic == 0xbebafeca || magic == 0xcafebabe { // FAT_CIGAM / FAT_MAGIC
            let nfat = Int(u32BE(4))
            guard nfat > 0, 8 + nfat * 20 <= data.count else { return nil }
            var picked = -1
            for i in 0..<nfat {
                let cputype = u32BE(8 + i * 20)
                let off = Int(u32BE(8 + i * 20 + 8))
                if cputype == 0x0100000c { // CPU_TYPE_ARM64
                    picked = off
                    break
                }
            }
            guard picked >= 0 else { return nil }
            sliceOff = picked
        }

        guard u32LE(sliceOff) == 0xfeedfacf else { return nil } // MH_MAGIC_64
        let ncmds = Int(u32LE(sliceOff + 16))
        var cmdOff = sliceOff + 32
        for _ in 0..<ncmds {
            guard cmdOff + 8 <= data.count else { break }
            let cmd = u32LE(cmdOff)
            let cmdsize = Int(u32LE(cmdOff + 4))
            if cmdsize < 8 || cmdOff + cmdsize > data.count { break }
            if cmd == 0x1b && cmdsize >= 24 { // LC_UUID
                return data.subdata(in: (cmdOff + 8)..<(cmdOff + 24))
            }
            cmdOff += cmdsize
        }
        return nil
    }

    private func normalizeMatchTokens(_ raw: String) -> Set<String> {
        return Set(raw.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private func directUserClientNames(for service: io_service_t) -> [String] {
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }

        var names: [String] = []
        var seen = Set<String>()
        let selfPid = getpid()

        while case let child = IOIteratorNext(iter), child != 0 {
            defer { IOObjectRelease(child) }
            guard let creator = IORegistryEntryCreateCFProperty(
                child,
                "IOUserClientCreator" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String else { continue }

            // Format: "pid 1234, procname"
            guard creator.hasPrefix("pid ") else { continue }
            let afterPid = creator.dropFirst(4)
            let numStr = afterPid.prefix(while: { $0.isNumber })
            guard let pid = Int32(numStr), pid > 1, pid != selfPid else { continue }

            var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let n = NVGPUMonitorApp.c_proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            let baseName: String
            if n > 0 {
                baseName = (String(cString: pathBuf) as NSString).lastPathComponent
            } else {
                let parts = creator.split(separator: ",", maxSplits: 1)
                baseName = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            }
            if baseName.isEmpty || baseName == "nv-vm" || baseName == "nvgpu-brokerd" || baseName == "nvgpu-ctl" || baseName == "NVGPU Monitor" {
                continue
            }
            let pretty = NSRunningApplication(processIdentifier: pid)?.localizedName ?? baseName
            if !pretty.isEmpty && !seen.contains(pretty) {
                seen.insert(pretty)
                names.append(pretty)
            }
        }
        return names
    }

    private func inspectKextStateNative() -> KextInspectionResult {
        var attached = false
        var gpuModel = "Blackwell eGPU"
        var livePrimaryMatch = ""
        var directClients: [String] = []

        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVGPUDriver"))
        if svc != 0 {
            attached = true
            let devId = readRegistryUInt32(svc, key: "device-id", searchParents: true)
            if let model = blackwellModelName(deviceId: devId) {
                gpuModel = model
            } else if devId != 0 {
                gpuModel = String(format: "NVIDIA Blackwell GPU (0x%04x)", devId)
            }
            if let pm = IORegistryEntryCreateCFProperty(svc, "IOPCIPrimaryMatch" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                livePrimaryMatch = pm
            }
            directClients = directUserClientNames(for: svc)
            IOObjectRelease(svc)
        }

        var pciPresent = attached
        if !attached {
            var pciIter: io_iterator_t = 0
            if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPCIDevice"), &pciIter) == KERN_SUCCESS {
                defer { IOObjectRelease(pciIter) }
                while case let pci = IOIteratorNext(pciIter), pci != 0 {
                    defer { IOObjectRelease(pci) }
                    let vid = readRegistryUInt32(pci, key: "vendor-id", searchParents: false)
                    guard vid == 0x10de else { continue }
                    let did = readRegistryUInt32(pci, key: "device-id", searchParents: false)
                    if let model = blackwellModelName(deviceId: did) {
                        pciPresent = true
                        gpuModel = model
                        break
                    } else if (did & 0xff00) == 0x2b00 || (did & 0xff00) == 0x2c00 || (did & 0xff00) == 0x2d00 || (did & 0xff00) == 0x2f00 {
                        pciPresent = true
                        gpuModel = String(format: "NVIDIA Blackwell GPU (0x%04x)", did)
                        break
                    }
                }
            }
        }

        let diskPlist = NSDictionary(contentsOfFile: kextInfoPlist)
        let diskVersion = ((diskPlist?["CFBundleShortVersionString"] as? String) ?? (diskPlist?["CFBundleVersion"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var diskPrimaryMatch = ""
        if let personalities = diskPlist?["IOKitPersonalities"] as? [String: Any],
           let firstP = personalities.values.first as? [String: Any],
           let pm = firstP["IOPCIPrimaryMatch"] as? String {
            diskPrimaryMatch = pm
        }
        let diskUUID = extractDiskKextMachOUUID()

        let loadedDict = (KextManagerCopyLoadedKextInfo([kextBundleId] as CFArray, nil)?.takeRetainedValue() as? [String: Any])?[kextBundleId] as? [String: Any]
        let isLoaded = (loadedDict != nil)
        let loadedVersion = ((loadedDict?["CFBundleVersion"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let loadedUUID = loadedDict?["OSBundleUUID"] as? Data

        var needsRebootForUpdate = false
        var detailMsg: String?

        let kextApprovalSteps = """
1. Click "Approve in System Settings…" below (authenticates `kmutil load` and opens System Settings → Privacy & Security).
2. Scroll down to Security, click Allow (or Enable System Extensions…), and enter your Mac password so macOS rebuilds the Auxiliary Kernel Collection.
3. Click Restart when System Settings finishes rebuilding.
"""

        if isLoaded && !diskVersion.isEmpty {
            if !loadedVersion.isEmpty && loadedVersion != diskVersion {
                needsRebootForUpdate = true
                detailMsg = "NVGPUDirect.kext on disk is v\(diskVersion), while macOS is still running loaded v\(loadedVersion) from before the update. Because ad-hoc kernel extensions are approved per binary version on Apple Silicon, macOS requires approving v\(diskVersion) before restarting:\n\n\(kextApprovalSteps)"
            } else if let dUUID = diskUUID, let lUUID = loadedUUID, dUUID != lUUID {
                needsRebootForUpdate = true
                detailMsg = "NVGPUDirect.kext in /Library/Extensions has a newer binary than the currently running kernel extension. Because ad-hoc kernel extensions are approved per binary hash on Apple Silicon, approve the updated kext before restarting:\n\n\(kextApprovalSteps)"
            } else if attached && !diskPrimaryMatch.isEmpty && !livePrimaryMatch.isEmpty
                        && normalizeMatchTokens(diskPrimaryMatch) != normalizeMatchTokens(livePrimaryMatch) {
                needsRebootForUpdate = true
                detailMsg = "NVGPUDirect.kext's PCI match table in /Library/Extensions was updated since macOS booted.\n\n\(kextApprovalSteps)"
            }
        }

        var needsLoadOrReboot = false
        if pciPresent && !attached && !diskVersion.isEmpty && !isLoaded {
            needsLoadOrReboot = true
            detailMsg = "\(gpuModel) is detected on the Thunderbolt/USB4 PCIe bus, and NVGPUDirect.kext v\(diskVersion) is installed in /Library/Extensions, but the kernel extension is not active yet:\n\n\(kextApprovalSteps)"
        }

        return KextInspectionResult(
            attached: attached,
            pciPresent: pciPresent,
            gpuModelName: gpuModel,
            needsRebootForUpdate: needsRebootForUpdate,
            needsLoadOrReboot: needsLoadOrReboot,
            detailMessage: detailMsg,
            directClientNames: directClients
        )
    }

    private func discoverSessionClientPrograms(directClients: [String], vPids: [Int32], bPids: [Int32], isComputeMode: Bool) -> [String] {
        var names = directClients
        var seen = Set(directClients.map { $0.lowercased() })
        guard !vPids.isEmpty || !bPids.isEmpty else { return names }

        let ignoredWineExes: Set<String> = [
            "services.exe", "winedevice.exe", "plugplay.exe", "rpcss.exe", "svchost.exe",
            "explorer.exe", "conhost.exe", "rundll32.exe", "reg.exe", "cmd.exe",
            "wineboot.exe", "winemenubuilder.exe", "start.exe", "winecfg.exe", "wineconsole.exe", "winedbg.exe",
            "notepad.exe", "iexplore.exe", "tabtip.exe", "wine_input_ctrl.exe",
            "steamwebhelper.exe", "steamservice.exe", "steamerrorreporter.exe", "steamerrorreporter64.exe",
            "gameoverlayui.exe", "gameoverlayui64.exe", "steamsysinfo.exe", "steam_monitor.exe",
            "vulkandriverquery.exe", "vulkandriverquery64.exe", "gldriverquery.exe", "gldriverquery64.exe",
            "crashreporter.exe", "crs-handler.exe", "unitycrashhandler64.exe", "ueprereqsetup_x64.exe",
            "vc_redist.x64.exe", "dxsetup.exe",
        ]

        let (rc, out) = runShell(["/bin/ps", "-axo", "comm=,args="])
        guard rc == 0 else { return names }

        var sawSteam = false
        let addUnique = { (label: String) in
            let key = label.lowercased()
            if !label.isEmpty && !seen.contains(key) {
                seen.insert(key)
                names.append(label)
            }
        }

        for rawLine in out.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // 1. Wine / Windows game executables
            if line.lowercased().contains(".exe") {
                for tok in line.split(whereSeparator: \.isWhitespace) {
                    let norm = String(tok).replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    let base = (norm as NSString).lastPathComponent
                    let low = base.lowercased()
                    guard low.hasSuffix(".exe") else { continue }
                    if low == "steam.exe" {
                        sawSteam = true
                    } else if !ignoredWineExes.contains(low) {
                        addUnique(base)
                    }
                }
            }

            // 2. Compute VM guest commands via nvgpu-exec
            if line.contains("nvgpu-exec") {
                if line.contains("jupyter") {
                    addUnique("JupyterLab")
                } else if line.contains("ComfyUI") || line.contains("main.py --listen") {
                    addUnique("ComfyUI")
                } else if line.contains("vllm") {
                    addUnique("vLLM")
                } else if line.contains("/venv/bin/python") {
                    addUnique("Python (CUDA 13)")
                } else if line.contains("/opt/nvgpu/bin/uv") {
                    addUnique("uv")
                } else if line.contains("/bin/sh") {
                    addUnique("Compute Shell")
                }
            }

            // 3. Bare-metal / native macOS CUDA, display & VideoToolbox clients
            if line.contains("llama-server") {
                addUnique("llama-server")
            } else if line.contains("llama-cli") || line.contains("llama-bench") {
                addUnique("llama.cpp")
            } else if line.contains("nvgpu-desktop") {
                addUnique("External Display")
            } else if line.contains("ffmpeg") && (line.contains("videotoolbox") || !vPids.isEmpty) {
                addUnique("FFmpeg (NVENC/NVDEC)")
            } else if line.contains("HandBrake") && !vPids.isEmpty {
                addUnique("HandBrake (NVENC/NVDEC)")
            }
        }

        if sawSteam {
            addUnique("Steam")
        }
        // Collapse Unreal Engine <Game>.exe + <Game>-Win64-Shipping.exe duplicate pairs
        let lowerSet = Set(names.map { $0.lowercased() })
        names.removeAll { item in
            let low = item.lowercased()
            if low.hasSuffix("-win64-shipping.exe") {
                let stem = String(low.dropLast("-win64-shipping.exe".count)) + ".exe"
                return lowerSet.contains(stem)
            }
            return false
        }
        if names.isEmpty && isComputeMode {
            // Persistent warm Compute VM with no foreground nvgpu-exec process currently attached
            return []
        }
        return names
    }

    // MARK: - Event-Driven Hotplug & Socket Watchers (Zero Background Polling)

    private func registerHotplugNotifications() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        hotplugNotifyPort = port
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let callback: IOServiceMatchingCallback = { refCon, iterator in
            while case let obj = IOIteratorNext(iterator), obj != 0 {
                IOObjectRelease(obj)
            }
            guard let refCon = refCon else { return }
            let app = Unmanaged<NVGPUMonitorApp>.fromOpaque(refCon).takeUnretainedValue()
            app.refreshStatus()
        }

        if IOServiceAddMatchingNotification(
            port,
            kIOFirstMatchNotification,
            IOServiceMatching("NVGPUDriver"),
            callback,
            selfPtr,
            &hotplugAddedIter
        ) == KERN_SUCCESS {
            while case let obj = IOIteratorNext(hotplugAddedIter), obj != 0 {
                IOObjectRelease(obj)
            }
        }

        if IOServiceAddMatchingNotification(
            port,
            kIOTerminatedNotification,
            IOServiceMatching("NVGPUDriver"),
            callback,
            selfPtr,
            &hotplugRemovedIter
        ) == KERN_SUCCESS {
            while case let obj = IOIteratorNext(hotplugRemovedIter), obj != 0 {
                IOObjectRelease(obj)
            }
        }
    }

    private func currentGpuSocketsSignature() -> String {
        var parts: [String] = []
        for path in [vkdSock, computeSock, brokerSock] {
            var st = Darwin.stat()
            if Darwin.lstat(path, &st) == 0 {
                parts.append("\(path):\(st.st_ino)")
            } else {
                parts.append("\(path):0")
            }
        }
        return parts.joined(separator: "|")
    }

    private func registerSocketDirectoryMonitor() {
        lastSocketSignature = currentGpuSocketsSignature()
        let fd = Darwin.open("/tmp", O_EVTONLY)
        guard fd >= 0 else { return }
        tmpWatchFD = fd
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        src.setEventHandler { [weak self] in
            guard let self = self else { return }
            let sig = self.currentGpuSocketsSignature()
            guard sig != self.lastSocketSignature else { return }
            self.lastSocketSignature = sig
            self.pendingSocketRefreshWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.refreshStatus()
                if self?.isMenuCurrentlyOpen == true {
                    self?.sampleOpenMenuTelemetry()
                }
            }
            self.pendingSocketRefreshWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
        src.setCancelHandler { [fd] in
            Darwin.close(fd)
        }
        tmpWatchSource = src
        src.resume()
    }

    // MARK: - Open-Menu-Only Live GPU & PSO Compilation Telemetry (nv-vm SHM & nvgpu-brokerd Probe)

    private struct VmTelemetrySnapshot {
        let displayText: String?
        let detailTooltip: String?
        let psoActive: UInt32
        let psoQueued: UInt32
        let psoCompiledTotal: UInt32
        let psoLastMs: UInt32
        let guestMonoMs: UInt32
    }

    private func startOpenMenuTelemetry() {
        stopOpenMenuTelemetry()
        prevPsoCompiledTotal = nil
        psoCompilingHoldUntil = nil
        sampleOpenMenuTelemetry()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self, self.isMenuCurrentlyOpen else { return }
            self.sampleOpenMenuTelemetry()
        }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.sampleOpenMenuTelemetry()
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        openMenuTelemetryTimer = timer
    }

    private func stopOpenMenuTelemetry() {
        openMenuTelemetryTimer?.invalidate()
        openMenuTelemetryTimer = nil
        prevPsoCompiledTotal = nil
        psoCompilingHoldUntil = nil
        detachVmHudShm()
    }

    private func detachVmHudShm() {
        if let ptr = hudShmPtr {
            if hudActiveIncremented {
                let magic = ptr.load(fromByteOffset: 0x1000, as: UInt32.self)
                let curActive = ptr.load(fromByteOffset: 0x1008, as: Int32.self)
                if magic == 0x4E564844 && curActive > 0 {
                    let activePtr = ptr.advanced(by: 0x1008).assumingMemoryBound(to: Int32.self)
                    _ = NVGPUMonitorApp.c_atomic_add32(-1, activePtr)
                }
                hudActiveIncremented = false
            }
            Darwin.munmap(ptr, hudShmSize)
            hudShmPtr = nil
            hudShmSize = 0
        }
    }

    private func attachVmHudShmIfNeeded() -> UnsafeMutableRawPointer? {
        if let existing = hudShmPtr {
            return existing
        }
        var st = Darwin.stat()
        guard Darwin.lstat(vkdSock, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK else {
            return nil
        }

        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { Darwin.close(sock) }

        var tv = timeval(tv_sec: 0, tv_usec: 400_000)
        _ = withUnsafePointer(to: &tv) {
            Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &tv) {
            Darwin.setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(vkdSock.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            let raw = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: UInt8.self)
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
            raw[pathBytes.count] = 0
        }

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        // NVK_VKD_OP_SETUP_DIRECT_BRIDGE (magic=0x4E565644, op=24, len=0, status=0)
        let reqHdr: [UInt32] = [0x4E565644, 24, 0, 0]
        let sent = reqHdr.withUnsafeBytes { buf in
            Darwin.send(sock, buf.baseAddress!, buf.count, 0)
        }
        guard sent == 16 else { return nil }

        var respHdr = [UInt8](repeating: 0, count: 16)
        var cmsgBuf = [UInt8](repeating: 0, count: 32)
        var receivedFD: Int32 = -1

        let gotHdr: Int = respHdr.withUnsafeMutableBytes { hdrRaw in
            cmsgBuf.withUnsafeMutableBytes { ctrlRaw in
                var iov = iovec(iov_base: hdrRaw.baseAddress, iov_len: 16)
                return withUnsafeMutablePointer(to: &iov) { iovPtr in
                    var msg = msghdr()
                    msg.msg_iov = iovPtr
                    msg.msg_iovlen = 1
                    msg.msg_control = ctrlRaw.baseAddress
                    msg.msg_controllen = socklen_t(ctrlRaw.count)
                    let n = Darwin.recvmsg(sock, &msg, 0)
                    if n == 16 && msg.msg_controllen >= socklen_t(MemoryLayout<cmsghdr>.size + 4) {
                        let cm = ctrlRaw.baseAddress!.assumingMemoryBound(to: cmsghdr.self).pointee
                        if cm.cmsg_level == SOL_SOCKET && cm.cmsg_type == SCM_RIGHTS && Int(cm.cmsg_len) >= MemoryLayout<cmsghdr>.size + 4 {
                            receivedFD = ctrlRaw.load(fromByteOffset: MemoryLayout<cmsghdr>.size, as: Int32.self)
                        }
                    }
                    return n
                }
            }
        }

        guard gotHdr == 16, receivedFD >= 0 else {
            if receivedFD >= 0 { Darwin.close(receivedFD) }
            return nil
        }
        defer { Darwin.close(receivedFD) }

        let rMagic = respHdr.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
        let rLen = respHdr.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt32.self) }
        let rStatus = respHdr.withUnsafeBytes { $0.load(fromByteOffset: 12, as: Int32.self) }
        guard rMagic == 0x4E565644, rStatus == 0 else { return nil }
        if rLen > 0 && rLen <= 256 {
            var drain = [UInt8](repeating: 0, count: Int(rLen))
            _ = Darwin.recv(sock, &drain, drain.count, MSG_WAITALL)
        }

        let mapLen = 0x2000
        let mapped = Darwin.mmap(nil, mapLen, PROT_READ | PROT_WRITE, MAP_SHARED, receivedFD, 0)
        guard mapped != MAP_FAILED, let ptr = mapped else { return nil }

        hudShmPtr = ptr
        hudShmSize = mapLen
        let activePtr = ptr.advanced(by: 0x1008).assumingMemoryBound(to: Int32.self)
        let prev = NVGPUMonitorApp.c_atomic_add32(1, activePtr) - 1
        hudActiveIncremented = true

        // If hud_active transitioned 0 -> 1, nvidia-vkd samples NVML within 500 ms; schedule an early refresh
        if prev <= 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self = self, self.isMenuCurrentlyOpen else { return }
                self.sampleOpenMenuTelemetry()
            }
        }
        return ptr
    }

    private func readVmTelemetrySnapshot() -> VmTelemetrySnapshot? {
        guard let ptr = attachVmHudShmIfNeeded() else { return nil }
        let base = ptr.advanced(by: 0x1000)
        let magic = base.load(fromByteOffset: 0, as: UInt32.self)
        guard magic == 0x4E564844 else { return nil }

        var util: UInt32 = 0
        var memUtil: UInt32 = 0
        var tempC: UInt32 = 0
        var powerMw: UInt32 = 0
        var gpcMhz: UInt32 = 0
        var vramUsed: UInt32 = 0
        var vramTotal: UInt32 = 0
        var gartUsed: UInt32 = 0

        for _ in 0..<4 {
            let s1 = base.load(fromByteOffset: 4, as: UInt32.self)
            if (s1 & 1) != 0 { continue }
            util = base.load(fromByteOffset: 12, as: UInt32.self)
            memUtil = base.load(fromByteOffset: 16, as: UInt32.self)
            tempC = base.load(fromByteOffset: 20, as: UInt32.self)
            powerMw = base.load(fromByteOffset: 24, as: UInt32.self)
            gpcMhz = base.load(fromByteOffset: 28, as: UInt32.self)
            vramUsed = base.load(fromByteOffset: 36, as: UInt32.self)
            vramTotal = base.load(fromByteOffset: 40, as: UInt32.self)
            gartUsed = base.load(fromByteOffset: 44, as: UInt32.self)
            let s2 = base.load(fromByteOffset: 4, as: UInt32.self)
            if s1 == s2 { break }
        }

        let psoActive = base.load(fromByteOffset: 128, as: UInt32.self)
        let psoQueued = base.load(fromByteOffset: 132, as: UInt32.self)
        let psoCompiledTotal = base.load(fromByteOffset: 136, as: UInt32.self)
        let psoLastMs = base.load(fromByteOffset: 140, as: UInt32.self)
        let guestMonoMs = base.load(fromByteOffset: 144, as: UInt32.self)

        var shortParts: [String] = []
        var fullParts: [String] = []
        if tempC > 0 || powerMw > 0 || gpcMhz > 0 {
            shortParts.append("\(util)%")
            fullParts.append("GPU \(util)% (Mem \(memUtil)%)")
            if tempC > 0 && tempC < 130 {
                shortParts.append("\(tempC)°C")
                fullParts.append("\(tempC) °C")
            }
            if powerMw > 0 {
                let watts = String(format: "%.0fW", Double(powerMw) / 1000.0)
                shortParts.append(watts)
                fullParts.append(String(format: "%.0f W", Double(powerMw) / 1000.0))
            }
            if gpcMhz > 0 {
                fullParts.append("\(gpcMhz) MHz")
            }
        }
        if vramTotal > 0 {
            let usedGB = Double(vramUsed) / 1024.0
            let totalGB = Double(vramTotal) / 1024.0
            shortParts.append(String(format: "%.1f/%.0f GB", usedGB, totalGB))
            fullParts.append("\(vramUsed) / \(vramTotal) MB VRAM")
        }
        if gartUsed > 0 {
            fullParts.append("\(gartUsed) MB GART")
        }
        let disp = shortParts.isEmpty ? nil : "GPU: " + shortParts.joined(separator: " · ")
        let tip = fullParts.isEmpty ? nil : fullParts.joined(separator: " · ")
        return VmTelemetrySnapshot(
            displayText: disp,
            detailTooltip: tip,
            psoActive: psoActive,
            psoQueued: psoQueued,
            psoCompiledTotal: psoCompiledTotal,
            psoLastMs: psoLastMs,
            guestMonoMs: guestMonoMs
        )
    }

    private func readBrokerTelemetryString() -> String? {
        var st = Darwin.stat()
        guard Darwin.lstat(brokerSock, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK else {
            return nil
        }
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { Darwin.close(sock) }

        var tv = timeval(tv_sec: 0, tv_usec: 350_000)
        _ = withUnsafePointer(to: &tv) {
            Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(brokerSock.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            let raw = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: UInt8.self)
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
            raw[pathBytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        // Probe-only NVGPU_BOP_HELLO (magic=0x4E56424B, op=1, len=16) + NVGPU_BOP_GET_VRAM_USED (op=2, len=0)
        let helloPkt: [UInt32] = [0x4E56424B, 1, 16, 0, 3, 0, 1, 0]
        let sentH = helloPkt.withUnsafeBytes { Darwin.send(sock, $0.baseAddress!, $0.count, 0) }
        guard sentH == 32 else { return nil }

        var rh = [UInt8](repeating: 0, count: 16)
        guard Darwin.recv(sock, &rh, 16, MSG_WAITALL) == 16 else { return nil }
        let rMagic = rh.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
        let rLen = Int(rh.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt32.self) })
        let rSt = rh.withUnsafeBytes { $0.load(fromByteOffset: 12, as: Int32.self) }
        guard rMagic == 0x4E56424B, rSt == 0, rLen >= 40, rLen <= 1024 else { return nil }
        var hPay = [UInt8](repeating: 0, count: rLen)
        guard Darwin.recv(sock, &hPay, rLen, MSG_WAITALL) == rLen else { return nil }
        let gartUsedMB = hPay.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt64.self) } >> 20
        // NVGPUVkDeviceInfo starts at offset 24; vram_size is first uint64 inside NVGPUVkDeviceInfo? Let's also query OP_GET_VRAM_USED
        let vramReq: [UInt32] = [0x4E56424B, 2, 0, 0]
        var vramUsedMB: UInt64 = 0
        if vramReq.withUnsafeBytes({ Darwin.send(sock, $0.baseAddress!, $0.count, 0) }) == 16 {
            var vh = [UInt8](repeating: 0, count: 16)
            if Darwin.recv(sock, &vh, 16, MSG_WAITALL) == 16 {
                let vLen = Int(vh.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt32.self) })
                let vSt = vh.withUnsafeBytes { $0.load(fromByteOffset: 12, as: Int32.self) }
                if vSt == 0 && vLen == 8 {
                    var vPay = [UInt8](repeating: 0, count: 8)
                    if Darwin.recv(sock, &vPay, 8, MSG_WAITALL) == 8 {
                        vramUsedMB = vPay.withUnsafeBytes { $0.load(as: UInt64.self) } >> 20
                    }
                }
            }
        }
        return "GPU: \(vramUsedMB) MB VRAM · \(gartUsedMB) MB GART"
    }

    private func sampleOpenMenuTelemetry() {
        guard isMenuCurrentlyOpen else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let setupProg = self.isInstallingRuntime ? self.latestSetupProgress() : nil
            let vmSnap = self.readVmTelemetrySnapshot()
            let brokerText = (vmSnap == nil) ? self.readBrokerTelemetryString() : nil
            DispatchQueue.main.async {
                guard self.isMenuCurrentlyOpen else { return }
                if self.isInstallingRuntime, let prog = setupProg {
                    self.setMenuTitle(self.statusHeaderItem, prog.header)
                    self.setMenuTitle(self.fwDetailItem, prog.detail)
                    self.statusItem.button?.toolTip = prog.header
                }
                if let snap = vmSnap {
                    if let disp = snap.displayText {
                        self.setMenuTitle(self.telemetryDetailItem, disp, tooltip: snap.detailTooltip)
                        self.telemetryDetailItem.isHidden = false
                    } else {
                        self.telemetryDetailItem.isHidden = true
                    }

                    let deltaCompiled = (self.prevPsoCompiledTotal != nil && snap.psoCompiledTotal != self.prevPsoCompiledTotal!)
                    self.prevPsoCompiledTotal = snap.psoCompiledTotal
                    var recentByGuestClock = false
                    if snap.psoCompiledTotal > 0 && snap.psoLastMs != 0 && snap.guestMonoMs != 0 {
                        let ageMs = Int32(bitPattern: snap.guestMonoMs &- snap.psoLastMs)
                        if ageMs <= 2200 {
                            recentByGuestClock = true
                        }
                    }
                    let activeNow = (snap.psoActive > 0 || snap.psoQueued > 0 || deltaCompiled || recentByGuestClock)
                    if activeNow {
                        self.psoCompilingHoldUntil = Date().addingTimeInterval(2.2)
                    }
                    let showCompiling = activeNow || (self.psoCompilingHoldUntil.map { Date() < $0 } ?? false)
                    self.isPsoCurrentlyCompiling = showCompiling

                    if showCompiling {
                        let shaderLine: String
                        if snap.psoQueued > 0 {
                            shaderLine = "Shaders: \(snap.psoActive) active · \(snap.psoQueued) queued"
                        } else if snap.psoActive > 0 {
                            shaderLine = "Shaders: Compiling (\(snap.psoCompiledTotal) done)"
                        } else {
                            shaderLine = "Shaders: Compiling (\(snap.psoCompiledTotal) · busy)"
                        }
                        let shaderTip = "Game is compiling DX12/Vulkan PSOs on nv-vm (\(snap.psoActive) active workers, \(snap.psoQueued) queued, \(snap.psoCompiledTotal) compiled total) — app is working normally, not frozen."
                        self.setMenuTitle(self.shaderDetailItem, shaderLine, tooltip: shaderTip)
                        self.shaderDetailItem.isHidden = false
                        if !self.isInstallingRuntime && !self.isCheckingOrInstallingUpdate && self.baseActiveStatusHeader != nil {
                            self.setMenuTitle(self.statusHeaderItem, "eGPU Active · Compiling Shaders…", tooltip: shaderTip)
                        }
                    } else {
                        self.shaderDetailItem.isHidden = true
                        if !self.isInstallingRuntime && !self.isCheckingOrInstallingUpdate,
                           let baseHdr = self.baseActiveStatusHeader {
                            self.setMenuTitle(self.statusHeaderItem, baseHdr)
                        }
                    }
                } else if let bText = brokerText {
                    self.isPsoCurrentlyCompiling = false
                    self.shaderDetailItem.isHidden = true
                    self.setMenuTitle(self.telemetryDetailItem, bText)
                    self.telemetryDetailItem.isHidden = false
                } else {
                    self.isPsoCurrentlyCompiling = false
                    self.shaderDetailItem.isHidden = true
                    self.detachVmHudShm()
                    self.telemetryDetailItem.isHidden = true
                }
            }
        }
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

    private func latestSetupProgress() -> (header: String, detail: String) {
        let ver = currentAppVersion
        let last = tailFile(setupLog, maxLines: 40)
        guard !last.isEmpty else {
            return ("Setup: Preparing NVIDIA Runtime (0%)", "Runtime: v\(ver) · Setup 0%")
        }
        let lines = last.split(whereSeparator: \.isNewline).map {
            String($0).replacingOccurrences(of: "[nvgpu-fw]", with: "").trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }

        var targetLabel = "NVIDIA Runtime"
        for line in lines.reversed() {
            if line.hasPrefix("Downloading ") {
                if line.contains("bindata") || line.contains("GB202") {
                    targetLabel = "GSP Firmware"
                } else if line.contains("NVIDIA-Linux") || line.contains(".run") {
                    targetLabel = "NVIDIA Runtime"
                }
                break
            }
        }

        let pctRegex = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)%"#)
        for line in lines.reversed() {
            if line.contains("OK: Installed") || line.contains("=== NVGPU macOS Diagnostics ===") {
                return ("Setup: Finalizing (100%)", "Runtime: v\(ver) · Setup 100%")
            }
            if line.contains("wrote initrd_vkd.cpio") || line.contains("Relinked ") {
                return ("Setup: Building VM Image (98%)", "Runtime: v\(ver) · Setup 98%")
            }
            if line.contains("Extracting GSP blobs") || line.contains("wrote gsp_ga10x.bin") || line.contains("wrote ucodes_ga10x.bin") {
                return ("Setup: Extracting Firmware & VM…", "Runtime: v\(ver) · Extracting…")
            }
            if let regex = pctRegex {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                let matches = regex.matches(in: line, range: nsRange)
                if let m = matches.last, let numRange = Range(m.range(at: 1), in: line) {
                    let pct = max(0, min(100, Int((Double(line[numRange]) ?? 0).rounded())))
                    return ("Setup: Downloading \(targetLabel) (\(pct)%)", "Runtime: v\(ver) · Setup \(pct)%")
                }
            }
            if line.hasPrefix("Downloading ") {
                return ("Setup: Downloading \(targetLabel) (0%)", "Runtime: v\(ver) · Setup 0%")
            }
        }
        return ("Setup: Preparing NVIDIA Runtime (0%)", "Runtime: v\(ver) · Setup 0%")
    }

    private func drawStatusIcon(for state: StatusIconState) -> NSImage {
        if state == .warning {
            if let sym = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "NVGPU Warning") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 14.0, weight: .semibold)
                let configured = sym.withSymbolConfiguration(cfg) ?? sym
                configured.isTemplate = true
                return configured
            }
        }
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

                case .active, .warning:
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
            let dPids = self.desktopPids()
            let aPids = self.audiodPids()
            let isComputeMode = !vPids.isEmpty && FileManager.default.fileExists(atPath: self.computeSock)
            let kextState = self.inspectKextStateNative()
            let attached = kextState.attached
            let clientApps = (!vPids.isEmpty || !bPids.isEmpty || !kextState.directClientNames.isEmpty)
                ? self.discoverSessionClientPrograms(
                    directClients: kextState.directClientNames,
                    vPids: vPids,
                    bPids: bPids,
                    isComputeMode: isComputeMode
                )
                : []
            let fwOk = self.firmwareReady()
            let vmOk = self.vmReady()
            let setupProg = self.isInstallingRuntime ? self.latestSetupProgress() : nil

            DispatchQueue.main.async {
                if kextState.needsRebootForUpdate, let msg = kextState.detailMessage {
                    self.kextProblem = ProblemReport(
                        title: "Approve & Restart to Finish NVGPUDirect.kext Update",
                        summary: "Approve in Privacy & Security, then restart to finish kext update…",
                        detail: msg,
                        logPath: nil,
                        isPersistentKextNotice: true
                    )
                } else if kextState.needsLoadOrReboot, let msg = kextState.detailMessage {
                    self.kextProblem = ProblemReport(
                        title: "Approve & Restart to Load NVGPUDirect.kext",
                        summary: "Approve in Privacy & Security, then restart to load NVGPUDirect.kext…",
                        detail: msg,
                        logPath: nil,
                        isPersistentKextNotice: true
                    )
                } else {
                    self.kextProblem = nil
                }
                self.syncProblemMenuState()

                if !clientApps.isEmpty {
                    let fullUsed = "In use by " + clientApps.joined(separator: ", ")
                    self.setMenuTitle(self.inUseDetailItem, fullUsed, tooltip: fullUsed)
                    self.inUseDetailItem.isHidden = false
                } else {
                    self.inUseDetailItem.isHidden = true
                }

                let ver = self.currentAppVersion
                if let prog = setupProg {
                    self.setMenuTitle(self.fwDetailItem, prog.detail)
                } else if fwOk && vmOk {
                    self.setMenuTitle(self.fwDetailItem, "Runtime: Ready (v\(ver) · 620.85.02)", tooltip: "Runtime: Ready (v\(ver) · NVIDIA 620.85.02)")
                } else if fwOk && !vmOk {
                    self.setMenuTitle(self.fwDetailItem, "Runtime: v\(ver) · Linux VM Setup Needed")
                } else if !fwOk && vmOk {
                    self.setMenuTitle(self.fwDetailItem, "Runtime: v\(ver) · GSP Firmware Missing")
                } else {
                    self.setMenuTitle(self.fwDetailItem, "Runtime: v\(ver) · Setup Needed")
                }

                self.syncUpdateMenuItemTitle()
                let busyMaint = self.isInstallingRuntime || self.isCheckingOrInstallingUpdate
                self.setMenuTitle(
                    self.computeStartStopItem,
                    isComputeMode ? "Stop Compute VM (SIGTERM)" : "Start Compute VM",
                    menuWidth: self.subMenuFixedWidth
                )
                self.computeStartStopItem.isEnabled = !busyMaint && (isComputeMode || (vPids.isEmpty && bPids.isEmpty))
                self.computeInitItem.isEnabled = !busyMaint && vPids.isEmpty && bPids.isEmpty
                self.computeProfileMenuItem.isEnabled = !busyMaint && vPids.isEmpty && bPids.isEmpty
                self.computeLlamaServerItem.isEnabled = !busyMaint && vPids.isEmpty
                self.computeShellItem.isEnabled = !busyMaint && (isComputeMode || (vPids.isEmpty && bPids.isEmpty))
                self.computeJupyterItem.isEnabled = !busyMaint && (isComputeMode || (vPids.isEmpty && bPids.isEmpty))
                self.computeComfyItem.isEnabled = !busyMaint && (isComputeMode || (vPids.isEmpty && bPids.isEmpty))
                self.setMenuTitle(
                    self.extendDesktopItem,
                    dPids.isEmpty ? "Extend Desktop to eGPU Monitor" : "Stop External Monitor Desktop (SIGTERM)",
                    menuWidth: self.subMenuFixedWidth
                )
                self.extendDesktopItem.state = dPids.isEmpty ? .off : .on
                self.extendDesktopItem.isEnabled = !busyMaint && (!dPids.isEmpty || vPids.isEmpty)
                self.probeMonitorsItem.isEnabled = !busyMaint && vPids.isEmpty
                self.toggleSoundItem.state = aPids.isEmpty ? .off : .on
                self.setMenuTitle(
                    self.toggleSoundItem,
                    aPids.isEmpty ? "Enable HDMI / DisplayPort Audio" : "HDMI / DisplayPort Audio Active",
                    menuWidth: self.subMenuFixedWidth
                )
                self.toggleSoundItem.isEnabled = !busyMaint

                let shortGpuModel = kextState.gpuModelName.replacingOccurrences(of: "NVIDIA GeForce ", with: "NVIDIA ")

                if self.isCheckingOrInstallingUpdate {
                    self.baseActiveStatusHeader = nil
                    self.setStatusIcon(
                        state: .installing,
                        tooltip: "Downloading or installing NVGPU update"
                    )
                    self.setMenuTitle(self.statusHeaderItem, "Updating NVGPU for macOS…")
                    self.stopEgpuItem.isEnabled = false
                    self.setupFwItem.isEnabled = false
                    return
                }

                if self.isInstallingRuntime {
                    self.baseActiveStatusHeader = nil
                    let prog = setupProg ?? self.latestSetupProgress()
                    self.setStatusIcon(
                        state: .installing,
                        tooltip: prog.header
                    )
                    self.setMenuTitle(self.statusHeaderItem, prog.header)
                    self.setMenuTitle(self.fwDetailItem, prog.detail)
                    self.stopEgpuItem.isEnabled = false
                    self.setMenuTitle(self.setupFwItem, "Installing NVIDIA Runtime…")
                    self.setupFwItem.isEnabled = false
                    return
                }
                self.setMenuTitle(self.setupFwItem, "Install / Update NVIDIA Runtime…", tooltip: "Install / Update NVIDIA Runtime & Firmware…")
                self.setupFwItem.isEnabled = true

                if !vPids.isEmpty || !bPids.isEmpty {
                    self.isStartingSession = false
                    var parts: [String] = []
                    var shortParts: [String] = []
                    if !vPids.isEmpty {
                        let modeTag = isComputeMode ? "Compute (nv-vm)" : "Gaming (nv-vm)"
                        let shortTag = isComputeMode ? "Compute" : "Gaming"
                        let pidStr = vPids.map(String.init).joined(separator: ", ")
                        parts.append("\(modeTag) · PID \(pidStr)")
                        shortParts.append("\(shortTag) · PID \(pidStr)")
                    }
                    if !bPids.isEmpty {
                        let pidStr = bPids.map(String.init).joined(separator: ", ")
                        parts.append("Bare-Metal CUDA (nvgpu-brokerd) · PID \(pidStr)")
                        shortParts.append("CUDA · PID \(pidStr)")
                    }
                    let summary = parts.joined(separator: " + ")
                    let shortHeader = "eGPU Active · " + shortParts.joined(separator: " + ")
                    self.baseActiveStatusHeader = shortHeader
                    self.setStatusIcon(
                        state: .active,
                        tooltip: "\(summary) — do NOT hot-unplug USB4 cable"
                    )
                    if self.isPsoCurrentlyCompiling {
                        self.setMenuTitle(self.statusHeaderItem, "eGPU Active · Compiling Shaders…", tooltip: "eGPU ACTIVE: \(summary)")
                    } else {
                        self.setMenuTitle(self.statusHeaderItem, shortHeader, tooltip: "eGPU ACTIVE: \(summary)")
                    }
                    self.setMenuTitle(
                        self.hwDetailItem,
                        attached ? "Hardware: \(shortGpuModel) Attached" : "Hardware: Active Session",
                        tooltip: attached ? "Hardware: \(kextState.gpuModelName) Attached" : nil
                    )
                    self.stopEgpuItem.isEnabled = true
                } else if self.isStartingSession {
                    self.baseActiveStatusHeader = nil
                    self.isPsoCurrentlyCompiling = false
                    self.shaderDetailItem.isHidden = true
                    self.setStatusIcon(
                        state: .active,
                        tooltip: "Booting ARM64 Linux VM and initializing RTX 50-series GPU"
                    )
                    self.setMenuTitle(self.statusHeaderItem, "Starting eGPU Session…")
                    self.setMenuTitle(
                        self.hwDetailItem,
                        attached ? "Hardware: \(shortGpuModel) Attached" : "Hardware: Starting",
                        tooltip: attached ? "Hardware: \(kextState.gpuModelName) Attached" : nil
                    )
                    self.stopEgpuItem.isEnabled = true
                } else {
                    self.baseActiveStatusHeader = nil
                    self.isPsoCurrentlyCompiling = false
                    self.telemetryDetailItem.isHidden = true
                    self.shaderDetailItem.isHidden = true
                    let currentProb = self.activeProblem()
                    if attached {
                        let ready = fwOk && vmOk
                        let targetState: StatusIconState = (currentProb != nil) ? .warning : (ready ? .ready : .setupNeeded)
                        let tip = currentProb?.summary
                            ?? (ready ? "\(kextState.gpuModelName) idle — safe to sleep or unplug" : "eGPU attached — click Install / Update NVIDIA Runtime")
                        self.setStatusIcon(state: targetState, tooltip: tip)
                        self.setMenuTitle(self.statusHeaderItem, ready ? "eGPU Idle — Safe to Unplug" : "eGPU Attached — Runtime Setup Needed")
                        self.setMenuTitle(
                            self.hwDetailItem,
                            "Hardware: \(shortGpuModel) Attached",
                            tooltip: "Hardware: \(kextState.gpuModelName) Attached"
                        )
                        self.stopEgpuItem.isEnabled = false
                    } else if kextState.pciPresent {
                        self.setStatusIcon(
                            state: .warning,
                            tooltip: currentProb?.summary ?? "\(kextState.gpuModelName) on PCIe — restart Mac to load NVGPUDirect.kext"
                        )
                        self.setMenuTitle(self.statusHeaderItem, "eGPU Detected — Driver Not Active")
                        self.setMenuTitle(
                            self.hwDetailItem,
                            "Hardware: \(shortGpuModel) (Unclaimed)",
                            tooltip: "Hardware: \(kextState.gpuModelName) (Unclaimed)"
                        )
                        self.stopEgpuItem.isEnabled = false
                    } else {
                        self.setStatusIcon(
                            state: (currentProb != nil) ? .warning : .disconnected,
                            tooltip: currentProb?.summary ?? "No NVGPUDriver device attached (plug in eGPU or reboot after kext install)"
                        )
                        self.setMenuTitle(self.statusHeaderItem, "No eGPU Detected — Safe")
                        self.setMenuTitle(self.hwDetailItem, "Hardware: Not Attached")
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
        for pid in desktopPids() {
            kill(pid, SIGTERM)
        }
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
        let stillAlive = vmPids() + brokerPids()
        DispatchQueue.main.async {
            self.isStartingSession = false
            if !stillAlive.isEmpty {
                let logCandidate = self.newestExistingLogPath()
                let tail = logCandidate.map { self.tailFile($0, maxLines: 16) } ?? ""
                self.recordProblem(
                    title: "eGPU Daemon Did Not Exit Within Timeout",
                    summary: "eGPU stop timed out (PID \(stillAlive.map(String.init).joined(separator: ", ")))",
                    detail: "Processes still active after SIGTERM wait: PID \(stillAlive.map(String.init).joined(separator: ", ")).\nNever use kill -9 on nv-vm or nvgpu-brokerd.\n\n\(tail)",
                    logPath: logCandidate
                )
            }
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

        clearTransientProblem()
        markGpuStarting("Launch \(label)")
        scheduleClearGpuStartingMarker(afterSeconds: 20.0)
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
                self.clearGpuStartingMarker()
                self.activeSessionProc = nil
                self.isStartingSession = false
                let stoppedByUser = self.userInitiatedStop
                self.userInitiatedStop = false
                self.refreshStatus()

                let rc = proc.terminationStatus
                if !stoppedByUser && rc != 0 && rc != 130 && rc != 143 {
                    let snippet = self.tailFile(self.sessionLog, maxLines: 18)
                    let detailText = snippet.isEmpty ? "See \(self.sessionLog) for details." : snippet
                    self.recordProblem(
                        title: "\(label) Exited Unexpectedly (Code \(rc))",
                        summary: "\(label) failed (exit code \(rc))",
                        detail: detailText,
                        logPath: self.sessionLog
                    )
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "\(label) Exited (Code \(rc))"
                    alert.informativeText = detailText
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
            clearGpuStartingMarker()
            try? logHandle?.close()
            isStartingSession = false
            recordProblem(
                title: "Failed to Launch \(label)",
                summary: "Could not start \(label)",
                detail: error.localizedDescription,
                logPath: sessionLog
            )
            refreshStatus()
            showAlert(title: "Failed to Launch \(label)", message: error.localizedDescription, style: .critical)
        }
    }

    @objc private func stopEgpuSafely() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let vPids = self.vmPids()
            let bPids = self.brokerPids()
            let isComputeMode = !vPids.isEmpty && FileManager.default.fileExists(atPath: self.computeSock)
            let kextState = self.inspectKextStateNative()
            let activeApps = self.discoverSessionClientPrograms(
                directClients: kextState.directClientNames,
                vPids: vPids,
                bPids: bPids,
                isComputeMode: isComputeMode
            )
            DispatchQueue.main.async {
                if !activeApps.isEmpty {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Programs Are Using the eGPU"
                    alert.informativeText = "\(activeApps.joined(separator: ", ")) will close or lose GPU access, and any unsaved work may be lost."
                    alert.addButton(withTitle: "Stop eGPU Safely")
                    alert.addButton(withTitle: "Cancel")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.gracefulStopEgpu(timeoutSeconds: 25.0)
                }
            }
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
        if isComputeRunning {
            let kextState = inspectKextStateNative()
            let activeApps = discoverSessionClientPrograms(
                directClients: kextState.directClientNames,
                vPids: vmPids(),
                bPids: brokerPids(),
                isComputeMode: true
            )
            if !activeApps.isEmpty {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Programs Are Using the Compute VM"
                alert.informativeText = "\(activeApps.joined(separator: ", ")) will be terminated if you stop the Compute VM now."
                alert.addButton(withTitle: "Stop Compute VM")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
        } else {
            clearTransientProblem()
            markGpuStarting("Start Compute VM")
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let sub = isComputeRunning ? "stop" : "start"
            let (rc, out) = self.runShell([self.nvgpuCli, "compute", sub])
            DispatchQueue.main.async {
                self.clearGpuStartingMarker()
                self.refreshStatus()
                if rc != 0 {
                    let msg = out.trimmingCharacters(in: .whitespacesAndNewlines)
                    let logFile = "/tmp/nvvm_compute.log"
                    let tail = self.tailFile(logFile, maxLines: 16)
                    self.recordProblem(
                        title: isComputeRunning ? "Failed to Stop Compute VM" : "Failed to Start Compute VM",
                        summary: isComputeRunning ? "Compute VM failed to stop cleanly" : "Compute VM failed to start",
                        detail: [msg, tail].filter { !$0.isEmpty }.joined(separator: "\n\n"),
                        logPath: logFile
                    )
                    self.showAlert(
                        title: isComputeRunning ? "Failed to Stop Compute VM" : "Failed to Start Compute VM",
                        message: msg,
                        style: .warning
                    )
                }
            }
        }
    }

    private func shellQuote(_ arg: String) -> String {
        return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func openWebUIWhenReady(urlString: String, timeoutSeconds: TimeInterval = 90.0) {
        guard let healthURL = URL(string: "\(urlString)/health"),
              let uiURL = URL(string: urlString) else { return }
        DispatchQueue.global(qos: .utility).async {
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 1.5
            cfg.timeoutIntervalForResource = 1.5
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }

            while Date() < deadline {
                Thread.sleep(forTimeInterval: 1.0)
                let sem = DispatchSemaphore(value: 0)
                var ready = false
                let task = session.dataTask(with: healthURL) { _, resp, _ in
                    if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                        ready = true
                    }
                    sem.signal()
                }
                task.resume()
                sem.wait()
                if ready {
                    DispatchQueue.main.async {
                        NSWorkspace.shared.open(uiURL)
                    }
                    return
                }
            }
        }
    }

    @objc private func initComputeRuntime() {
        openInTerminal("\(nvgpuCli) compute init")
    }

    @objc private func installComputeProfile(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? String, !profile.isEmpty else { return }
        openInTerminal("\(nvgpuCli) compute init --profile \(shellQuote(profile))")
    }

    @objc private func launchHybridLLMServer() {
        if !vmPids().isEmpty {
            showAlert(
                title: "Linux VM Is Active on eGPU",
                message: "Stop the active Gaming or Compute VM session before launching bare-metal Hybrid llama-server.",
                style: .warning
            )
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Select GGUF Model (.gguf)"
        panel.message = "Choose a GGUF model to serve on http://127.0.0.1:8080 with automatic RTX CUDA0 + Apple Metal hybrid tensor split."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let downloadsDir = (NSHomeDirectory() as NSString).appendingPathComponent("Downloads")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: downloadsDir, isDirectory: &isDir), isDir.boolValue {
            panel.directoryURL = URL(fileURLWithPath: downloadsDir, isDirectory: true)
        }
        if let ggufType = UTType(filenameExtension: "gguf") {
            panel.allowedContentTypes = [ggufType]
        } else {
            panel.allowsOtherFileTypes = true
        }
        if panel.runModal() == .OK, let url = panel.url {
            let quotedModel = shellQuote(url.path)
            openInTerminal("\(nvgpuCli) llama serve -m \(quotedModel) --port 8080")
            openWebUIWhenReady(urlString: "http://127.0.0.1:8080")
        }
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

    // MARK: - External Monitor, HDMI/DP Audio & VideoToolbox Actions

    @objc private func toggleExternalDesktop() {
        let running = desktopPids()
        if !running.isEmpty {
            for pid in running {
                kill(pid, SIGTERM)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refreshStatus()
            }
            return
        }
        if !vmPids().isEmpty {
            showAlert(
                title: "Linux VM Is Active on eGPU",
                message: "Stop the active Gaming or Compute VM session before extending your macOS desktop onto the eGPU's HDMI/DisplayPort connector.",
                style: .warning
            )
            return
        }
        let logPath = "/tmp/nvgpu_desktop.log"
        FileManager.default.createFile(atPath: logPath, contents: nil, attributes: nil)
        let lh = FileHandle(forWritingAtPath: logPath)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nvgpuCli)
        p.arguments = ["desktop"]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = NSHomeDirectory()
        env["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        if let lh = lh {
            p.standardOutput = lh
            p.standardError = lh
        }
        p.terminationHandler = { [weak self] proc in
            try? lh?.close()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.refreshStatus()
                let rc = proc.terminationStatus
                if rc != 0 && rc != 130 && rc != 143 {
                    let snippet = self.tailFile(logPath, maxLines: 14)
                    self.showAlert(
                        title: "External Monitor Session Ended",
                        message: snippet.isEmpty ? "nvgpu desktop exited with code \(rc). Check \(logPath)." : snippet,
                        style: .warning
                    )
                }
            }
        }
        do {
            try p.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.refreshStatus()
            }
        } catch {
            try? lh?.close()
            showAlert(title: "Failed to Start External Desktop", message: error.localizedDescription, style: .critical)
        }
    }

    @objc private func probeExternalMonitors() {
        if !vmPids().isEmpty {
            showAlert(
                title: "Linux VM Is Active on eGPU",
                message: "Stop the active Gaming or Compute VM session first so bare-metal display probe can query physical HDMI/DisplayPort connectors.",
                style: .warning
            )
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let (_, out) = self.runShell([self.nvgpuCli, "desktop", "--list"])
            DispatchQueue.main.async {
                self.refreshStatus()
                self.showAlert(
                    title: "eGPU HDMI / DisplayPort Connectors",
                    message: out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No output returned." : out.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
    }

    @objc private func cleanStaleDisplays() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let (_, out) = self.runShell([self.nvgpuCli, "clean-displays", "--list"])
            let summary = out.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = "Virtual Display Registry (ColorSync)"
                alert.informativeText = summary.isEmpty ? "No stale NVGPU virtual displays found." : summary
                if summary.contains("stale NVGPU") && !summary.contains("0 stale NVGPU") {
                    alert.addButton(withTitle: "Forget Stale Entries…")
                    alert.addButton(withTitle: "Close")
                    if alert.runModal() == .alertFirstButtonReturn {
                        DispatchQueue.global(qos: .userInitiated).async {
                            let (ok, err) = self.runAdminShell("\(self.nvgpuCli) clean-displays --forget")
                            DispatchQueue.main.async {
                                if ok {
                                    self.showAlert(title: "Cleaned Stale Virtual Displays", message: err.isEmpty ? "ColorSync virtual-display entries were cleaned (backup saved to /tmp/nvgpu_colorsync_devices.plist.bak)." : err)
                                } else if !err.lowercased().contains("cancel") {
                                    self.showAlert(title: "Clean Failed", message: err, style: .warning)
                                }
                            }
                        }
                    }
                } else {
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }
    }

    @objc private func toggleHdmiDpAudio() {
        let isRunning = !audiodPids().isEmpty
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if isRunning {
                _ = self.runShell([self.nvgpuCli, "sound", "off"])
                DispatchQueue.main.async {
                    self.refreshStatus()
                }
            } else {
                let halInstalled = FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/NVGPUAudio.driver/Contents/MacOS/NVGPUAudio")
                if !halInstalled {
                    let (ok, msg) = self.runAdminShell("\(self.nvgpuCli) sound on")
                    DispatchQueue.main.async {
                        self.refreshStatus()
                        if !ok && !msg.lowercased().contains("cancel") {
                            self.showAlert(title: "Failed to Enable HDMI/DP Audio", message: msg, style: .warning)
                        } else if ok {
                            self.showAlert(title: "HDMI / DisplayPort Audio Enabled", message: msg.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                    }
                } else {
                    let (rc, out) = self.runShell([self.nvgpuCli, "sound", "on"])
                    DispatchQueue.main.async {
                        self.refreshStatus()
                        if rc != 0 {
                            self.showAlert(title: "Failed to Start nvgpu-audiod", message: out, style: .warning)
                        } else {
                            self.showAlert(title: "HDMI / DisplayPort Audio Status", message: out.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                    }
                }
            }
        }
    }

    @objc private func copyVideoToolboxCmd() {
        let sample = "nvgpu video ffmpeg -hwaccel videotoolbox -i input.mp4 -c:v hevc_videotoolbox -b:v 8M output.mp4"
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(sample, forType: .string)
        showAlert(
            title: "Copied VideoToolbox NVENC/NVDEC Command",
            message: "Copied example command to clipboard:\n\n\(sample)\n\nSupports H.264 & HEVC (8-bit NV12 and 10-bit P010 Main10) hardware decode + encode on Blackwell."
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
        if let pair = sender.representedObject as? [String], pair.count == 2, !pair[0].isEmpty {
            launchNvgpuRun(args: ["--steam-app", pair[0]], label: pair[1])
            return
        }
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

        clearTransientProblem()
        markGpuStarting(automatic ? "Automatic NVIDIA Runtime Setup" : "NVIDIA Runtime Setup")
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
                self.clearGpuStartingMarker()
                self.isInstallingRuntime = false
                self.rebuildSteamMenus()
                self.refreshStatus()

                if ok {
                    self.clearTransientProblem()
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
                    let detailBody = snippet.isEmpty ? errMsg : snippet
                    self.recordProblem(
                        title: automatic ? "Automatic NVIDIA Runtime Setup Incomplete" : "Runtime Setup Failed",
                        summary: "NVIDIA 620.85.02 runtime setup failed",
                        detail: detailBody,
                        logPath: self.setupLog
                    )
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
                            let body = snippet.isEmpty ? errMsg : snippet
                            self.recordProblem(
                                title: "Update Installation Failed",
                                summary: "Failed to install NVGPU v\(rel.version) update",
                                detail: body,
                                logPath: self.updateLog
                            )
                            self.showAlert(
                                title: "Update Installation Failed",
                                message: body,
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
                    self.recordProblem(
                        title: "Update Download / Verification Failed",
                        summary: "NVGPU v\(rel.version) update verification failed",
                        detail: error.localizedDescription,
                        logPath: nil
                    )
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
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Updated to NVGPU v\(currentAppVersion) — Approve Kext & Restart"
            alert.informativeText = "NVGPUDirect.kext was updated (v\(oldKextVer) → v\(newKextVer)). Because ad-hoc kernel extensions require per-version approval on Apple Silicon, click \"Approve in System Settings…\", click Allow in Privacy & Security to rebuild the kernel collection, and then restart your Mac."
            alert.addButton(withTitle: "Approve in System Settings…")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                requestKextApprovalAndOpenPrivacySettings()
            }
        } else {
            showAlert(
                title: "Updated to NVGPU v\(currentAppVersion)",
                message: "Update complete (from v\(oldAppVer)). NVGPUDirect.kext v\(newKextVer.isEmpty ? "1.3.0" : newKextVer) did not change, so no reboot is required."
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
                    try? SMAppService.mainApp.unregister()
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

    // MARK: - Launch at Login via SMAppService.mainApp (with legacy LaunchAgent migration)

    private func migrateAndSyncLoginItemOnLaunch() {
        let fm = FileManager.default
        let hadLegacyPlist = fm.fileExists(atPath: launchAgentPath)
        if hadLegacyPlist {
            try? fm.removeItem(atPath: launchAgentPath)
            settings["launch_at_login"] = "on"
            saveSettings()
        }
        let wantLogin = hadLegacyPlist || (settings["launch_at_login"] == "on")
        let svc = SMAppService.mainApp
        if wantLogin && svc.status != .enabled && svc.status != .requiresApproval {
            try? svc.register()
        }
    }

    private func syncLoginItemMenuState() {
        let status = SMAppService.mainApp.status
        switch status {
        case .enabled:
            setMenuTitle(loginItem, "Launch at Login")
            loginItem.state = .on
        case .requiresApproval:
            setMenuTitle(
                loginItem,
                "Launch at Login (Needs Approval…)",
                tooltip: "Approve NVGPU Monitor under System Settings → General → Login Items"
            )
            loginItem.state = .mixed
        default:
            setMenuTitle(loginItem, "Launch at Login")
            loginItem.state = .off
        }
    }

    @objc private func toggleLaunchAtLogin() {
        // Always clean up any retired LaunchAgent plist if still present
        if FileManager.default.fileExists(atPath: launchAgentPath) {
            try? FileManager.default.removeItem(atPath: launchAgentPath)
        }
        let svc = SMAppService.mainApp
        if svc.status == .enabled {
            do {
                try svc.unregister()
                settings["launch_at_login"] = "off"
                saveSettings()
            } catch {
                showAlert(title: "Could Not Disable Launch at Login", message: error.localizedDescription, style: .warning)
            }
            syncLoginItemMenuState()
            return
        }

        if svc.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            syncLoginItemMenuState()
            return
        }

        do {
            try svc.register()
            settings["launch_at_login"] = "on"
            saveSettings()
            if svc.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            if svc.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else {
                showAlert(title: "NVGPU Monitor Won't Open at Login", message: error.localizedDescription, style: .warning)
            }
        }
        syncLoginItemMenuState()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = NVGPUMonitorApp()
app.delegate = delegate
app.run()
