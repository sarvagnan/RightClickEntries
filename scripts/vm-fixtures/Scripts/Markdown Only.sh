#!/bin/bash
IFS='|'
printf '%s' "markdown|$*" | /usr/bin/pbcopy
