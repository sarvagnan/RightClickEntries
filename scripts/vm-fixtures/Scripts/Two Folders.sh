#!/bin/bash
IFS='|'
printf '%s' "twofolders|$*" | /usr/bin/pbcopy
