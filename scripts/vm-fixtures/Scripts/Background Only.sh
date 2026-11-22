#!/bin/bash
IFS='|'
printf '%s' "background|$*" | /usr/bin/pbcopy
