CREATE TABLE material (
    id INTEGER PRIMARY KEY, full_name TEXT NOT NULL, brand TEXT, grade TEXT
);
CREATE TABLE source_page (
    id INTEGER PRIMARY KEY, material_id INTEGER NOT NULL REFERENCES material(id),
    source_site TEXT NOT NULL, sample_no TEXT, source_guid TEXT,
    html_path TEXT NOT NULL, source_url TEXT, sha256 TEXT NOT NULL UNIQUE,
    byte_length INTEGER NOT NULL, UNIQUE(source_guid, sha256)
);
CREATE TABLE source_block (
    id INTEGER PRIMARY KEY, page_id INTEGER NOT NULL REFERENCES source_page(id),
    block_type TEXT NOT NULL, section_name TEXT NOT NULL, row_no INTEGER NOT NULL,
    raw_text TEXT NOT NULL, html_fragment TEXT NOT NULL, UNIQUE(page_id, block_type, row_no)
);
CREATE TABLE material_identifier (
    id INTEGER PRIMARY KEY, material_id INTEGER NOT NULL REFERENCES material(id),
    kind TEXT NOT NULL, raw_value TEXT NOT NULL, search_value TEXT NOT NULL,
    block_id INTEGER NOT NULL REFERENCES source_block(id), UNIQUE(block_id,kind,raw_value)
);
CREATE TABLE material_tag (
    id INTEGER PRIMARY KEY, material_id INTEGER NOT NULL REFERENCES material(id),
    kind TEXT NOT NULL, raw_value TEXT NOT NULL, search_value TEXT NOT NULL,
    block_id INTEGER NOT NULL REFERENCES source_block(id), UNIQUE(block_id,kind,raw_value)
);
CREATE TABLE property_definition (
    id INTEGER PRIMARY KEY, section_name TEXT NOT NULL, source_name TEXT NOT NULL,
    name_zh TEXT, aliases TEXT, dimension TEXT, default_unit TEXT,
    UNIQUE(section_name,source_name)
);
CREATE TABLE observation (
    id INTEGER PRIMARY KEY, block_id INTEGER NOT NULL UNIQUE REFERENCES source_block(id),
    property_id INTEGER NOT NULL REFERENCES property_definition(id),
    original_label TEXT NOT NULL, metric_raw TEXT NOT NULL, english_raw TEXT,
    comment_raw TEXT NOT NULL, value_kind TEXT NOT NULL, qualifier TEXT,
    value_num NUMERIC, lower_num NUMERIC, upper_num NUMERIC, text_value TEXT,
    unit TEXT, raw_unit TEXT, metric_condition TEXT, english_condition TEXT,
    CHECK (value_kind IN ('eq','lt','le','gt','ge','range','text','missing'))
);
CREATE TABLE observation_condition (
    id INTEGER PRIMARY KEY, observation_id INTEGER NOT NULL REFERENCES observation(id),
    kind TEXT NOT NULL, origin TEXT NOT NULL, raw_text TEXT NOT NULL,
    value_kind TEXT NOT NULL, value_num NUMERIC, lower_num NUMERIC, upper_num NUMERIC,
    unit TEXT, text_value TEXT
);
CREATE INDEX ix_identifier_search ON material_identifier(search_value);
CREATE INDEX ix_tag_lookup ON material_tag(kind,search_value);
CREATE INDEX ix_page_material ON source_page(material_id);
CREATE INDEX ix_observation_property ON observation(property_id,value_num);
CREATE INDEX ix_condition_numeric ON observation_condition(kind,unit,value_num);
CREATE INDEX ix_condition_observation ON observation_condition(observation_id);
CREATE VIEW material_property AS
SELECT m.full_name, p.sample_no, p.html_path, b.row_no, b.section_name, d.source_name,
       o.* FROM observation o JOIN property_definition d ON d.id=o.property_id
JOIN source_block b ON b.id=o.block_id JOIN source_page p ON p.id=b.page_id
JOIN material m ON m.id=p.material_id;
