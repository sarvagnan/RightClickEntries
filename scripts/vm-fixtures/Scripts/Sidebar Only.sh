#!/bin/bash
IFS='|'
printf '%s' "sidebar|$*" | /usr/bin/pbcopy
