import Cocoa
import Foundation
import IOKit
import IOKit.pwr_mgt

final class NVGPUMonitorApp: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var pollTimer: Timer?

    private let statusHeaderItem = NSMenuItem(title: "Checking eGPU status…", action: nil, keyEquivalent: "")
    private let hwDetailItem = NSMenuItem(title: "Hardware: —", action: nil, keyEquivalent: "")
    private let fwDetailItem = NSMenuItem(title: "Firmware: —", action: nil, keyEquivalent: "")
    private let stopBrokerItem = NSMenuItem(title: "Stop eGPU Safely (SIGTERM)", action: #selector(stopBrokerSafely), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")

    private var rootPort: io_connect_t = 0
    private var notifyPortRef: IONotificationPortRef?
    private var notifierObject: io_object_t = 0

    private let nvgpuHome = "/Library/Application Support/NVGPU"
    private let nvgpuCli = "/usr/local/bin/nvgpu"
    private let brokerLog = "/tmp/nvgpu_broker.log"
    private let launchAgentPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/com.local.nvgpu.monitor.plist")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenu()
        registerSleepProtection()
        refreshStatus()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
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

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        statusItem.button?.title = "● eGPU"

        let menu = NSMenu()
        statusHeaderItem.isEnabled = false
        hwDetailItem.isEnabled = false
        fwDetailItem.isEnabled = false
        menu.addItem(statusHeaderItem)
        menu.addItem(hwDetailItem)
        menu.addItem(fwDetailItem)
        menu.addItem(NSMenuItem.separator())

        stopBrokerItem.target = self
        stopBrokerItem.isEnabled = false
        menu.addItem(stopBrokerItem)

        let launchSteam = NSMenuItem(title: "Launch Steam on eGPU", action: #selector(launchSteamOnEGPU), keyEquivalent: "")
        launchSteam.target = self
        menu.addItem(launchSteam)

        menu.addItem(NSMenuItem.separator())

        let doctorItem = NSMenuItem(title: "Run Diagnostics (nvgpu doctor)", action: #selector(runDoctor), keyEquivalent: "")
        doctorItem.target = self
        menu.addItem(doctorItem)

        let setupFwItem = NSMenuItem(title: "Install / Update GSP Firmware…", action: #selector(setupFirmware), keyEquivalent: "")
        setupFwItem.target = self
        menu.addItem(setupFwItem)

        let openLogItem = NSMenuItem(title: "Open Broker Log", action: #selector(openBrokerLog), keyEquivalent: "")
        openLogItem.target = self
        menu.addItem(openLogItem)

        menu.addItem(NSMenuItem.separator())

        loginItem.target = self
        loginItem.state = FileManager.default.fileExists(atPath: launchAgentPath) ? .on : .off
        menu.addItem(loginItem)

        let uninstallItem = NSMenuItem(title: "Uninstall / Rollback NVGPU…", action: #selector(openUninstaller), keyEquivalent: "")
        uninstallItem.target = self
        menu.addItem(uninstallItem)

        let quitItem = NSMenuItem(title: "Quit NVGPU Monitor", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func runShell(_ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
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

    private func brokerPids() -> [Int32] {
        let (rc, out) = runShell(["/usr/bin/pgrep", "-x", "nvgpu-brokerd"])
        guard rc == 0 else { return [] }
        return out.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    private func kextAttached() -> Bool {
        let (rc, out) = runShell(["/usr/sbin/ioreg", "-c", "NVGPUDriver", "-r", "-l"])
        return rc == 0 && out.contains("NVGPUDriver")
    }

    private func firmwareReady() -> Bool {
        let fm = FileManager.default
        let fw = "\(nvgpuHome)/firmware"
        return fm.fileExists(atPath: "\(fw)/gsp_ga10x.bin") && fm.fileExists(atPath: "\(fw)/gb202_fmc_image.bin")
    }

    private func setStatusDot(color: NSColor, text: String, tooltip: String) {
        guard let btn = statusItem.button else { return }
        let title = NSMutableAttributedString(
            string: "● ",
            attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 12, weight: .bold)]
        )
        title.append(NSAttributedString(
            string: text,
            attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 12, weight: .medium)]
        ))
        btn.attributedTitle = title
        btn.toolTip = tooltip
    }

    private func refreshStatus() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let pids = self.brokerPids()
            let attached = self.kextAttached()
            let fwOk = self.firmwareReady()

            DispatchQueue.main.async {
                self.fwDetailItem.title = fwOk ? "Firmware: Installed (Blackwell GSP)" : "Firmware: Missing (run Setup)"
                if !pids.isEmpty {
                    let pidList = pids.map(String.init).joined(separator: ", ")
                    self.setStatusDot(
                        color: .systemOrange,
                        text: "eGPU Active",
                        tooltip: "nvgpu-brokerd running (PID \(pidList)) — do NOT hot-unplug USB4 cable"
                    )
                    self.statusHeaderItem.title = "eGPU ACTIVE (PID \(pidList)) — Do Not Unplug"
                    self.hwDetailItem.title = attached ? "Hardware: Blackwell eGPU Attached" : "Hardware: Active Session"
                    self.stopBrokerItem.isEnabled = true
                } else if attached {
                    self.setStatusDot(
                        color: fwOk ? .systemGreen : .systemYellow,
                        text: fwOk ? "eGPU Ready" : "eGPU Setup",
                        tooltip: fwOk ? "eGPU idle — safe to sleep or unplug" : "eGPU attached — install GSP firmware to begin"
                    )
                    self.statusHeaderItem.title = fwOk ? "eGPU Idle — Safe to Unplug" : "eGPU Attached — Firmware Needed"
                    self.hwDetailItem.title = "Hardware: Blackwell eGPU Attached"
                    self.stopBrokerItem.isEnabled = false
                } else {
                    self.setStatusDot(
                        color: .secondaryLabelColor,
                        text: "No eGPU",
                        tooltip: "No NVGPUDriver device attached (plug in eGPU or reboot after kext install)"
                    )
                    self.statusHeaderItem.title = "No eGPU Detected — Safe"
                    self.hwDetailItem.title = "Hardware: Not Attached"
                    self.stopBrokerItem.isEnabled = false
                }
            }
        }
    }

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
            // Send DART-safe SIGTERM to nvgpu-brokerd and wait cleanly for GSP halt before allowing sleep.
            gracefulStopBroker(timeoutSeconds: 12.0)
            IOAllowPowerChange(rootPort, arg)
        default:
            break
        }
    }

    private func gracefulStopBroker(timeoutSeconds: Double) {
        let pids = brokerPids()
        guard !pids.isEmpty else { return }
        for pid in pids {
            kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if brokerPids().isEmpty {
                break
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        refreshStatus()
    }

    private func runInTerminal(_ command: String) {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        _ = runShell(["/usr/bin/osascript", "-e", script])
    }

    @objc private func stopBrokerSafely() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.gracefulStopBroker(timeoutSeconds: 20.0)
        }
    }

    @objc private func launchSteamOnEGPU() {
        runInTerminal("\(nvgpuCli) run --steam")
    }

    @objc private func runDoctor() {
        runInTerminal("\(nvgpuCli) doctor")
    }

    @objc private func setupFirmware() {
        runInTerminal("sudo \(nvgpuCli) setup")
    }

    @objc private func openBrokerLog() {
        let logPath = FileManager.default.fileExists(atPath: brokerLog) ? brokerLog : "/tmp/nvgpu_broker_sikarugir.log"
        if FileManager.default.fileExists(atPath: logPath) {
            NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
        } else {
            runInTerminal("echo 'No broker log found yet at \(brokerLog)'; \(nvgpuCli) status")
        }
    }

    @objc private func openUninstaller() {
        runInTerminal("sudo \(nvgpuCli) uninstall")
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
