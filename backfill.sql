-- psql autocommit, one transaction per document. Keep input to an explicit collection.
SELECT format('SELECT svj.refresh(%L)',p.id)
FROM svj.pending p JOIN documents d ON d.id=p.id
WHERE d."collectionId"=:'collection' ORDER BY since
\gexec
ANALYZE svj.passage;
ANALYZE svj.lengths;
ANALYZE svj.embedding;
