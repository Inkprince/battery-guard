import Foundation

// Run with scripts/test-activity-export.sh. No helper is installed or started.
@main
enum ActivityLogCSVTests {
    static func main() throws {
        typealias Event = GuardController.LogEvent
        let events = [
            Event(id: 3, date: Date(timeIntervalSince1970: 0),
                  message: "Shutting down now", kind: .shutdown),
            Event(id: 2, date: nil, message: "Shutdown cancelled, AC connected", kind: .cancelled),
            Event(id: 1, date: Date(timeIntervalSince1970: 60),
                  message: "Shutting down in \"60\" seconds\r\nSave your work", kind: .warning),
            Event(id: 0, date: nil, message: "Battery status — café 🔋", kind: .other)
        ]
        let expected = "timestamp,event,message\r\n"
            + "\"1970-01-01T00:00:00Z\",\"shutdown\",\"Shutting down now\"\r\n"
            + "\"\",\"cancelled\",\"Shutdown cancelled, AC connected\"\r\n"
            + "\"1970-01-01T00:01:00Z\",\"warning\",\"Shutting down in \"\"60\"\" seconds\r\nSave your work\"\r\n"
            + "\"\",\"other\",\"Battery status — café 🔋\"\r\n"
        let document = ActivityLogCSV(events: events)
        precondition(document.text == expected, "Export must preserve order, UTC dates, types and escaped messages")
        precondition(ActivityLogCSV(events: []).text == "timestamp,event,message\r\n",
                     "An empty export must still have a header")

        // Optionally write a fixture for an independent CSV reader to validate.
        if CommandLine.arguments.count > 1 {
            try document.text.write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
        }
        print("Activity CSV tests passed")
    }
}
