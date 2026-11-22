#!/bin/bash
IFS='|'
printf '%s' "files|$*" | /usr/bin/pbcopy
