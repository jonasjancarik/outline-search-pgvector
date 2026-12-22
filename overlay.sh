#!/bin/bash
set -eu
src=${1:?Outline v1.12.0}
dest=${2:?new build directory}
test "$(git -C "$src" describe --tags --exact-match HEAD)" = v1.12.0
mkdir "$dest"
set -o pipefail
git -C "$src" archive HEAD | tar -xf - -C "$dest"
test -s "$dest/LICENSE"
cp -R "$(dirname "$0")/search-pgvector" "$dest/plugins/"
file="$dest/plugins/search-postgres/server/PostgresSearchProvider.ts"
grep -q 'private static async buildWhere(' "$file"
perl -pi -e '
s/private static async buildWhere\(/protected static async buildWhere(/;
s/^(\s*)Document.membershipDocumentIds\(model.id\),/$1Document.membershipDocumentIds(model.id, { skipCache: process.env.SEARCH_PROVIDER === "pgvector" }),/;
s/^(\s*)model.collectionIds\(\),/$1model.collectionIds({ skipCache: process.env.SEARCH_PROVIDER === "pgvector" }),/;
' "$file"
test "$(grep -c 'skipCache: process.env.SEARCH_PROVIDER' "$file")" = 2
