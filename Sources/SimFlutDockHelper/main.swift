import AppKit
import Darwin

// One instance per launch, independent of the login item. The app cannot run
// its normal stop/timeout handlers after a crash or Force Quit.
private func runFlutter() -> Never {
    guard CommandLine.argc >= 4, let owner = pid_t(CommandLine.arguments[2]),
        owner > 1, getppid() == owner, getpgrp() == getpid()
    else { exit(1) }

    // Arm the kernel notification before starting Flutter. Recheck the parent
    // after registration to close the startup race, including PID reuse.
    let queue = kqueue()
    var watch = kevent(
        ident: UInt(owner), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
        fflags: NOTE_EXIT, data: 0, udata: nil)
    guard queue >= 0, kevent(queue, &watch, 1, nil, 0, nil) == 0, getppid() == owner else {
        perror("Fluttios: monitoring parent")
        exit(1)
    }

    // Keep the guard alive during graceful group termination. exec resets
    // caught signals to their default disposition in the Flutter process.
    signal(SIGTERM, { _ in })
    let arguments = CommandLine.unsafeArgv.advanced(by: 3)
    var child: pid_t = 0
    let result = posix_spawn(&child, arguments[0]!, nil, nil, arguments, environ)
    guard result == 0 else {
        errno = result
        perror("Fluttios: starting Flutter")
        exit(1)
    }
    DispatchQueue.global().async {
        var event = kevent()
        while kevent(queue, nil, 0, &event, 1, nil) == -1 && errno == EINTR {}
        // Only this isolated group, never another launch or a saved PID.
        kill(0, SIGKILL)
    }
    var status: Int32 = 0
    while waitpid(child, &status, 0) == -1 {
        if errno != EINTR { exit(1) }
    }
    // Flutter may exit on stdin EOF before the notification thread runs.
    if getppid() != owner { kill(0, SIGKILL) }
    let terminationSignal = status & 0x7f
    exit(terminationSignal == 0 ? (status >> 8) & 0xff : terminationSignal)
}

if CommandLine.arguments.dropFirst().first == "--run-flutter" { runFlutter() }

// Lifetime lock prevents duplicate helper instances, including a manual launch.
let lockURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Fluttios/helper.lock")
try? FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
let lockFD = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { exit(0) }

final class Helper: NSObject, NSApplicationDelegate {
    private var observers: [NSObjectProtocol] = []
    private var simulatorRunning = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.prohibited)
        let center = NSWorkspace.shared.notificationCenter
        observers.append(
            center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) {
                [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                    ["com.apple.iphonesimulator", "com.apple.dt.Devices"].contains(app.bundleIdentifier ?? "")
                else { return }
                self?.simulatorRunning = true
                self?.showParent()
            })
        observers.append(
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) {
                [weak self] _ in
                self?.simulatorRunning = ["com.apple.iphonesimulator", "com.apple.dt.Devices"].contains {
                    !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
                }
                // Parent independently receives the same event, hides its panel, and keeps
                // session state tied to Flutter events. The helper continues waiting.
            })
        let distributed = DistributedNotificationCenter.default()
        observers.append(
            distributed.addObserver(forName: Notification.Name("com.fluttios.helper.quit"), object: nil, queue: .main) {
                _ in NSApp.terminate(nil)
            })
        if ["com.apple.iphonesimulator", "com.apple.dt.Devices"].contains(where: {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        }) {
            simulatorRunning = true
            showParent()
        }
    }
    private func showParent() {
        // .../SimFlutDock.app/Contents/Library/LoginItems/SimFlutDockHelper.app
        var url = Bundle.main.bundleURL
        for _ in 0..<4 { url.deleteLastPathComponent() }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.arguments = ["--background"]
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
    }
    deinit {
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }
}
let delegate = Helper()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
