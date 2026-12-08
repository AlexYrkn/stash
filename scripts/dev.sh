#!/bin/sh
# Сборка для разработки: build/stash-dev.app с данными в ~/Library/Application Support/stash-dev.
exec env FLAVOR=dev "$(dirname "$0")/bundle.sh"
