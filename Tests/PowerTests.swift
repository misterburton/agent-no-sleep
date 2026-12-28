import Foundation

enum PowerTests {
    static func main() throws {
        // CI runs this branch as the standard account so getuid() is its real UID.
        if CommandLine.arguments.count == 2 {
            switch CommandLine.arguments[1] {
            case "install": print(Power.install)
            case "uninstall": print(Power.uninstall)
            case "rule": print(Power.rule)
            case "authorize":
                // Before setup this account cannot validate sudo credentials.
                // Even with the lock held, setup must reach that check first.
                try Power.withSettingsLock {
                    let result = run("./agent-no-sleep", ["setup"])
                    precondition(result.status == 77 && result.output.contains("Administrator command failed"))
                }
            case "contend":
                // Hold the menu app's lock until another process times out.
                try Power.withSettingsLock {
                    let result = run("./agent-no-sleep", ["on", "--json"])
                    precondition(result.status == 1 && result.output.contains("Could not lock"))
                }
            default: fatalError("Unknown fixture")
            }
            return
        }
        ActivityTests.main()
        let off = ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"]
        precondition(Power.allowSleepArguments(installed: true, legacy: false) == off)
        precondition(Power.allowSleepArguments(installed: true, legacy: true) == off)
        precondition(Power.allowSleepArguments(installed: false, legacy: true) ==
            ["-n", "/Library/PrivilegedHelperTools/sleepbar-ctl", "off"])
        precondition(Power.allowSleepArguments(installed: false, legacy: false) == nil)
        var events: [String] = []
        let temporary = Power.requestSleep(wasDisabled: true, change: { disabled in
            events.append(disabled ? "restore" : "clear")
            return .verified
        }, sleep: {
            events.append("sleep")
            return true
        }, notify: { events.append("notify") })
        precondition(temporary == .requested && events == ["clear", "notify", "sleep"])
        var changes: [Bool] = []
        let rejected = Power.requestSleep(wasDisabled: true, change: {
            changes.append($0)
            return .verified
        }, sleep: { false }, notify: {})
        precondition(rejected == .rejected && changes == [false, true])
        let denied = Power.requestSleep(wasDisabled: true, change: { _ in .failed },
                                        sleep: { fatalError("Permission denied") }, notify: {})
        precondition(denied == .denied)
        let uncertain = Power.requestSleep(wasDisabled: true, change: { $0 ? .failed : .unconfirmed },
                                           sleep: { fatalError("Change unconfirmed") }, notify: {})
        precondition(uncertain == .restoreFailed)
        let requested = Power.requestSleep(wasDisabled: false, change: { _ in fatalError("Already allowed") },
                                           sleep: { true }, notify: {})
        precondition(requested == .requested)

        // Use the locked snapshot rather than the previous menu tick's active jobs.
        var stored = Activity()
        stored.automatic = true
        stored.jobs["still-running"] = "Codex"
        let latest = stored
        for result in [Power.SleepRequest.rejected, .denied, .restoreFailed, .requested] {
            let attempt = Power.sleepNow(wasDisabled: true, read: { stored }, save: {
                stored = $0
                return true
            }, request: { _ in
                precondition(!stored.automatic && stored.jobs.isEmpty)
                return result
            })
            precondition(attempt == result)
            precondition(stored == (result == .requested ? Activity() : latest))
        }
        // Failed verification and failed preference writes both roll back a new hold.
        for outcome in [Power.Change.unconfirmed, .verified] {
            changes = []
            let result = Power.setManual(true, wasDisabled: false, change: {
                changes.append($0)
                return $0 ? outcome : .verified
            }, save: { false })
            precondition(result == .reverted && changes == [true, false])
        }
        let existing = Power.setManual(true, wasDisabled: true, change: { _ in
            fatalError("An existing hold must not be released")
        }, save: { false })
        precondition(existing == .checkRequired)
        let rollbackFailed = Power.setManual(true, wasDisabled: false, change: {
            $0 ? .unconfirmed : .failed
        }, save: { false })
        precondition(rollbackFailed == .checkRequired)
        precondition(Power.isDisabled(" SleepDisabled\t\t1\n") == true)
        precondition(Power.isDisabled(" SleepDisabled   0") == false)
        precondition(Power.isDisabled("Currently in use:\n sleep 10") == false)
        precondition(Power.isDisabled(" SleepDisabled 11") == nil)
        precondition(Power.isDisabled("error") == nil)
        precondition(Power.rule == "#\(getuid()) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0")
        for (name, script) in [("install", Power.install), ("uninstall", Power.uninstall)] {
            var error: NSDictionary?
            let prompt = NSAppleScript(source: adminSource(script: script, prompt: "Test"))
            precondition(prompt?.compileAndReturnError(&error) == true, "\(String(describing: error))")
            // Round-trip the literal without executing the privileged operation.
            let literal = NSAppleScript(source: "return " + appleScriptString(script))
            let decoded = literal?.executeAndReturnError(&error).stringValue
            precondition(decoded == script, "AppleScript changed the shell script")
            try script.write(toFile: "build/\(name).sh", atomically: true, encoding: .utf8)
        }
        try (Power.rule + "\n").write(toFile: "build/rule", atomically: true, encoding: .utf8)
        print("Power state, sudoers rule and authorization scripts passed")
    }
}
