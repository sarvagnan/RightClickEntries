#!/bin/bash
IFS='|'
printf '%s' "archives|$*" | /usr/bin/pbcopy
