-- Produce fictitious rows at initialization. No source records are distributed.
INSERT INTO material(id, full_name, grade)
SELECT i, 'Demo alloy ' || i, 'DEMO-' || i FROM generate_series(1, 12) i;
INSERT INTO source_page(id, material_id, source_site, sample_no, html_path, sha256, byte_length)
SELECT id, id, 'Synthetic', lpad(id::text, 6, '0'), '', encode(sha256(id::text::bytea),'hex'), 0 FROM material;
INSERT INTO property_definition (id, section_name, source_name, name_zh)
VALUES (1, 'Mechanical Properties', 'Example strength', '演示强度');
INSERT INTO source_block(id,page_id,block_type,section_name,row_no,raw_text,html_fragment)
SELECT id*10+i, id, 'property', 'Mechanical Properties', i, 'Synthetic example', ''
FROM material CROSS JOIN generate_series(1, 2) i;
INSERT INTO observation(id,block_id,property_id,original_label,metric_raw,comment_raw,value_kind,lower_num,unit,metric_condition)
SELECT id,id,1,'Example strength','>= ' || (100+id) || ' MPa','Synthetic only','ge',100+id,'MPa',
       CASE row_no WHEN 1 THEN '1–5 mm' ELSE '6–12 mm' END FROM source_block;
INSERT INTO observation_condition(id,observation_id,kind,origin,raw_text,value_kind,lower_num,upper_num,unit)
SELECT id,id,'thickness','metric_cell',metric_condition,'range',
    CASE id%10 WHEN 1 THEN 1 ELSE 6 END, CASE id%10 WHEN 1 THEN 5 ELSE 12 END,'mm' FROM observation;
