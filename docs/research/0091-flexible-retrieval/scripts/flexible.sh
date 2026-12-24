#!/bin/bash
# Runs the Glacier scripts of ../../0002-glacier-restic for the Flexible
# Retrieval experiment of https://github.com/frippz/Svalbard/issues/91. The
# README in the parent folder says which commands to run, in which order.
SVALBARD_EXPERIMENT=0091 exec "$(dirname "$0")/../../0002-glacier-restic/scripts/glacier.sh" "$@"
