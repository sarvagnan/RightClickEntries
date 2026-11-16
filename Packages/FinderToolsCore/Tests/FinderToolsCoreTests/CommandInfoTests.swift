import FinderToolsCore
import Testing

struct CommandInfoTests {
    @Test func everyCommandExplainsItself() {
        for command in BuiltIn.allCases {
            let info = command.info
            #expect(!info.summary.isEmpty && info.summary.hasSuffix("."), "\(command) summary")
            #expect(info.details.count > info.summary.count, "\(command) details")
            #expect(!info.undo.isEmpty && !info.needs.isEmpty, "\(command) facts")
            #expect(!command.plainTitle.contains("▸") && !command.plainTitle.contains("…"), "\(command) title")
        }
        #expect(BuiltIn.compareFiles.plainTitle == "Compare in Compare App")
        #expect(BuiltIn.deletePermanently.info.optionKey != nil)
    }

    @Test func everyGroupHasCommands() {
        for group in BuiltIn.Group.allCases {
            #expect(BuiltIn.allCases.contains { $0.group == group })
        }
    }
}
