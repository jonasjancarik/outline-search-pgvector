-- psql -f vectors.sql < checked.ndjson
BEGIN;
CREATE TEMP TABLE incoming (item jsonb) ON COMMIT DROP;
\copy incoming FROM pstdin
DO $$
BEGIN
 IF EXISTS (
  SELECT FROM incoming i LEFT JOIN svj.passage p ON encode(p.fingerprint,'hex')=item->>'hash'
  WHERE p.doc IS NULL OR item->>'model' IS DISTINCT FROM svj.model()
   OR jsonb_typeof(item->'value') IS DISTINCT FROM 'array'
 ) THEN RAISE EXCEPTION 'Stale or incompatible embedding'; END IF;
END $$;
INSERT INTO svj.embedding
 SELECT decode(item->>'hash','hex'),svj.model(),(item->>'value')::vector(768)
 FROM incoming ON CONFLICT DO NOTHING;
COMMIT;
