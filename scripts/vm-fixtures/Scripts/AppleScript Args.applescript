on run argv
	set AppleScript's text item delimiters to "|"
	set the clipboard to ("applescript|" & (argv as text))
end run
