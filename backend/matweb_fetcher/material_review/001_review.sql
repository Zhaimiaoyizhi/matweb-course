BEGIN;

-- Run once as the owner of the eight imported tables (also owns this schema).
CREATE SCHEMA matreview;
REVOKE ALL ON SCHEMA matreview FROM PUBLIC;
DO $roles$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'matreview_reader') THEN
        CREATE ROLE matreview_reader NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'matreview_editor') THEN
        CREATE ROLE matreview_editor NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'matreview_catalog_admin') THEN
        CREATE ROLE matreview_catalog_admin NOLOGIN;
    END IF;
END
$roles$;
GRANT USAGE ON SCHEMA matreview TO matreview_reader, matreview_editor, matreview_catalog_admin;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON
    public.material, public.source_page, public.source_block, public.material_identifier,
    public.material_tag, public.property_definition, public.observation,
    public.observation_condition FROM PUBLIC, matreview_reader, matreview_editor, matreview_catalog_admin;

CREATE TABLE matreview.revision (
    observation_id integer NOT NULL REFERENCES public.observation(id),
    version integer NOT NULL CHECK (version > 0),
    previous_version integer NOT NULL CHECK (previous_version = version - 1),
    restored_version integer CHECK (restored_version >= 0 AND restored_version < previous_version),
    actor text NOT NULL DEFAULT session_user,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    reason text NOT NULL CHECK (btrim(reason) <> ''),
    adopted jsonb NOT NULL,
    PRIMARY KEY (observation_id, version)
);

CREATE TABLE matreview.page_switch (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    material_id integer NOT NULL REFERENCES public.material(id),
    previous_page_id integer NOT NULL REFERENCES public.source_page(id),
    page_id integer NOT NULL REFERENCES public.source_page(id),
    actor text NOT NULL DEFAULT session_user,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    reason text NOT NULL CHECK (btrim(reason) <> '')
);
CREATE INDEX ON matreview.page_switch(material_id, id DESC);

CREATE TABLE matreview.source_review (
    switch_id bigint REFERENCES matreview.page_switch(id),
    revised_observation_id integer REFERENCES public.observation(id),
    revised_version integer NOT NULL,
    candidate_ids integer[] NOT NULL,
    PRIMARY KEY (switch_id, revised_observation_id),
    FOREIGN KEY (revised_observation_id, revised_version)
        REFERENCES matreview.revision(observation_id, version)
);

CREATE TABLE matreview.initial_page (
    material_id integer PRIMARY KEY REFERENCES public.material(id),
    page_id integer NOT NULL REFERENCES public.source_page(id)
);
INSERT INTO matreview.initial_page SELECT material_id, min(id) FROM public.source_page
GROUP BY material_id HAVING count(*) = 1;

CREATE VIEW matreview.current_page AS
SELECT p.*
FROM public.source_page p
LEFT JOIN LATERAL (
    SELECT s.page_id FROM matreview.page_switch s
    WHERE s.material_id = p.material_id ORDER BY s.id DESC LIMIT 1
) selection ON true
LEFT JOIN matreview.initial_page initial ON initial.material_id = p.material_id
WHERE p.id = coalesce(selection.page_id, initial.page_id)
   OR (selection.page_id IS NULL AND initial.page_id IS NULL AND NOT EXISTS (
       SELECT FROM public.source_page other WHERE other.material_id = p.material_id AND other.id <> p.id
   ));

CREATE FUNCTION matreview.pin_initial_source(p_material integer, p_page integer)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(16991, 1);
    IF NOT EXISTS (SELECT FROM matreview.current_page WHERE id = p_page AND material_id = p_material) THEN
        RAISE EXCEPTION '只可固定当前来源页' USING ERRCODE = '22023';
    END IF;
    INSERT INTO matreview.initial_page VALUES (p_material, p_page) ON CONFLICT DO NOTHING;
END
$$;

CREATE FUNCTION matreview.original_value(p_id integer) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object(
        'kind', o.value_kind, 'qualifier', o.qualifier, 'value', o.value_num,
        'lower', o.lower_num, 'upper', o.upper_num, 'text', o.text_value, 'unit', o.unit,
        'condition_note', o.metric_condition,
        'conditions', coalesce((
            SELECT jsonb_agg(jsonb_build_object(
                'kind', c.kind, 'origin', c.origin, 'raw', c.raw_text,
                'comparison', c.value_kind, 'value', c.value_num, 'lower', c.lower_num,
                'upper', c.upper_num, 'unit', c.unit, 'text', c.text_value
            ) ORDER BY c.id)
            FROM public.observation_condition c WHERE c.observation_id = o.id
        ), '[]'::jsonb)
    )
    FROM public.observation o WHERE o.id = p_id
$$;

