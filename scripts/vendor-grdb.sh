#!/bin/sh
# Обновляет Vendor/GRDB: скачивает тег GRDB и включает в нём SQLCipher (официальный путь GRDB — правка его Package.swift).
# Использование: scripts/vendor-grdb.sh v7.12.1
set -eu
TAG="${1:?usage: vendor-grdb.sh <tag>}"
cd "$(dirname "$0")/.."
TMP="$(mktemp -d "${TMPDIR:-/tmp}/grdb.XXXXXX")"
curl -fsSL "https://codeload.github.com/groue/GRDB.swift/tar.gz/refs/tags/$TAG" | tar -xz --exclude '*/.*' --strip-components=1 -C "$TMP"
rm -rf Vendor/GRDB && mkdir -p Vendor/GRDB
cp -R "$TMP/GRDB" "$TMP/Sources" "$TMP/Package.swift" "$TMP/LICENSE" Vendor/GRDB/
rm -rf Vendor/GRDB/Sources/GRDBSQLite "$TMP"
python3 - Vendor/GRDB/Package.swift "$TAG" <<'PY'
import re, sys
p, tag = sys.argv[1], sys.argv[2]
s = open(p).read()
s = re.sub(r'^//(dependencies\.append\(\.package\(url: "https://github.com/sqlcipher.*|cSettings\.append.*CODEC.*|swiftSettings\.append.*(CODEC|SQLCipher).*)$', r'\1', s, flags=re.M)
s = s.replace('        .library(name: "GRDBSQLite", targets: ["GRDBSQLite"]),\n', '')
s = re.sub(r'        \.systemLibrary\(\n            name: "GRDBSQLite",\n            providers: .*\n', '', s)
s = s.replace('                .target(name: "GRDBSQLite"),\n', '')
s = re.sub(r'^        //(\.target\(|    name: "GRDBSQLCipher",|    dependencies: \[\.product\(name: "SQLCipher".*|\),)$', r'        \1', s, flags=re.M)
s = re.sub(r'^                //(\.product\(name: "SQLCipher".*|\.target\(name: "GRDBSQLCipher"\),)$', r'                \1', s, flags=re.M)
s = re.sub(r'        \.testTarget\(\n.*?\n            \]\)\n(?=    \],)', '', s, flags=re.S)
body = s.split('let package')[1]
assert 'GRDBSQLite"' not in body and 'testTarget' not in body, "патч не применился"
assert '.define("SQLCipher")' in s and 'name: "GRDBSQLCipher"' in s
open(p, 'w').write(f'// Vendored GRDB {tag}, patched for SQLCipher by scripts/vendor-grdb.sh. Do not edit by hand.\n' + s)
PY
echo "Vendor/GRDB = GRDB $TAG + SQLCipher"
