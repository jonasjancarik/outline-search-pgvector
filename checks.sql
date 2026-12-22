BEGIN;
DO $$
DECLARE a uuid; b uuid; v vector := array_fill(1::real,ARRAY[768])::vector; n int;
BEGIN
 SELECT min(doc::text)::uuid,max(doc::text)::uuid INTO a,b FROM svj.passage;
 ASSERT a<>b;
 INSERT INTO svj.embedding SELECT DISTINCT fingerprint,svj.model(),v FROM svj.passage WHERE doc IN(a,b) ON CONFLICT DO NOTHING;
 ASSERT (SELECT count(*) FROM svj.search(ARRAY[a,b],'absentterm',v))=2;
 ASSERT (SELECT count(*) FROM svj.search(ARRAY[a],'absentterm',v))=1;
 ASSERT NOT EXISTS(SELECT FROM svj.search('{}','absentterm',v));
 ASSERT NOT EXISTS(SELECT FROM svj.search(ARRAY[a],'SVJ-999999',v));
 UPDATE documents SET "revisionCount"="revisionCount"+1,title='novarevize' WHERE id=a;
 ASSERT NOT EXISTS(SELECT FROM svj.search(ARRAY[a],'absentterm',v));
 n:=svj.refresh(a);
 ASSERT n>0 AND svj.refresh(a)=0;
 ASSERT EXISTS(SELECT FROM svj.search(ARRAY[a],'novarevize',NULL));
 UPDATE documents SET "deletedAt"=now() WHERE id=a;
 ASSERT svj.refresh(a)=0;
 ASSERT NOT EXISTS(SELECT FROM svj.search(ARRAY[a],'novarevize',v));
END $$;
ROLLBACK;