CREATE FUNCTION matreview.validate_measurement(
    p_kind text, p_value text, p_lower text, p_upper text, p_text text
) RETURNS void LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog
AS $$
BEGIN
    IF (p_kind = 'eq' AND p_value IS NOT NULL
        AND p_lower IS NULL AND p_upper IS NULL AND p_text IS NULL)
        OR (p_kind IN ('lt','le') AND p_value IS NULL AND p_lower IS NULL
            AND p_upper IS NOT NULL AND p_text IS NULL)
        OR (p_kind IN ('gt','ge') AND p_value IS NULL AND p_lower IS NOT NULL
            AND p_upper IS NULL AND p_text IS NULL)
        OR (p_kind = 'range' AND p_value IS NULL AND p_lower IS NOT NULL AND p_upper IS NOT NULL
            AND p_lower::numeric <= p_upper::numeric AND p_text IS NULL)
        OR (p_kind = 'text' AND p_value IS NULL AND p_lower IS NULL AND p_upper IS NULL
            AND nullif(btrim(p_text), '') IS NOT NULL)
        OR (p_kind = 'missing' AND p_value IS NULL AND p_lower IS NULL AND p_upper IS NULL AND p_text IS NULL)
    THEN
        IF (p_value::numeric IN ('NaN','Infinity','-Infinity')
            OR p_lower::numeric IN ('NaN','Infinity','-Infinity')
            OR p_upper::numeric IN ('NaN','Infinity','-Infinity')) THEN
            RAISE EXCEPTION '数值必须是有限数' USING ERRCODE = '22023';
        END IF;
        RETURN;
    END IF;
    RAISE EXCEPTION '比较符、数值或范围填写不完整' USING ERRCODE = '22023';
END
$$;

CREATE FUNCTION matreview.append_revision(
    p_id integer, p_expected integer, p_value jsonb, p_reason text, p_restore integer
) RETURNS integer LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    v_current integer;
    v_original jsonb;
    v_value jsonb := p_value;
    v_condition jsonb;
BEGIN
    PERFORM pg_advisory_xact_lock(16991, 1);
    v_original := matreview.original_value(p_id);
    IF v_original IS NULL THEN
        RAISE EXCEPTION '找不到该性能记录' USING ERRCODE = 'P0002';
    END IF;
    IF NOT EXISTS (
        SELECT FROM public.observation o JOIN public.source_block b ON b.id = o.block_id
        JOIN matreview.current_page p ON p.id = b.page_id WHERE o.id = p_id
    ) THEN
        RAISE EXCEPTION '来源已经更新，请从材料主页打开当前来源记录' USING ERRCODE = '40001';
    END IF;
    SELECT coalesce(max(version), 0) INTO v_current
    FROM matreview.revision WHERE observation_id = p_id;
    IF p_expected IS DISTINCT FROM v_current THEN
        RAISE EXCEPTION '版本冲突：你打开的是 v%，当前是 v%。请核对最新版本后再保存。', p_expected, v_current
            USING ERRCODE = '40001';
    END IF;
    IF nullif(btrim(p_reason), '') IS NULL THEN
        RAISE EXCEPTION '请填写修订原因' USING ERRCODE = '22023';
    END IF;

    IF p_restore IS NOT NULL THEN
        IF p_restore < 0 OR p_restore >= v_current THEN
            RAISE EXCEPTION '请选择更早的版本' USING ERRCODE = '22023';
        END IF;
        IF p_restore = 0 THEN
            v_value := v_original;
        ELSE
            SELECT adopted INTO STRICT v_value FROM matreview.revision
            WHERE observation_id = p_id AND version = p_restore;
        END IF;
    ELSE
        IF jsonb_typeof(v_value) IS DISTINCT FROM 'object'
            OR NOT (v_value ?& ARRAY['kind','value','lower','upper','text','unit','qualifier','condition_note','conditions'])
            OR jsonb_typeof(v_value->'conditions') IS DISTINCT FROM 'array'
        THEN
            RAISE EXCEPTION '请提交完整的数值、比较符、单位和条件' USING ERRCODE = '22023';
        END IF;
        IF EXISTS (
            SELECT FROM jsonb_each(v_value) AS field(key, value)
            WHERE key NOT IN ('kind','value','lower','upper','text','unit','qualifier','condition_note','conditions')
               OR (key IN ('value','lower','upper') AND jsonb_typeof(value) NOT IN ('number','null'))
               OR (key IN ('kind','text','unit','qualifier','condition_note')
                   AND jsonb_typeof(value) NOT IN ('string','null'))
        ) THEN
            RAISE EXCEPTION '数值须使用 JSON 数字，单位和说明须使用文本' USING ERRCODE = '22023';
        END IF;
        PERFORM matreview.validate_measurement(v_value->>'kind', v_value->>'value',
                                              v_value->>'lower', v_value->>'upper', v_value->>'text');
        FOR v_condition IN SELECT value FROM jsonb_array_elements(v_value->'conditions')
        LOOP
            IF jsonb_typeof(v_condition) IS DISTINCT FROM 'object'
                OR NOT (v_condition ?& ARRAY['kind','origin','raw','comparison','value','lower','upper','unit','text'])
                OR nullif(btrim(v_condition->>'kind'), '') IS NULL
                OR nullif(btrim(v_condition->>'origin'), '') IS NULL
                OR nullif(btrim(v_condition->>'raw'), '') IS NULL
            THEN
                RAISE EXCEPTION '每条条件都需要类型、来源、原文和结构化内容' USING ERRCODE = '22023';
            END IF;
            IF EXISTS (
                SELECT FROM jsonb_each(v_condition) AS field(key, value)
                WHERE key NOT IN ('kind','origin','raw','comparison','value','lower','upper','unit','text')
                   OR (key IN ('value','lower','upper') AND jsonb_typeof(value) NOT IN ('number','null'))
                   OR (key IN ('kind','origin','raw','comparison','unit','text')
                       AND jsonb_typeof(value) NOT IN ('string','null'))
            ) THEN
                RAISE EXCEPTION '条件量值须使用 JSON 数字，条件单位须使用文本' USING ERRCODE = '22023';
            END IF;
            PERFORM matreview.validate_measurement(v_condition->>'comparison', v_condition->>'value',
                v_condition->>'lower', v_condition->>'upper', v_condition->>'text');
        END LOOP;
    END IF;

    INSERT INTO matreview.revision(observation_id, version, previous_version, restored_version, reason, adopted)
    VALUES (p_id, v_current + 1, v_current, p_restore, btrim(p_reason), v_value);
    RETURN v_current + 1;
