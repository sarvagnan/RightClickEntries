#!/bin/bash
IFS='|'
printf '%s' "selection|$*" | /usr/bin/pbcopy
