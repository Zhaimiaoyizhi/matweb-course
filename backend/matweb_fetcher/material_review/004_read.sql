BEGIN;

CREATE FUNCTION matreview.normalize_name(p_term text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$ SELECT lower(regexp_replace(btrim(p_term), '[[:space:]]+', ' ', 'g')) $$;

CREATE FUNCTION matreview.read_catalog(p_catalog integer DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT to_jsonb(c) FROM matreview.catalog c
    WHERE (p_catalog IS NULL AND c.state = 'active') OR (c.id = p_catalog AND c.state <> 'draft')
$$;

CREATE FUNCTION matreview.catalog_admin() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object(
        'active', matreview.read_catalog(),
        'draft', (SELECT to_jsonb(c) FROM matreview.catalog c WHERE c.state = 'draft'),
        'rules', coalesce((SELECT jsonb_agg(to_jsonb(u) - 'catalog_id' ORDER BY u.dimension, u.from_unit)
            FROM matreview.unit_rule u JOIN matreview.catalog c ON c.id = u.catalog_id AND c.state IN ('active','draft')
            WHERE c.id = (SELECT id FROM matreview.catalog ORDER BY (state = 'draft') DESC, (state = 'active') DESC LIMIT 1)),
            '[]'::jsonb)
    )
$$;

CREATE FUNCTION matreview.find_terms(p_term text, p_catalog integer DEFAULT NULL)
RETURNS TABLE(property_id integer, section_name text, source_name text, name_zh text, aliases text[], dimension text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT d.id, d.section_name, d.source_name, coalesce(t.name_zh, d.name_zh, d.source_name),
           coalesce(t.aliases, '{}'), t.dimension
    FROM public.property_definition d
    JOIN matreview.catalog c ON (p_catalog IS NULL AND c.state = 'active')
       OR (c.id = p_catalog AND c.state <> 'draft')
    LEFT JOIN matreview.term t ON t.property_id = d.id AND t.catalog_id = c.id
    WHERE p_term IS NULL OR EXISTS (
        SELECT FROM unnest(ARRAY[d.source_name, coalesce(t.name_zh, d.name_zh)] || coalesce(t.aliases, '{}')) names
        WHERE matreview.normalize_name(names) = matreview.normalize_name(p_term)
    )
    ORDER BY d.section_name, d.source_name, d.id
$$;

CREATE FUNCTION matreview.find_materials(p_name text DEFAULT '', p_limit integer DEFAULT 50, p_offset integer DEFAULT 0)
RETURNS TABLE(id integer, full_name text, brand text, grade text, sample_no text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT m.id, m.full_name, m.brand, m.grade, coalesce(p.sample_no, source_hint.sample_no)
    FROM public.material m
    LEFT JOIN matreview.current_page p ON p.material_id = m.id
    LEFT JOIN LATERAL (
        SELECT sp.sample_no FROM public.source_page sp WHERE sp.material_id = m.id ORDER BY sp.id LIMIT 1
    ) source_hint ON p.id IS NULL
    WHERE btrim(p_name) = '' OR strpos(lower(m.full_name), lower(btrim(p_name))) > 0
       OR lower(m.grade) = lower(btrim(p_name))
       OR EXISTS (SELECT FROM public.source_page sp
                  WHERE sp.material_id = m.id AND (sp.sample_no = btrim(p_name) OR sp.source_guid = lower(btrim(p_name))))
       OR EXISTS (SELECT FROM public.material_identifier i
                  WHERE i.material_id = m.id AND lower(i.raw_value) = lower(btrim(p_name)))
    ORDER BY m.full_name, m.id
    LIMIT least(greatest(p_limit, 1), 101) OFFSET greatest(p_offset, 0)
$$;

CREATE FUNCTION matreview.read_source(p_page integer) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$ SELECT to_jsonb(p) FROM public.source_page p WHERE p.id = p_page $$;

CREATE FUNCTION matreview.read_material(p_material integer) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT to_jsonb(m) || jsonb_build_object(
        'page', to_jsonb(p),
        'pages', coalesce((SELECT jsonb_agg(to_jsonb(sp) ORDER BY sp.id)
            FROM public.source_page sp WHERE sp.material_id = m.id), '[]'::jsonb),
        'description', coalesce((SELECT jsonb_agg(to_jsonb(b) ORDER BY b.row_no, b.id)
            FROM public.source_block b WHERE b.page_id = p.id AND NOT EXISTS (
                SELECT FROM public.observation o WHERE o.block_id = b.id
            )), '[]'::jsonb),
        'pending', coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.revised_observation_id)
            FROM matreview.source_review r WHERE r.switch_id = (
                SELECT max(s.id) FROM matreview.page_switch s WHERE s.material_id = m.id
            )), '[]'::jsonb)
    )
    FROM public.material m LEFT JOIN matreview.current_page p ON p.material_id = m.id
    WHERE m.id = p_material
$$;

CREATE FUNCTION matreview.read_observation(p_id integer, p_version integer DEFAULT NULL, p_catalog integer DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object(
        'id', o.id, 'version', coalesce(r.version, 0), 'catalog', c.id,
        'material', to_jsonb(m), 'source', to_jsonb(p),
        'block', to_jsonb(b), 'property', jsonb_build_object(
            'id', d.id, 'section', d.section_name, 'source_name', d.source_name,
            'name_zh', coalesce(t.name_zh, d.name_zh, d.source_name), 'aliases', coalesce(t.aliases, '{}'),
            'dimension', t.dimension
        ),
        'source_display', jsonb_build_object(
            'label', o.original_label, 'metric', o.metric_raw, 'english', o.english_raw, 'comment', o.comment_raw,
            'raw_unit', o.raw_unit, 'english_condition', o.english_condition
        ),
        'original', matreview.original_value(o.id),
        'adopted', effective.adopted,
        'projection', matreview.project_value(c.id, t.dimension, effective.adopted),
        'revision', to_jsonb(r) - 'adopted'
    )
    FROM public.observation o
    JOIN public.property_definition d ON d.id = o.property_id
    JOIN public.source_block b ON b.id = o.block_id
    JOIN public.source_page p ON p.id = b.page_id
    JOIN public.material m ON m.id = p.material_id
    JOIN matreview.catalog c ON (p_catalog IS NULL AND c.state = 'active')
       OR (c.id = p_catalog AND c.state <> 'draft')
    LEFT JOIN matreview.term t ON t.property_id = d.id AND t.catalog_id = c.id
    LEFT JOIN LATERAL (
        SELECT rv.* FROM matreview.revision rv
        WHERE rv.observation_id = o.id AND (p_version IS NULL OR rv.version = p_version)
        ORDER BY rv.version DESC LIMIT 1
    ) r ON true
    CROSS JOIN LATERAL (SELECT coalesce(r.adopted, matreview.original_value(o.id)) AS adopted) effective
    WHERE o.id = p_id AND (p_version IS NULL OR p_version = 0 OR r.version IS NOT NULL)
$$;

CREATE FUNCTION matreview.read_history(p_id integer) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY version DESC), '[]'::jsonb)
    FROM matreview.revision r WHERE observation_id = p_id
