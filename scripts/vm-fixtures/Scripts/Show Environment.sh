#!/bin/bash
# The Developer ID download sets these; the App Store edition can't.
printf '%s' "env|${FT_MENU_KIND-unset}|${FT_TARGET_DIR-unset}|${FT_SELECTION-unset}" | /usr/bin/pbcopy
