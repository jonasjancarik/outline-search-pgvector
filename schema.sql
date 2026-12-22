BEGIN;
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS unaccent;
CREATE SCHEMA svj;
CREATE TABLE svj.passage (
 doc uuid REFERENCES documents(id) ON DELETE CASCADE,
 rev integer NOT NULL, seq integer, body text NOT NULL,
 fingerprint bytea NOT NULL, terms tsvector NOT NULL,
 PRIMARY KEY(doc,seq)
);
CREATE TABLE svj.embedding (
 fingerprint bytea, model text, value vector(768) NOT NULL CHECK(vector_norm(value)>0),
 PRIMARY KEY(fingerprint,model)
);
CREATE TABLE svj.lengths (
 doc uuid REFERENCES documents(id) ON DELETE CASCADE PRIMARY KEY, words int NOT NULL, folded text NOT NULL
);
CREATE FUNCTION svj.model() RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT 'embeddinggemma-q8:b5ce9d77a3fc4b3b39ccb5643c36777911cc4eb46a66962eadfa3f5f60490d63:v1'
$$;
CREATE FUNCTION svj.invalidate() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 DELETE FROM svj.lengths WHERE doc=NEW.id;
 DELETE FROM svj.passage WHERE doc=NEW.id;
 RETURN NEW;
END $$;
CREATE TRIGGER svj_change AFTER UPDATE ON documents FOR EACH ROW
 WHEN (OLD."revisionCount" IS DISTINCT FROM NEW."revisionCount" OR
 OLD.content::text IS DISTINCT FROM NEW.content::text OR OLD.title IS DISTINCT FROM NEW.title
 OR OLD.text IS DISTINCT FROM NEW.text OR OLD."deletedAt" IS DISTINCT FROM NEW."deletedAt")
 EXECUTE FUNCTION svj.invalidate();

CREATE VIEW svj.pending AS
 SELECT id,"revisionCount" rev,"updatedAt" since FROM documents d
 WHERE "deletedAt" IS NULL AND NOT template AND NOT EXISTS
 (SELECT FROM svj.passage WHERE doc=d.id AND rev=d."revisionCount");

