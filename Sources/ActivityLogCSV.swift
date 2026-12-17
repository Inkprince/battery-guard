import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct ActivityLogCSV: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }

    let text: String

    init(events: [GuardController.LogEvent]) {
        let formatter = ISO8601DateFormatter()
        let rows = events.map { event in
            let kind: String
            switch event.kind {
            case .warning: kind = "warning"
            case .cancelled: kind = "cancelled"
            case .shutdown: kind = "shutdown"
            case .slept: kind = "slept"
            case .other: kind = "other"
            }
            return [event.date.map { formatter.string(from: $0) } ?? "", kind, event.message]
                .map(Self.quoted).joined(separator: ",")
        }
        text = (["timestamp,event,message"] + rows).joined(separator: "\r\n") + "\r\n"
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }

    private static func quoted(_ field: String) -> String {
        "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
