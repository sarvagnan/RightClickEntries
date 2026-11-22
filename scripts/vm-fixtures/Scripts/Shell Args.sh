#!/bin/bash
# No manifest: titled by its file name, in every menu, no requirement.
IFS='|'
printf '%s' "shell|$*" | /usr/bin/pbcopy
