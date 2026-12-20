#!/bin/bash
set -eu
exec "$(dirname "$0")/native.sh" --gui
