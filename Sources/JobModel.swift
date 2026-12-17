import Foundation

// What `bguard run` keeps about a job, and how it reads its options. Nothing
// here starts or stops anything (scripts/test-power.sh).

struct Job: Codable, Equatable, Identifiable {
    enum Status: String, Codable { case running, saving, paused }

    var id: String
    var name: String
    var arguments: [String]
    /// A different command to carry on with, for example one with --resume.
    var resumeCommand: String?
    var directory: String
    var environment: [String: String]
    var level: Int
    var signal: String
    var grace = 60
    var saveCommand: String?
    var autoResume = false
    var status: Status
    var started: Date
    var pausedAt: Date?
    var pausedPercent: Int?
    /// The `bguard` process looking after the job.
    var keeper: ProcID

    var resumeArguments: [String] { resumeCommand.map { ["/bin/sh", "-c", $0] } ?? arguments }
}

struct RunOptions: Equatable {
    static let signals: [String: Int32] = ["INT": 2, "TERM": 15, "USR1": 30, "USR2": 31, "HUP": 1]

    var level: Int?
    var signal = "INT"
    var grace = 60
    var name: String?
    var saveCommand: String?
    var resumeCommand: String?
    var autoResume = false
    var command: [String] = []

    struct Problem: Error, Equatable { let text: String }

    static func parse(_ args: [String]) throws -> RunOptions {
        var options = RunOptions()
        var i = 0
        func value(_ flag: String) throws -> String {
            i += 1
            guard i < args.count, args[i] != "--" else { throw Problem(text: "\(flag) needs a value.") }
            return args[i]
        }
        func number(_ flag: String, _ range: ClosedRange<Int>) throws -> Int {
            guard let n = Int(try value(flag)), range.contains(n) else {
                throw Problem(text: "\(flag) must be a number from \(range.lowerBound) to \(range.upperBound).")
            }
            return n
        }
        loop: while i < args.count {
            switch args[i] {
            case "--": i += 1; break loop
            case "--at": options.level = try number("--at", 5...95)
            case "--grace": options.grace = try number("--grace", 1...600)
            case "--name": options.name = try value("--name")
            case "--save": options.saveCommand = try value("--save")
            case "--resume": options.resumeCommand = try value("--resume")
            case "--auto-resume": options.autoResume = true
            case "--signal":
                var s = try value("--signal").uppercased()
                if s.hasPrefix("SIG") { s.removeFirst(3) }
                guard signals[s] != nil else { throw Problem(text: "--signal must be one of \(signals.keys.sorted().joined(separator: ", ")).") }
                options.signal = s
            case let flag where flag.hasPrefix("-"): throw Problem(text: "Unknown option \(flag).")
            default: break loop
            }
            i += 1
        }
        options.command = Array(args.dropFirst(i))
        guard !options.command.isEmpty else { throw Problem(text: "Say which command to run, for example: bguard run -- python train.py") }
        return options
    }
}

/// `python train.py` is better known as train.py.
func defaultJobName(_ command: [String]) -> String {
    func last(_ path: String) -> String { (path as NSString).lastPathComponent }
    let program = last(command[0])
    let runners = ["python", "node", "bun", "deno", "ruby", "perl", "sh", "bash", "zsh", "uv"]
    guard runners.contains(where: { program == $0 || program.hasPrefix($0 + "3") }),
          let script = command.dropFirst().first(where: { !$0.hasPrefix("-") && $0 != "run" }),
          !script.contains(" ") else { return program }
    return last(script)
}

/// When the job should save its work, and when it may carry on. The gap keeps
/// a job from stopping and starting around one level.
func shouldPause(percent: Int, onBattery: Bool, level: Int) -> Bool { onBattery && percent <= level }
func mayResume(percent: Int, onBattery: Bool, level: Int) -> Bool { !onBattery && percent >= min(level + 5, 95) }
/// Five points above the shutdown, so the job has time to save.
func defaultJobLevel(threshold: Int) -> Int { min(threshold + 5, 95) }