-- Read the current row under lock even for delayed and replayed jobs.
CREATE FUNCTION svj.refresh(target uuid) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE d documents; paragraph text; chunk text := ''; n int := 0; part text;
BEGIN
 SELECT * INTO d FROM documents WHERE id=target AND "deletedAt" IS NULL AND NOT template FOR UPDATE;
 IF NOT FOUND OR EXISTS(SELECT FROM svj.passage WHERE doc=target AND rev=d."revisionCount") THEN RETURN 0; END IF;
 DELETE FROM svj.passage WHERE doc=target;
 FOR paragraph IN
   SELECT unnest(regexp_split_to_array(coalesce(d.text,''), E'\n+')) WHERE d.content IS NULL
   UNION ALL
   SELECT CASE WHEN node->>'type'='heading' THEN '# ' ELSE '' END ||
    coalesce((SELECT string_agg(t#>>'{}','') FROM jsonb_path_query(node,'strict $.** ? (exists(@.text)).text') t),'')
   FROM jsonb_path_query(d.content::jsonb,'strict $.** ? (@.type == "paragraph" || @.type == "heading" || @.type == "code_block")') node
   UNION ALL SELECT NULL::text
 LOOP
   LOOP
    part := left(paragraph,1000);
    IF paragraph IS NULL OR (chunk<>'' AND (length(chunk)+length(part)>1000 OR part LIKE '# %')) THEN
     IF chunk<>'' OR n=0 THEN
      INSERT INTO svj.passage VALUES(target,d."revisionCount",n,chunk,
       sha256(convert_to('title: '||coalesce(nullif(d.title,''),'none')||' | text: '||chunk,'UTF8')),
       setweight(to_tsvector('simple',unaccent(coalesce(d.title,''))),'A') ||
       to_tsvector('simple',unaccent(chunk)));
      n:=n+1;
     END IF;
     chunk:='';
    END IF;
    EXIT WHEN paragraph IS NULL;
    chunk:=concat_ws(E'\n',nullif(chunk,''),part);
    EXIT WHEN length(paragraph)<=1000;
    paragraph:=substr(paragraph,1001);
   END LOOP;
 END LOOP;
 INSERT INTO svj.lengths
 SELECT target,7+regexp_count(coalesce(d.title,''),'[[:alnum:]]+')+sum(regexp_count(body,'[[:alnum:]]+')),
 lower(unaccent(string_agg(body,E'\n' ORDER BY seq)))
 FROM svj.passage WHERE doc=target ON CONFLICT(doc) DO UPDATE SET words=excluded.words, folded=excluded.folded;
 RETURN n;
END $$;

CREATE VIEW svj.missing AS
 SELECT DISTINCT ON(p.fingerprint) p.doc,p.rev,p.seq,encode(p.fingerprint,'hex') hash,
 'title: '||coalesce(nullif(d.title,''),'none')||' | text: '||p.body input
 FROM svj.passage p JOIN documents d ON d.id=p.doc
 WHERE NOT EXISTS(SELECT FROM svj.embedding e WHERE e.fingerprint=p.fingerprint AND e.model=svj.model());

CREATE OR REPLACE FUNCTION svj.search(allowed uuid[], q text, v vector(768))
RETURNS TABLE(id uuid, score float8, snippet text, revision integer) LANGUAGE sql STABLE SET jit=off AS $$
 WITH args AS MATERIALIZED (
 SELECT plainto_tsquery('simple',unaccent(q)) term, lower(unaccent(trim(q))) phrase,
        unaccent(trim(q)) ~ '^[A-Za-z]+-[0-9]+$' identifier,
        unaccent(trim(q)) ~ '^[A-Za-z]+( [A-Za-z]+)?$' short_query
 ), visible AS NOT MATERIALIZED (
 SELECT p.*,d.title FROM svj.passage p JOIN documents d ON d.id=p.doc AND d."revisionCount"=p.rev
 WHERE p.doc=ANY(allowed) AND d."deletedAt" IS NULL
 ), best AS (
 SELECT DISTINCT ON(doc) doc,seq,ts_rank_cd(terms,term,32) +
  CASE WHEN identifier AND strpos(E'\n'||lower(unaccent(body)),E'\n'||phrase)>0 THEN 3 ELSE 0 END +
  CASE WHEN strpos(lower(unaccent(title)),phrase)>0 THEN 2
       WHEN strpos(lower(unaccent(body)),phrase)>0 THEN 1 ELSE 0 END +
  CASE WHEN phrase ~ '^[a-z]{5,}[aeiouy]$' AND strpos(lower(unaccent(title)),left(phrase,-1))>0 THEN 1 ELSE 0 END weight
 FROM visible,args WHERE terms @@ term ORDER BY doc,weight DESC,seq
 ), lexical AS (
 SELECT best.doc,best.seq,
  short_query AND (strpos(folded,phrase)>0 OR strpos(lower(unaccent(title)),phrase)>0) literal,
  -- Repeated entries at the start of a line distinguish registers from passing mentions.
  CASE WHEN identifier THEN 2*greatest(0,regexp_count(folded,'(^|\n)(# )?'||phrase||'\M')-1) ELSE 0 END +
  CASE WHEN short_query AND strpos(lower(unaccent(title)),phrase)>0 THEN 4 ELSE 0 END +
  ( (octet_length(folded)-octet_length(replace(folded,phrase,'')))/nullif(octet_length(phrase),0)
    +4*(strpos(lower(unaccent(title)),phrase)>0)::int ) / (0.25+0.75*words/avg_words)
  + CASE WHEN phrase ~ '^[a-z]{5,}[aeiouy]$' AND strpos(lower(unaccent(title)),left(phrase,-1))>0 THEN 2 ELSE 0 END weight
 FROM best CROSS JOIN args JOIN svj.lengths ON best.doc=svj.lengths.doc
 JOIN documents d ON d.id=svj.lengths.doc
 CROSS JOIN (SELECT avg(words) avg_words FROM svj.lengths WHERE doc=ANY(allowed)) stats

 ), semantic AS (
 SELECT DISTINCT ON(doc) doc,seq,1-(value <=> v) weight FROM visible JOIN svj.embedding USING(fingerprint)
 WHERE v IS NOT NULL AND model=svj.model() AND 1-(value <=> v)>=0.28
 AND NOT EXISTS (
   SELECT FROM svj.passage sibling LEFT JOIN svj.embedding cached
    ON cached.fingerprint=sibling.fingerprint AND cached.model=svj.model()
   WHERE sibling.doc=visible.doc AND cached.value IS NULL
 )
 ORDER BY doc,weight DESC,seq
 ), ranks AS (
 SELECT doc,seq,1.0/(60+row_number() OVER(ORDER BY weight DESC,doc)) r, literal FROM lexical
 UNION ALL
 SELECT doc,seq,1.0/(60+row_number() OVER(ORDER BY weight DESC,doc)),false FROM semantic
 WHERE q !~ '[0-9]'
 ), fused AS (
 SELECT doc,(array_agg(seq ORDER BY literal DESC,r DESC,seq))[1] seq,
  -- Preserve the lexical order of short literal matches. Fuse the remaining results.
  coalesce(1+max(r) FILTER (WHERE literal),sum(r))::float8 s FROM ranks GROUP BY doc
 )
 SELECT doc,s,substr(body,greatest(1,strpos(lower(unaccent(body)),phrase)-80),300),rev
 FROM fused JOIN visible USING(doc,seq) CROSS JOIN args ORDER BY s DESC,doc
$$;
COMMIT;
