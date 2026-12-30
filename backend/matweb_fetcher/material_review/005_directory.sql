BEGIN;

CREATE TABLE IF NOT EXISTS matreview.extracted_grade (
    page_id integer PRIMARY KEY REFERENCES public.source_page(id),
    block_id integer NOT NULL REFERENCES public.source_block(id),
    value text NOT NULL CHECK (btrim(value) <> ''),
    rule text NOT NULL
);
CREATE INDEX IF NOT EXISTS extracted_grade_lookup ON matreview.extracted_grade(lower(value));

CREATE OR REPLACE FUNCTION matreview.read_extracted_grade(p_page integer) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$ SELECT to_jsonb(g) FROM matreview.extracted_grade g WHERE g.page_id=p_page $$;
REVOKE ALL ON FUNCTION matreview.read_extracted_grade(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION matreview.read_extracted_grade(integer) TO matreview_reader;

-- Directory labels are read from the same source blocks as the published baseline.
-- Keep immutable source data intact and retain the block that supplied each value.
CREATE OR REPLACE VIEW matreview.directory_identifier_values AS
SELECT i.material_id, i.block_id, i.kind, i.raw_value,
       CASE i.kind WHEN 'UNS' THEN 1 WHEN 'CAS' THEN 2 WHEN 'article_number' THEN 3
                   WHEN 'InChIKey' THEN 60 ELSE 61 END AS priority
FROM public.material_identifier i
WHERE i.kind IN ('UNS','CAS','article_number','InChIKey','IUPAC')
  AND (i.kind <> 'CAS' OR i.raw_value ~ '^[0-9]{2,7}-[0-9]{2}-[0-9]([^0-9]|$)')
  AND length(btrim(i.raw_value))>0
UNION ALL
SELECT p.material_id, o.block_id, d.source_name, o.metric_raw, f.priority
FROM (VALUES ('ASTM B774(a) Alloy Designation',10),('ISO designation',11),
             ('DIN designation',12),('Resin Designation',13),('Compound Number',14),
             ('Part Marking Code',18),('Part Marking Code [ISO 11469]',18),
             ('Part Marking Code, ISO 11469',18),('EC Number',20),('MDL Number',21),('CAS registry number (CARN)',19),
             ('Chemical Formula',30),('Molecular Formula',31),('Molecular formula',31)) f(name,priority)
JOIN public.property_definition d ON d.section_name='Descriptive Properties' AND d.source_name=f.name
JOIN public.observation o ON o.property_id=d.id
JOIN public.source_block b ON b.id=o.block_id
JOIN public.source_page p ON p.id=b.page_id
WHERE nullif(btrim(o.metric_raw),'') IS NOT NULL
  AND (d.source_name <> 'CAS registry number (CARN)' OR o.metric_raw ~ '^[0-9]{2,7}-[0-9]{2}-[0-9]$')
  AND lower(btrim(o.metric_raw)) NOT IN ('-','?','n/a','n.a.','na','unknown','unspecified','proprietary');


REVOKE ALL ON matreview.directory_identifier_values FROM PUBLIC;

-- A directory level narrows the set by one source category. Categories may overlap.
-- A material appears only once in the results and once per category counter.
CREATE OR REPLACE FUNCTION matreview.browse_directory(
    keyword text, categories text[], unclassified boolean, page_size integer,
    start_at bigint, clamp_page boolean
) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog SET jit = off
AS $$
WITH
args AS (
    SELECT lower(btrim(keyword)) AS term, least(greatest(page_size,1),100) AS size,
        ARRAY['Polymer','Metal','Ceramic','Other Engineering Material','Fluid','Carbon',
              'Wood and Natural Products','Color','Pure Element','Gas','Solid'] AS roots
),
alias_matches AS (
    SELECT i.material_id FROM public.material_identifier i, args
    WHERE args.term <> '' AND lower(i.raw_value) = args.term
    UNION ALL
    SELECT v.material_id FROM matreview.directory_identifier_values v, args
    WHERE args.term <> '' AND v.priority BETWEEN 10 AND 31 AND lower(v.raw_value)=args.term
    UNION ALL
    SELECT cp.material_id FROM matreview.extracted_grade g JOIN matreview.current_page cp ON cp.id=g.page_id, args
    WHERE args.term <> '' AND lower(g.value)=args.term
    UNION ALL
    SELECT p.material_id FROM public.source_page p, args
    WHERE args.term <> '' AND (p.sample_no=btrim(keyword) OR p.source_guid=args.term)
),
-- Only materials with multiple archived sources need the source-selection check.
versioned AS MATERIALIZED (
    SELECT material_id FROM public.source_page GROUP BY material_id HAVING count(*)>1
),
current_blocks AS MATERIALIZED (
    SELECT b.id FROM versioned v JOIN matreview.current_page p USING (material_id)
    JOIN public.source_block b ON b.page_id=p.id
),
category_sets AS (
    SELECT material_id, array_agg(raw_value ORDER BY id) AS labels
    FROM public.material_tag WHERE kind='category'
      AND (material_id NOT IN (SELECT material_id FROM versioned)
           OR block_id IN (SELECT id FROM current_blocks))
    GROUP BY material_id
),
matches AS MATERIALIZED (
    SELECT m.id, m.full_name, m.grade, m.brand, c.labels
    FROM public.material m CROSS JOIN args
    LEFT JOIN category_sets c ON c.material_id=m.id
    WHERE (args.term='' OR strpos(lower(m.full_name),args.term)>0
           OR lower(m.grade)=args.term OR m.id IN (SELECT material_id FROM alias_matches))
      AND (NOT unclassified OR c.labels IS NULL)
      AND (cardinality(categories)=0 OR (
          (categories[1]=c.labels[1] OR categories[1]=ANY(args.roots))
          AND NOT categories[2:cardinality(categories)] && args.roots
          AND c.labels[array_position(c.labels,categories[1]):
                       array_position(c.labels,categories[1])+cardinality(categories)-1] = categories))
),
stats AS (
    SELECT count(*) AS total, count(*) FILTER (WHERE labels IS NULL) AS untagged FROM matches
),
bounds AS (
    SELECT size, total, untagged,
        CASE WHEN clamp_page THEN least(greatest(start_at,0),greatest(total-1,0)/size*size)
             ELSE greatest(start_at,0) END AS pos
    FROM args, stats
),
page AS MATERIALIZED (
    SELECT id, full_name, grade, brand FROM matches ORDER BY full_name,id
    LIMIT (SELECT size FROM bounds) OFFSET (SELECT pos FROM bounds)
),
-- The first label is the entry category in the archive. Some materials also
-- carry other entry categories. Preserve those parallel ways into the directory.
label_sets AS (
    SELECT labels,count(*) AS n FROM matches WHERE labels IS NOT NULL GROUP BY labels
),
facets AS (
    SELECT label,sum(n) AS n FROM label_sets CROSS JOIN args
    CROSS JOIN LATERAL (
        SELECT DISTINCT value AS label FROM unnest(labels) WITH ORDINALITY AS tag(value,position)
        WHERE (cardinality(categories)=0 AND (position=1 OR value=ANY(roots)))
           OR (cardinality(categories)>0 AND NOT value=ANY(roots)
               AND position=array_position(labels,categories[1])+cardinality(categories))
    ) choices GROUP BY label
),
identifiers AS (
    SELECT DISTINCT ON (i.material_id) i.material_id, i.kind, i.raw_value, i.block_id
    FROM matreview.directory_identifier_values i JOIN page p ON p.id=i.material_id
    WHERE p.grade IS NULL
      AND (p.id NOT IN (SELECT material_id FROM versioned) OR i.block_id IN (SELECT id FROM current_blocks))
    ORDER BY i.material_id, i.priority, i.block_id, i.raw_value
),
items AS (
    SELECT p.id,p.full_name,p.brand,coalesce(p.grade,g.value) AS grade,
           g.rule AS grade_rule,g.block_id AS grade_block_id,
           coalesce(s.sample_no, hint.sample_no) AS sample_no,
           i.kind AS identifier_kind, i.raw_value AS identifier, i.block_id AS identifier_block_id
    FROM page p LEFT JOIN matreview.current_page s ON s.material_id=p.id
    LEFT JOIN matreview.extracted_grade g ON g.page_id=s.id AND p.grade IS NULL
    LEFT JOIN LATERAL (
        SELECT sp.sample_no FROM public.source_page sp WHERE sp.material_id=p.id ORDER BY sp.id LIMIT 1
    ) hint ON s.id IS NULL
    LEFT JOIN identifiers i ON i.material_id=p.id
)
SELECT jsonb_build_object(
    'total',total,'uncategorized_count',untagged,'offset',pos,
    'facets',coalesce((SELECT jsonb_agg(jsonb_build_object('label',label,'count',n) ORDER BY n DESC,label) FROM facets),'[]'::jsonb),
    'items',coalesce((SELECT jsonb_agg(to_jsonb(items) ORDER BY full_name,id) FROM items),'[]'::jsonb)
) FROM bounds
$$;

REVOKE ALL ON FUNCTION matreview.browse_directory(text,text[],boolean,integer,bigint,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION matreview.browse_directory(text,text[],boolean,integer,bigint,boolean) TO matreview_reader;
COMMIT;
