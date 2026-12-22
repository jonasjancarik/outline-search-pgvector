-- Report aggregate counts only. Scope by approved collection.
WITH docs AS (
 SELECT id, "revisionCount" revision, "updatedAt" changed FROM documents
 WHERE "collectionId"=:'collection' AND "deletedAt" IS NULL AND NOT template
), coverage AS (
 SELECT id, revision, changed, count(p.seq) passages, count(e.value) vectors
 FROM docs LEFT JOIN svj.passage p ON p.doc=id AND p.rev=revision
 LEFT JOIN svj.embedding e ON p.fingerprint=e.fingerprint AND e.model=svj.model()
 GROUP BY id,revision,changed
)
SELECT count(*) documents,sum(passages) passages,sum(vectors) vectors,
 count(*) FILTER(WHERE passages=0) missing_revisions,
 now()-min(changed) FILTER(WHERE passages=0 OR passages<>vectors) oldest_pending,
 md5(string_agg(id::text||':'||revision,',' ORDER BY id)) snapshot
FROM coverage;
