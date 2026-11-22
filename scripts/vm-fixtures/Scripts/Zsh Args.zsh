#!/bin/zsh
# zsh-only syntax, so running it with another shell fails.
print -rn -- "zsh|${(j:|:)@}" | /usr/bin/pbcopy
