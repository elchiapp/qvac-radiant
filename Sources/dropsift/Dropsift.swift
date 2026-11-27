import AppKit
import Combine
import ArgumentParser
import DropsiftShared
import Foundation

@main
struct Dropsift: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dropsift",
        abstract: "Private local meeting workspace with recording, transcription, and local-AI chat.",
        version: {
            let info = Bundle.main.infoDictionary ?? [:]
            let version = info["CFBundleShortVersionString"] as? String ?? "development"
            let build = info["CFBundleVersion"] as? String ?? "local"
            return "\(version) (\(build))"
        }(),
        subcommands: [Run.self, Doctor.self, Install.self, ModelSetupCheck.self, SpeechBenchmark.self, DictationQACheck.self, AppWorkspaceQACheck.self],
        defaultSubcommand: Run.self
    )
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Open the QVAC Radiant desktop app (default)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    func run() throws {
        // ArgumentParser invokes run() on the main thread; promote that fact
        // to the type system so AppKit calls are cleanly isolated.
        try MainActor.assumeIsolated { try runMain() }
    }

    @MainActor
    private func runMain() throws {
        let root = Config.resolveRoot(cliOverride: out)

        // Non-blocking: permissions prompt on first recording, so warnings at
        // startup are informational, not fatal.
        // Folder validation belongs to the asynchronous initial library load.
        // Creating or inspecting a File Provider directory here can block the
        // main thread before the application has an event loop or window.
        let checks = [
            DoctorReport.checkMicrophone(), DoctorReport.checkSystemAudio(),
            DoctorReport.checkTranscription(),
        ]
        if !DoctorReport.allOK(checks) {
            FileHandle.standardError.write(Data("startup checks failed:\n".utf8))
            DoctorReport.print(checks)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        DesktopAppearance.apply(AppAppearance.resolve(
            UserDefaults.standard.string(forKey: AppAppearance.preferenceKey)
        ))

        let controller = AppController(root: root)
        app.delegate = controller

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler {
            FileHandle.standardError.write(Data("\nshutting down\n".utf8))
            MainActor.assumeIsolated { controller.shutdown() }
        }
        sigint.resume()
        signal(SIGINT, SIG_IGN)

        FileHandle.standardError.write(Data(
            "dropsift up · iCloud library → \(root.path) · ^C to quit\n".utf8
        ))
        app.run()
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check microphone, system audio, and recordings folder."
    )

    @Flag(name: .long, help: "Verify bundled tokenizer and speech resources without reading the user library.")
    var packageResources = false

    func run() throws {
        if packageResources {
            try PackageResourceCheck.run()
            return
        }
        let checks = DoctorReport.run(recordingsRoot: Config.resolveRoot(cliOverride: nil))
        DoctorReport.print(checks)
        if !DoctorReport.allOK(checks) {
            throw ExitCode(1)
        }
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let model: AppModel
    private let menuBar = MenuBarController()
    private let meetingNotifications = MeetingNotificationController()
    private var meetingAutoStop = MeetingRecordingAutoStopState()
    private var terminationIsPending = false
    private let dictationHUD = DictationHUD()
    private var dictationObservation: AnyCancellable?
    private var shortcutObservation: AnyCancellable?
    private var readinessObservation: AnyCancellable?
    private var lastWorkspaceReady: Bool?
    private lazy var mainWindow = DropsiftWindowController(model: model)

    init(root: URL) {
        model = AppModel(root: root)
        super.init()

        menuBar.onShow = { [weak self] in self?.showWindow() }
        menuBar.onToggle = { [weak self] in self?.model.toggleRecording() }
        menuBar.onOpenFolder = { [weak self] in self?.model.openRecordingsFolder() }
        menuBar.onQuit = { [weak self] in self?.shutdown() }
        menuBar.onDictate = { [weak self] in self?.model.dictation.toggle() }
        menuBar.onCopyDictation = { [weak self] in self?.model.dictation.copyLastTranscript() }
        menuBar.onSettings = { [weak self] in self?.showSettingsFromMenu(nil) }
        model.dictation.canStart = { [weak self] in self?.model.canUseWorkspace == true }
        model.dictation.onTranscribe = { [weak self] directory in
            guard let self else { throw CancellationError() }
            return try await self.model.transcribeDictation(directory)
        }
        model.dictation.onOpenRecording = { [weak self] id in
            guard let self else { return }
            self.model.selectedRecordingID = id
            self.model.selectedTimelineItemID = "recording:\(id)"
            self.model.section = .timeline
            self.showWindow()
        }
        model.globalShortcuts.onDictationPressed = { [weak self] in
            guard let self else { return }
            self.model.dictation.shortcutPressed(mode: self.model.globalShortcuts.preferences.mode)
        }
        model.globalShortcuts.onDictationReleased = { [weak self] in self?.model.dictation.shortcutReleased() }
        model.globalShortcuts.onShowApp = { [weak self] in self?.showWindow() }
        dictationObservation = model.dictation.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in
            guard let self else { return }
            self.menuBar.updateDictation(self.model.dictation, shortcuts: self.model.globalShortcuts)
            self.dictationHUD.update(self.model.dictation)
        }
        shortcutObservation = model.globalShortcuts.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in
            guard let self else { return }
            self.menuBar.updateDictation(self.model.dictation, shortcuts: self.model.globalShortcuts)
        }
        menuBar.updateDictation(model.dictation, shortcuts: model.globalShortcuts)
        menuBar.updateWorkspaceReady(model.canUseWorkspace, dictation: model.dictation, shortcuts: model.globalShortcuts)
        readinessObservation = model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in
            guard let self, self.lastWorkspaceReady != self.model.canUseWorkspace else { return }
            self.lastWorkspaceReady = self.model.canUseWorkspace
            self.menuBar.updateWorkspaceReady(self.model.canUseWorkspace, dictation: self.model.dictation, shortcuts: self.model.globalShortcuts)
        }
        menuBar.update(recording: false, elapsed: nil)
        meetingNotifications.onStartRecording = { [weak self] meeting in
            guard let self, !self.model.isRecording else { return }
            self.meetingAutoStop.meetingDetected(meeting)
            self.model.startRecording()
            self.showWindow()
        }
        model.onMeetingDetected = { [weak self] meeting in
            guard let self else { return }
            self.meetingAutoStop.meetingDetected(meeting)
            if !self.model.isRecording {
                self.meetingNotifications.proposeRecording(for: meeting)
            }
        }
        model.onMeetingEnded = { [weak self] meeting in
            guard let self else { return }
            let shouldStop = self.meetingAutoStop.meetingEnded(meeting)
            guard self.model.isRecording, shouldStop else { return }
            self.model.stopRecording()
            self.meetingNotifications.reportAutomaticallyStopped(for: meeting)
        }

        model.onRecordingStateChange = { [weak self] recording, elapsed in
            self?.menuBar.update(recording: recording, elapsed: elapsed)
            if recording {
                self?.meetingAutoStop.recordingStarted()
            } else {
                self?.meetingAutoStop.recordingStopped()
            }
        }
        model.onTranscriptionStateChange = { [weak self] status in
            self?.menuBar.updateTranscription(status)
            self?.model.dictation.updateTranscriptionStatus(status)
        }

        installMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        meetingNotifications.configure()
        showWindow()
        model.startServices()
        model.globalShortcuts.start()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        showWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        dictationHUD.close()
        model.shutdown()
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        guard !terminationIsPending else { return .terminateLater }
        terminationIsPending = true
        model.shutdown()
        Task { [weak self] in
            await self?.model.finishShutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func showWindow() {
        mainWindow.showWindow(nil)
        mainWindow.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func shutdown() {
        NSApp.terminate(nil)
    }

    @objc private func showSettingsFromMenu(_ sender: Any?) {
        showWindow()
        model.showingSettings = true
    }

    @objc private func quitFromMenu(_ sender: Any?) {
        shutdown()
    }

    @objc private func openBetaGuide(_ sender: Any?) { AppDocument.betaGuide.open() }
    @objc private func openPrivacy(_ sender: Any?) { AppDocument.privacy.open() }
    @objc private func openNotices(_ sender: Any?) { AppDocument.notices.open() }

    private func installMainMenu() {
        let mainMenu = NSMenu(title: "Main Menu")

        let applicationMenu = NSMenu(title: "QVAC Radiant")
        let applicationMenuItem = NSMenuItem(title: "QVAC Radiant", action: nil, keyEquivalent: "")
        applicationMenuItem.submenu = applicationMenu
        mainMenu.addItem(applicationMenuItem)

        let about = NSMenuItem(
            title: "About QVAC Radiant",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        about.target = NSApp
        applicationMenu.addItem(about)
        applicationMenu.addItem(.separator())

        let settings = NSMenuItem(
            title: "Settings…",
            action: #selector(showSettingsFromMenu(_:)),
            keyEquivalent: ","
        )
        settings.target = self
        applicationMenu.addItem(settings)
        applicationMenu.addItem(.separator())

        let servicesMenu = NSMenu(title: "Services")
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = servicesMenu
        applicationMenu.addItem(services)
        NSApp.servicesMenu = servicesMenu
        applicationMenu.addItem(.separator())

        let hide = NSMenuItem(
            title: "Hide QVAC Radiant",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        hide.target = NSApp
        applicationMenu.addItem(hide)

        let hideOthers = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        hideOthers.target = NSApp
        applicationMenu.addItem(hideOthers)

        let showAll = NSMenuItem(
            title: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        showAll.target = NSApp
        applicationMenu.addItem(showAll)
        applicationMenu.addItem(.separator())

        let quit = NSMenuItem(
            title: "Quit QVAC Radiant",
            action: #selector(quitFromMenu(_:)),
            keyEquivalent: "q"
        )
        quit.target = self
        applicationMenu.addItem(quit)

        let fileMenu = NSMenu(title: "File")
        let fileMenuItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)
        fileMenu.addItem(
            NSMenuItem(
                title: "Close Window",
                action: #selector(NSWindow.performClose(_:)),
                keyEquivalent: "w"
            )
        )

        let editMenu = NSMenu(title: "Edit")
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        editMenu.addItem(
            NSMenuItem(
                title: "Undo",
                action: Selector(("undo:")),
                keyEquivalent: "z"
            )
        )
        let redo = NSMenuItem(
            title: "Redo",
            action: Selector(("redo:")),
            keyEquivalent: "z"
        )
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(
            NSMenuItem(
                title: "Cut",
                action: #selector(NSText.cut(_:)),
                keyEquivalent: "x"
            )
        )
        editMenu.addItem(
            NSMenuItem(
                title: "Copy",
                action: #selector(NSText.copy(_:)),
                keyEquivalent: "c"
            )
        )
        editMenu.addItem(
            NSMenuItem(
                title: "Paste",
                action: #selector(NSText.paste(_:)),
                keyEquivalent: "v"
            )
        )
        editMenu.addItem(
            NSMenuItem(
                title: "Select All",
                action: #selector(NSText.selectAll(_:)),
                keyEquivalent: "a"
            )
        )

        let viewMenu = NSMenu(title: "View")
        let viewMenuItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)
        let fullScreen = NSMenuItem(
            title: "Enter Full Screen",
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fullScreen)

        let windowMenu = NSMenu(title: "Window")
        let windowMenuItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        windowMenu.addItem(
            NSMenuItem(
                title: "Minimize",
                action: #selector(NSWindow.performMiniaturize(_:)),
                keyEquivalent: "m"
            )
        )
        windowMenu.addItem(
            NSMenuItem(
                title: "Zoom",
                action: #selector(NSWindow.performZoom(_:)),
                keyEquivalent: ""
            )
        )
        windowMenu.addItem(.separator())
        let bringAllToFront = NSMenuItem(
            title: "Bring All to Front",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        bringAllToFront.target = NSApp
        windowMenu.addItem(bringAllToFront)
        NSApp.windowsMenu = windowMenu

        let helpMenu = NSMenu(title: "Help")
        let helpMenuItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)
        NSApp.helpMenu = helpMenu
        for (title, action) in [
            ("QVAC Radiant Getting Started", #selector(openBetaGuide(_:))),
            ("Privacy & Data", #selector(openPrivacy(_:))),
            ("Open-source Licenses", #selector(openNotices(_:))),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            helpMenu.addItem(item)
        }

        NSApp.mainMenu = mainMenu
    }
}

struct MeetingRecordingAutoStopState: Sendable {
    private(set) var detectedMeetingBundleID: String?
    private(set) var recordingMeetingBundleID: String?

    mutating func meetingDetected(_ meeting: DetectedMeeting) {
        detectedMeetingBundleID = meeting.bundleID
        if recordingMeetingBundleID != nil {
            recordingMeetingBundleID = meeting.bundleID
        }
    }

    mutating func recordingStarted() {
        recordingMeetingBundleID = detectedMeetingBundleID
    }

    mutating func recordingStopped() {
        recordingMeetingBundleID = nil
    }

    mutating func meetingEnded(_ meeting: DetectedMeeting) -> Bool {
        let shouldStop = recordingMeetingBundleID == meeting.bundleID
        if detectedMeetingBundleID == meeting.bundleID {
            detectedMeetingBundleID = nil
        }
        if shouldStop {
            recordingMeetingBundleID = nil
        }
        return shouldStop
    }
}
