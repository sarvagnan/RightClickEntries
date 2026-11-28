// Invoked by vm-guest.sh inside a disposable Tart guest.
ObjC.import("AppKit");
ObjC.import("ApplicationServices");

function attribute(element, name) {
    const value = Ref();
    if ($.AXUIElementCopyAttributeValue(element, $(name), value) !== 0) return null;
    return ObjC.castRefToObject(value[0]);
}

function elements(element, name) {
    const value = attribute(element, name);
    return value ? Array.from({ length: value.count }, (_, index) => value.objectAtIndex(index)) : [];
}

function text(element, name) {
    const value = attribute(element, name);
    return value ? ObjC.unwrap(value) : null;
}

function run([name]) {
    const board = $.NSPasteboard.pasteboardWithName(name);
    while (ObjC.unwrap(board.stringForType($.NSPasteboardTypeString)) !== "requested") {
        $.NSThread.sleepForTimeInterval(0.25);
    }

    const deadline = Date.now() + 15000;
    while (Date.now() < deadline) {
        const agents = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.apple.UserNotificationCenter");
        if (agents.count > 0) {
            const app = $.AXUIElementCreateApplication(agents.objectAtIndex(0).processIdentifier);
            for (const window of elements(app, "AXWindows")) {
                const children = elements(window, "AXChildren");
                const messages = children.map(element => text(element, "AXValue")).filter(value => typeof value === "string");
                if (!messages.some(message => message.startsWith("“RightClickEntries” wants access to control “Finder”."))) continue;
                const allow = children.find(element => text(element, "AXRole") === "AXButton" && text(element, "AXTitle") === "Allow");
                if (!allow) continue;

                const message = messages.join("\n");
                board.clearContents;
                if (!board.setStringForType(message, $.NSPasteboardTypeString)) {
                    throw new Error("Could not save the Finder Automation prompt text");
                }
                const result = $.AXUIElementPerformAction(allow, $("AXPress"));
                if (result !== 0) throw new Error(`Could not click Allow for Finder Automation (AX error ${result})`);
                return message;
            }
        }
        $.NSThread.sleepForTimeInterval(0.25);
    }
    return "No Finder Automation prompt appeared";
}