END
$$;

CREATE FUNCTION matreview.revise(p_id integer, p_expected integer, p_value jsonb, p_reason text)
RETURNS integer LANGUAGE sql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$ SELECT matreview.append_revision(p_id, p_expected, p_value, p_reason, NULL) $$;

CREATE FUNCTION matreview.restore(p_id integer, p_expected integer, p_restore integer, p_reason text)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$
BEGIN
    IF p_restore IS NULL THEN
        RAISE EXCEPTION '请选择回退目标版本' USING ERRCODE = '22023';
    END IF;
    RETURN matreview.append_revision(p_id, p_expected, NULL, p_reason, p_restore);
END
$$;

CREATE FUNCTION matreview.select_source(p_material integer, p_expected_page integer, p_new_page integer, p_reason text)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    v_current integer;
    v_switch bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(16991, 1);
    SELECT page_id, id INTO v_current, v_switch FROM matreview.page_switch
    WHERE material_id = p_material ORDER BY id DESC LIMIT 1;
    IF NOT FOUND THEN
        -- Two pre-existing versions may need an explicit first selection.
        SELECT id INTO v_current FROM matreview.current_page WHERE material_id = p_material;
        IF v_current IS NULL THEN
            SELECT id INTO v_current FROM public.source_page
            WHERE id = p_expected_page AND material_id = p_material;
        END IF;
    END IF;
    IF v_current IS NULL OR v_current IS DISTINCT FROM p_expected_page THEN
        RAISE EXCEPTION '来源页版本冲突，请重新核对' USING ERRCODE = '40001';
    END IF;
    IF p_new_page IS NULL OR p_new_page = v_current OR NOT EXISTS (
        SELECT FROM public.source_page new_page
        JOIN public.source_page old_page ON old_page.id = v_current
        WHERE new_page.id = p_new_page AND new_page.material_id = p_material
          AND new_page.source_site = old_page.source_site
          AND new_page.source_guid IS NOT DISTINCT FROM old_page.source_guid
    ) THEN
        RAISE EXCEPTION '新旧来源必须是同一材料和来源标识的不同页面' USING ERRCODE = '22023';
    END IF;

    INSERT INTO matreview.page_switch(material_id, previous_page_id, page_id, reason)
    VALUES (p_material, v_current, p_new_page, nullif(btrim(p_reason), '')) RETURNING id INTO v_switch;

    INSERT INTO matreview.source_review(switch_id, revised_observation_id, revised_version, candidate_ids)
    SELECT v_switch, old.id, reviewed.version, ARRAY(
        SELECT new_obs.id FROM public.observation new_obs
        JOIN public.source_block new_block ON new_block.id = new_obs.block_id
        WHERE new_block.page_id = p_new_page AND new_obs.property_id = old.property_id
        ORDER BY new_obs.id
    )
    FROM (
        SELECT DISTINCT ON (r.observation_id) r.observation_id, r.version
        FROM matreview.revision r
        JOIN public.observation old_obs ON old_obs.id = r.observation_id
        JOIN public.source_block old_block ON old_block.id = old_obs.block_id
        WHERE old_block.page_id = v_current OR EXISTS (
            SELECT FROM matreview.source_review pending
            JOIN matreview.page_switch prior ON prior.id = pending.switch_id
            WHERE prior.id = (SELECT max(id) FROM matreview.page_switch WHERE material_id = p_material AND id < v_switch)
              AND pending.revised_observation_id = r.observation_id
        )
        ORDER BY r.observation_id, r.version DESC
    ) reviewed
    JOIN public.observation old ON old.id = reviewed.observation_id;
    RETURN v_switch;
END
$$;

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA matreview FROM PUBLIC;
GRANT EXECUTE ON FUNCTION matreview.revise(integer,integer,jsonb,text),
    matreview.restore(integer,integer,integer,text) TO matreview_editor;
GRANT EXECUTE ON FUNCTION matreview.select_source(integer,integer,integer,text),
    matreview.pin_initial_source(integer,integer) TO matreview_catalog_admin;

COMMIT;
