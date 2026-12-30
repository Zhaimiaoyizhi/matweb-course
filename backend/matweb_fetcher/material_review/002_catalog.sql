BEGIN;

CREATE TABLE matreview.catalog (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    based_on integer REFERENCES matreview.catalog(id),
    state text NOT NULL DEFAULT 'draft' CHECK (state IN ('draft','active','archived')),
    created_by text NOT NULL DEFAULT session_user,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    reason text NOT NULL CHECK (btrim(reason) <> ''),
    checked jsonb,
    activated_by text,
    activated_at timestamptz,
    review_note text
);
CREATE UNIQUE INDEX ON matreview.catalog(state) WHERE state IN ('active','draft');

CREATE TABLE matreview.term (
    catalog_id integer REFERENCES matreview.catalog(id),
    property_id integer REFERENCES public.property_definition(id),
    name_zh text NOT NULL CHECK (btrim(name_zh) <> ''),
    aliases text[] NOT NULL,
    dimension text,
    PRIMARY KEY (catalog_id, property_id)
);

CREATE TABLE matreview.unit_rule (
    catalog_id integer REFERENCES matreview.catalog(id),
    dimension text,
    from_unit text,
    canonical_unit text NOT NULL CHECK (btrim(canonical_unit) <> ''),
    factor numeric NOT NULL CHECK (factor > 0 AND factor < 'Infinity'::numeric),
    offset_value numeric NOT NULL CHECK (offset_value > '-Infinity'::numeric AND offset_value < 'Infinity'::numeric),
    PRIMARY KEY (catalog_id, dimension, from_unit)
);

CREATE TABLE matreview.catalog_event (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    catalog_id integer NOT NULL REFERENCES matreview.catalog(id),
    action text NOT NULL,
    actor text NOT NULL DEFAULT session_user,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    reason text NOT NULL CHECK (btrim(reason) <> ''),
    before_data jsonb,
    after_data jsonb
);

CREATE VIEW matreview.head_value AS
SELECT o.id, o.property_id, b.page_id, p.material_id, coalesce(r.version, 0) AS version,
       coalesce(r.adopted, matreview.original_value(o.id)) AS adopted
FROM public.observation o
JOIN public.source_block b ON b.id = o.block_id
JOIN matreview.current_page p ON p.id = b.page_id
LEFT JOIN LATERAL (
    SELECT revision.version, revision.adopted FROM matreview.revision
    WHERE observation_id = o.id ORDER BY version DESC LIMIT 1
) r ON true;

