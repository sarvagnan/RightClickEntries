#!/bin/bash
IFS='|'
printf '%s' "twofiles|$*" | /usr/bin/pbcopy
