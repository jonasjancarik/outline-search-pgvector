# Outline search with pgvector

Experimental search provider for Outline v1.12.0 and PostgreSQL 16. It combines lexical results and exact cosine search using reciprocal rank fusion. The provider reuses Outline's user filters. Team searches, title suggestions and explicit sorts retain the built-in provider.

## Build in a new directory

Use a local Outline checkout at the exact v1.12.0 tag. The overlay exports the tracked tree with its original license, copies the plugin and exposes PostgresSearchProvider.buildWhere to subclasses in the copy. In pgvector mode it also bypasses the cached document and collection membership lists for every search, so group membership changes take effect on the next request.

```sh
build="$(mktemp -d)/outline"
bash overlay.sh /path/to/outline "$build"
(cd "$build" && corepack yarn install --immutable --mode=skip-build && node build.js && node_modules/.bin/tsc -p tsconfig.json)
```

## Test on an isolated database

Use an offline copy of the Outline database with vector and unaccent available. Never run checks.sql on a live instance. It temporarily modifies documents and assumes at least two indexed documents without existing embeddings.

```sh
psql -X -v ON_ERROR_STOP=1 -f schema.sql
psql -X -v ON_ERROR_STOP=1 -v collection="$COLLECTION_ID" -f backfill.sql
psql -X -v ON_ERROR_STOP=1 -v collection="$COLLECTION_ID" -f status.sql
psql -X -v ON_ERROR_STOP=1 -f checks.sql
```

Run schema.sql once. Repeat backfill.sql for each collection and to reconcile missing revisions. Select SEARCH_PROVIDER=pgvector for the server and worker. Restore SEARCH_PROVIDER=postgres and restart both to return to the original search. The database trigger remains installed.

## Local embeddings

Use Node 26 and node-llama-cpp 3.20.0. Set SVJ_MODULES to the absolute node_modules directory and SVJ_MODEL to the local EmbeddingGemma 300M Q8_0 GGUF. The model checksum and 768 dimensions are checked. The svj schema and SVJ_* variables are retained for compatibility.

Run node model.mjs for Metal or node model.mjs cpu for CPU queries. Create a private /run/svj directory shared with the app under the same UID. Without the Unix socket, searches fall back to lexical ranking.

For batch work, pause competing workers first. Export only approved hash and input pairs from svj.missing as JSON lines. On a Metal host run SVJ_WORKERS_PAUSED=confirmed node model.mjs batch with those lines on stdin. The flag acknowledges coordination and does not pause workers. Validate output before importing with psql -X -v ON_ERROR_STOP=1 -f vectors.sql and the JSON lines on stdin. Keep all documents, embeddings and credentials outside Git.

This prototype has no production rollout or independent relevance validation. Verify authorization, index coverage and latency with your own data before enabling it.

## Exact queries and access tests

For identifiers such as REF-893, the ranker rewards repeated entries at the beginning of a line. For one or two alphabetic words, literal matches take priority, with an additional boost for title matches. Other results use reciprocal rank fusion. Existing isolated installations can replace just the svj.search function from schema.sql without re-embedding documents.

In a freshly migrated Outline test database, install schema.sql and point DATABASE_URL and REDIS_URL at dedicated test services. From the overlaid Outline root run:

```sh
NODE_ENV=test SEARCH_PROVIDER=pgvector yarn test:server plugins/search-pgvector/server/access.test.ts
```

The tests use temporary users, a restricted API key, real HTTP routes and PostgreSQL. They substitute a deterministic vector for the model. The MCP collection filter requires collection access even when a document is shared directly.