CREATE FUNCTION matreview.project_value(p_catalog integer, p_dim text, p_adopted jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT CASE
        WHEN p_adopted->>'kind' NOT IN ('eq','lt','le','gt','ge','range') THEN
            jsonb_build_object('status', 'non_numeric')
        WHEN u.dimension IS NULL THEN
            jsonb_build_object('status', 'unmapped_unit', 'unit', p_adopted->>'unit')
        ELSE
            jsonb_build_object('status', 'converted', 'dimension', u.dimension, 'unit', u.canonical_unit,
                'kind', p_adopted->>'kind', 'factor', u.factor, 'offset', u.offset_value,
                'value', (p_adopted->>'value')::numeric * u.factor + u.offset_value,
                'lower', (p_adopted->>'lower')::numeric * u.factor + u.offset_value,
                'upper', (p_adopted->>'upper')::numeric * u.factor + u.offset_value)
        END
    FROM (SELECT 1) input
    LEFT JOIN matreview.unit_rule u ON u.catalog_id = p_catalog AND u.dimension = p_dim
        AND u.from_unit = coalesce(p_adopted->>'unit', '')
$$;

CREATE FUNCTION matreview.draft_catalog(p_reason text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    v_active integer;
    v_draft integer;
BEGIN
    PERFORM pg_advisory_xact_lock(16991, 1);
    SELECT id INTO STRICT v_active FROM matreview.catalog WHERE state = 'active';
    INSERT INTO matreview.catalog(based_on, reason) VALUES (v_active, btrim(p_reason)) RETURNING id INTO v_draft;
    INSERT INTO matreview.term SELECT v_draft, property_id, name_zh, aliases, dimension
    FROM matreview.term WHERE catalog_id = v_active;
    INSERT INTO matreview.unit_rule
    SELECT v_draft, dimension, from_unit, canonical_unit, factor, offset_value
    FROM matreview.unit_rule WHERE catalog_id = v_active;
    RETURN v_draft;
END
$$;

CREATE FUNCTION matreview.require_draft(p_catalog integer) RETURNS void
LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(16991, 1);
    IF NOT EXISTS (SELECT FROM matreview.catalog WHERE id = p_catalog AND state = 'draft') THEN
        RAISE EXCEPTION '请选择当前字典草稿' USING ERRCODE = '22023';
    END IF;
END
$$;

CREATE FUNCTION matreview.set_term(
    p_catalog integer, p_property integer, p_name_zh text, p_aliases text[], p_dimension text, p_reason text
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    v_before jsonb;
    v_after jsonb;
BEGIN
    PERFORM matreview.require_draft(p_catalog);
    SELECT to_jsonb(t) INTO v_before FROM matreview.term t
    WHERE t.catalog_id = p_catalog AND t.property_id = p_property;
    INSERT INTO matreview.term AS t VALUES (
        p_catalog, p_property, btrim(p_name_zh),
        ARRAY(SELECT DISTINCT btrim(a) FROM unnest(p_aliases) a WHERE btrim(a) <> '' ORDER BY 1),
        nullif(btrim(p_dimension), '')
    ) ON CONFLICT (catalog_id, property_id) DO UPDATE
    SET name_zh = excluded.name_zh, aliases = excluded.aliases, dimension = excluded.dimension
    RETURNING to_jsonb(t) INTO v_after;
    UPDATE matreview.catalog SET checked = NULL WHERE id = p_catalog;
    INSERT INTO matreview.catalog_event(catalog_id, action, reason, before_data, after_data)
    VALUES (p_catalog, 'term', p_reason, v_before, v_after);
END
$$;

CREATE FUNCTION matreview.set_unit_rule(
    p_catalog integer, p_dimension text, p_from text, p_to text, p_factor numeric, p_offset numeric, p_reason text
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    v_before jsonb;
    v_after jsonb;
BEGIN
    PERFORM matreview.require_draft(p_catalog);
    IF nullif(btrim(p_dimension), '') IS NULL OR p_from IS NULL THEN
        RAISE EXCEPTION '请填写物理量和原单位' USING ERRCODE = '22023';
    END IF;
    SELECT to_jsonb(u) INTO v_before FROM matreview.unit_rule u
    WHERE u.catalog_id = p_catalog AND u.dimension = btrim(p_dimension) AND u.from_unit = btrim(p_from);
    IF p_to IS NULL THEN
        DELETE FROM matreview.unit_rule u
        WHERE u.catalog_id = p_catalog AND u.dimension = btrim(p_dimension) AND u.from_unit = btrim(p_from);
    ELSE
        INSERT INTO matreview.unit_rule AS u VALUES (
            p_catalog, btrim(p_dimension), btrim(p_from), btrim(p_to), p_factor, p_offset
        ) ON CONFLICT (catalog_id, dimension, from_unit) DO UPDATE
        SET canonical_unit = excluded.canonical_unit, factor = excluded.factor, offset_value = excluded.offset_value
        RETURNING to_jsonb(u) INTO v_after;
    END IF;
    UPDATE matreview.catalog SET checked = NULL WHERE id = p_catalog;
    INSERT INTO matreview.catalog_event(catalog_id, action, reason, before_data, after_data)
    VALUES (p_catalog, 'unit', p_reason, v_before, v_after);
END
$$;

CREATE FUNCTION matreview.catalog_report(p_catalog integer) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    WITH pages AS MATERIALIZED (
        SELECT id FROM matreview.current_page
    ), revisions AS MATERIALIZED (
        SELECT DISTINCT ON (observation_id) observation_id, adopted
        FROM matreview.revision ORDER BY observation_id, version DESC
    ), projections AS MATERIALIZED (
        SELECT o.id, o.property_id, effective.unit,
               CASE WHEN NOT effective.numeric_value THEN 'non_numeric'
                    WHEN new_rule.dimension IS NULL THEN 'unmapped_unit' ELSE 'converted' END AS status,
               effective.numeric_value AND ROW(new_rule.dimension, new_rule.canonical_unit, new_rule.factor, new_rule.offset_value)
                  IS DISTINCT FROM ROW(old_rule.dimension, old_rule.canonical_unit, old_rule.factor, old_rule.offset_value) AS changed,
               effective.numeric_value AND old_rule.dimension IS NOT NULL AND new_rule.dimension IS NULL AS lost,
               new_rule.dimension, new_rule.canonical_unit,
               least(effective.value, effective.lower, effective.upper) * new_rule.factor + new_rule.offset_value AS lowest,
               greatest(effective.value, effective.lower, effective.upper) * new_rule.factor + new_rule.offset_value AS highest
        FROM public.observation o
        JOIN public.source_block b ON b.id = o.block_id
        JOIN pages p ON p.id = b.page_id
        JOIN matreview.catalog c ON c.id = p_catalog
        LEFT JOIN revisions r ON r.observation_id = o.id
        CROSS JOIN LATERAL (SELECT
            (CASE WHEN r.observation_id IS NULL THEN o.value_kind ELSE r.adopted->>'kind' END)
                IN ('eq','lt','le','gt','ge','range') AS numeric_value,
            CASE WHEN r.observation_id IS NULL THEN o.unit ELSE r.adopted->>'unit' END AS unit,
            CASE WHEN r.observation_id IS NULL THEN o.value_num ELSE (r.adopted->>'value')::numeric END AS value,
            CASE WHEN r.observation_id IS NULL THEN o.lower_num ELSE (r.adopted->>'lower')::numeric END AS lower,
            CASE WHEN r.observation_id IS NULL THEN o.upper_num ELSE (r.adopted->>'upper')::numeric END AS upper
        ) effective
        LEFT JOIN matreview.term new_term ON new_term.catalog_id = c.id AND new_term.property_id = o.property_id
        LEFT JOIN matreview.term old_term ON old_term.catalog_id = c.based_on AND old_term.property_id = o.property_id
        LEFT JOIN matreview.unit_rule new_rule ON new_rule.catalog_id = c.id AND new_rule.dimension = new_term.dimension
            AND new_rule.from_unit = coalesce(effective.unit, '')
        LEFT JOIN matreview.unit_rule old_rule ON old_rule.catalog_id = c.based_on AND old_rule.dimension = old_term.dimension
            AND old_rule.from_unit = coalesce(effective.unit, '')
    ), coverage AS (
        SELECT status, count(*) AS row_count FROM projections GROUP BY 1
    ), normalized_ranges AS (
        SELECT dimension, canonical_unit, count(*) AS row_count, min(lowest) AS minimum, max(highest) AS maximum
        FROM projections WHERE status = 'converted' GROUP BY 1, 2 ORDER BY 1, 2
    ), unit_gaps AS (
        SELECT d.section_name, d.source_name, p.unit, count(*) AS row_count
        FROM projections p JOIN public.property_definition d ON d.id = p.property_id
        WHERE p.status = 'unmapped_unit' GROUP BY 1, 2, 3 ORDER BY 1, 2, 3 LIMIT 50
    ), changed_ids AS (
        SELECT id, property_id FROM projections WHERE changed ORDER BY id LIMIT 20
    ), examples AS (
        SELECT changed_ids.id, d.source_name,
            matreview.project_value(c.based_on, old_term.dimension, h.adopted) AS before_value,
            matreview.project_value(c.id, new_term.dimension, h.adopted) AS after_value
        FROM changed_ids
        JOIN public.property_definition d ON d.id = changed_ids.property_id
        JOIN matreview.head_value h ON h.id = changed_ids.id
        JOIN matreview.catalog c ON c.id = p_catalog
        LEFT JOIN matreview.term new_term ON new_term.catalog_id = c.id AND new_term.property_id = d.id
        LEFT JOIN matreview.term old_term ON old_term.catalog_id = c.based_on AND old_term.property_id = d.id
        ORDER BY changed_ids.id
    )
    SELECT jsonb_build_object(
        'rows', (SELECT count(*) FROM projections),
        'changed', (SELECT count(*) FROM projections WHERE changed),
        'lost_mapping', (SELECT count(*) FROM projections WHERE lost),
        'coverage', coalesce((SELECT jsonb_object_agg(status, row_count) FROM coverage), '{}'::jsonb),
        'normalized_ranges', coalesce((SELECT jsonb_agg(to_jsonb(normalized_ranges)) FROM normalized_ranges), '[]'::jsonb),
        'unit_gaps', coalesce((SELECT jsonb_agg(to_jsonb(unit_gaps)) FROM unit_gaps), '[]'::jsonb),
        'examples', coalesce((SELECT jsonb_agg(to_jsonb(examples)) FROM examples), '[]'::jsonb),
        'source_pages', (SELECT count(*) FROM public.source_page),
        'source_rows', (SELECT count(*) FROM public.observation),
        'source_switches', (SELECT count(*) FROM matreview.page_switch),
        'revisions', (SELECT count(*) FROM matreview.revision)
    )
$$;

CREATE FUNCTION matreview.check_catalog(p_catalog integer) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    v_report jsonb;
BEGIN
    PERFORM matreview.require_draft(p_catalog);
    IF EXISTS (
        SELECT FROM matreview.unit_rule WHERE catalog_id = p_catalog
        GROUP BY dimension HAVING count(DISTINCT canonical_unit) > 1
    ) OR EXISTS (
        SELECT FROM matreview.unit_rule u WHERE u.catalog_id = p_catalog AND NOT EXISTS (
            SELECT FROM matreview.unit_rule identity_rule
            WHERE identity_rule.catalog_id = u.catalog_id AND identity_rule.dimension = u.dimension
              AND identity_rule.from_unit = u.canonical_unit AND identity_rule.canonical_unit = u.canonical_unit
              AND identity_rule.factor = 1 AND identity_rule.offset_value = 0
        )
    ) THEN
        RAISE EXCEPTION '每种物理量须使用同一目标单位，并登记目标单位的恒等规则' USING ERRCODE = '22023';
    END IF;
    v_report := matreview.catalog_report(p_catalog);
    UPDATE matreview.catalog SET checked = v_report WHERE id = p_catalog;
    INSERT INTO matreview.catalog_event(catalog_id, action, reason, after_data)
    VALUES (p_catalog, 'check', '全库重新换算', v_report);
    RETURN v_report;
END
$$;

CREATE FUNCTION matreview.activate_catalog(p_catalog integer, p_review_note text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    v_check jsonb;
BEGIN
    PERFORM matreview.require_draft(p_catalog);
    LOCK TABLE public.source_page, public.observation, public.observation_condition IN SHARE MODE;
    SELECT checked INTO v_check FROM matreview.catalog WHERE id = p_catalog;
    IF v_check IS NULL OR v_check IS DISTINCT FROM matreview.catalog_report(p_catalog) THEN
        RAISE EXCEPTION '数据或草稿已经变化，请重新换算并核对' USING ERRCODE = '40001';
    END IF;
    UPDATE matreview.catalog SET state = 'archived' WHERE state = 'active';
    UPDATE matreview.catalog
    SET state = 'active', activated_by = session_user, activated_at = clock_timestamp(), review_note = btrim(p_review_note)
    WHERE id = p_catalog AND nullif(btrim(p_review_note), '') IS NOT NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION '启用前请填写人工核对结果' USING ERRCODE = '22023';
    END IF;
    INSERT INTO matreview.catalog_event(catalog_id, action, reason, after_data)
    VALUES (p_catalog, 'activate', p_review_note, v_check);
    RETURN p_catalog;
END
$$;

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA matreview FROM PUBLIC;

COMMIT;
