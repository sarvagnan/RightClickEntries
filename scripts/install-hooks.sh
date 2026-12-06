#!/bin/bash
cd "$(dirname "$0")/.." && git config core.hooksPath scripts/git-hooks && echo "Git hooks: scripts/git-hooks"
