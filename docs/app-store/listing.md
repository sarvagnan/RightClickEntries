# App Store listing

What goes in App Store Connect for the Mac App Store edition.

| Field | Text |
|---|---|
| Name (30) | RightClickEntries |
| Subtitle (30) | File tools in Finder's menu |
| Category | Utilities |
| Price | Free |
| Keywords (100) | finder,right click,context menu,rename,batch,copy path,checksum,new file,script,symlink,folder size |
| Privacy policy URL | https://github.com/sarvagnan/RightClickEntries/blob/main/docs/PRIVACY.md |
| Support URL | https://github.com/sarvagnan/RightClickEntries/blob/main/docs/SUPPORT.md |
| Marketing URL | https://github.com/sarvagnan/RightClickEntries |
| App privacy | Data Not Collected |
| Copyright | 2026 Sarvagnan |

## Promotional text (170)

Copy paths, make new files, rename in bulk, check sizes and run your own scripts, all from Finder's right-click menu. You decide what appears and when.

## Description (4000)

RightClickEntries adds file tools to Finder's right-click menu and toolbar. You decide what appears and when, with rules such as "only for images" or "only when two folders are selected".

IN THE MENU
• Copy Path: POSIX, shell-escaped, quoted, file URL, file name and more
• New File: one entry for each file in your Templates folder
• Batch Rename, with rules, presets and a live preview
• Show Sizes: see what's taking up space, largest first
• Checksums: MD5 to SHA-512, and check a download against a pasted checksum
• Compare Folders: what's only on one side, newer or different
• Change Dates, Permissions and Access Control
• Toggle Hidden, Locked and Excluded from Time Machine
• Compress to ZIP, TAR.GZ, TAR.BZ2, TAR.XZ or TAR
• Make Symlink, Open in Terminal and Open in Editor

YOUR OWN SCRIPTS
Put a shell, Python, AppleScript or Automator file in the Scripts folder and it becomes a menu item. Choose which files it shows for and whether to show its output.

MADE FOR THE MAC
• Arrange the menu by dragging, with a live preview
• Undo for renames, dates, permissions and more, until the app quits
• Works with VoiceOver, the keyboard, and Light and Dark Mode
• A Command Guide explains what every command does

PRIVATE
No analytics, no account, and no log of what you do. The app makes no network requests.

GOOD TO KNOW
• After installing, turn on the Finder extension when the app asks.
• The app works only in folders you allow. Allowing your home folder covers most files; other disks are asked for the first time you use them.
• It can't make changes that need an administrator, such as changing a file's owner.

Requires macOS 27 or later.

## Review notes

RightClickEntries is a Finder Sync extension with an app for settings. No account is needed.

To try it:
1. Open the app. In the welcome window, turn on the Finder extension (System Settings ▸ General ▸ Login Items & Extensions).
2. Click Allow Access for your home folder.
3. In Finder, right-click any file in your home folder. The commands are in the menu, for example Copy Path ▸ POSIX Path, Checksums… and Batch Rename….
4. Right-click empty space in a folder and choose New File ▸ Text File.

The app lives in the menu bar and shows in the Dock only while one of its windows is open.

Folder access: the app is sandboxed with no exceptions. It reaches only folders the user picks in an open panel, kept as security-scoped bookmarks.

Scripts: users can run scripts they put in the app's Application Scripts folder themselves, through NSUserScriptTask. The app downloads no code.