$$;

CREATE FUNCTION matreview.match_thickness(p_adopted jsonb, p_mm numeric)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
    SELECT EXISTS (
        SELECT FROM jsonb_array_elements(p_adopted->'conditions') cond
        WHERE cond->>'kind' = 'thickness' AND cond->>'unit' = 'mm'
          AND CASE cond->>'comparison'
              WHEN 'eq' THEN p_mm = (cond->>'value')::numeric
              WHEN 'ge' THEN p_mm >= (cond->>'lower')::numeric
              WHEN 'gt' THEN p_mm > (cond->>'lower')::numeric
              WHEN 'le' THEN p_mm <= (cond->>'upper')::numeric
              WHEN 'lt' THEN p_mm < (cond->>'upper')::numeric
              WHEN 'range' THEN p_mm BETWEEN (cond->>'lower')::numeric AND (cond->>'upper')::numeric
              ELSE false END
    )
$$;

CREATE FUNCTION matreview.query_rows(
    p_material integer, p_property integer, p_thickness numeric, p_typical boolean,
    p_catalog integer, p_limit integer, p_offset integer
) RETURNS TABLE(evidence jsonb, thickness_match boolean, source_review_pending boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT matreview.read_observation(h.id, h.version, p_catalog), fit.matches,
           EXISTS (SELECT FROM matreview.source_review r
                   WHERE r.switch_id = (SELECT max(s.id) FROM matreview.page_switch s WHERE s.material_id = h.material_id)
                     AND (h.id = ANY(r.candidate_ids) OR cardinality(r.candidate_ids) = 0))
    FROM matreview.head_value h
    JOIN public.observation o ON o.id = h.id
    JOIN public.source_block b ON b.id = o.block_id
    CROSS JOIN LATERAL (SELECT matreview.match_thickness(h.adopted, p_thickness) AS matches) fit
    WHERE (p_material IS NULL OR h.material_id = p_material)
      AND (p_property IS NULL OR h.property_id = p_property)
      AND (p_thickness IS NULL OR fit.matches OR (
        p_typical AND lower(h.adopted->>'qualifier') = 'typical'
          AND NOT EXISTS (
            SELECT FROM jsonb_array_elements(h.adopted->'conditions') cond WHERE cond->>'kind' = 'thickness'
          )
      ))
    ORDER BY h.material_id, b.row_no, h.id
    LIMIT least(greatest(p_limit, 1), 501) OFFSET greatest(p_offset, 0)
$$;

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA matreview FROM PUBLIC;
GRANT EXECUTE ON FUNCTION matreview.read_catalog(integer), matreview.find_terms(text,integer),
    matreview.find_materials(text,integer,integer), matreview.read_source(integer),
    matreview.read_material(integer), matreview.read_observation(integer,integer,integer),
    matreview.read_history(integer), matreview.query_rows(integer,integer,numeric,boolean,integer,integer,integer)
TO matreview_reader, matreview_editor, matreview_catalog_admin;
GRANT EXECUTE ON FUNCTION matreview.catalog_admin(), matreview.draft_catalog(text),
    matreview.set_term(integer,integer,text,text[],text,text),
    matreview.set_unit_rule(integer,text,text,text,numeric,numeric,text),
    matreview.check_catalog(integer), matreview.activate_catalog(integer,text) TO matreview_catalog_admin;

COMMIT;
