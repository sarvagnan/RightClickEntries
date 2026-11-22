#!/bin/bash
echo "hello from the output window"
for path in "$@"; do echo "got $path"; done
