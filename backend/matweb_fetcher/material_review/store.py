"""Shared PostgreSQL read paths for the website and the MCP server."""

import os
from collections import defaultdict
from contextlib import contextmanager
from decimal import Decimal

import psycopg
import simplejson
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb, set_json_loads


@contextmanager
def database(credentials=None, *, consistent_read=False):
    if os.environ.get("COURSE_LIVE_CONFIG"):
        if credentials is not None:
            raise PermissionError("Only anonymous course queries are enabled")
        from live_db import connect
        with connect() as conn:
            yield conn
        return
    dsn = os.environ[
        "MATREVIEW_AUTH_DSN" if credentials is not None else "MATREVIEW_READ_DSN"
    ]
    kwargs = {} if credentials is None else dict(user=credentials[0], password=credentials[1])
    with psycopg.connect(dsn, row_factory=dict_row, **kwargs) as conn:
        set_json_loads(lambda value: simplejson.loads(value, use_decimal=True), conn)
        if consistent_read:
            conn.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        yield conn


def one(conn, query, *params):
    result = conn.execute(query, params).fetchone()
    return next(iter(result.values())) if result else None


def rows(conn, query, *params):
    return conn.execute(query, params).fetchall()


def jsonb(value):
    return Jsonb(value, dumps=lambda data: simplejson.dumps(data, use_decimal=True))


def evidence_path(record):
    return f"/evidence/{record['id']}/v{record['version']}/catalog/{record['catalog']}"


def with_links(record):
    if record is None:
        return None
    base = os.environ.get("MATREVIEW_PUBLIC_BASE", "").rstrip("/")
    return record | {
        "material_url": f"{base}/materials/{record['material']['id']}",
        "evidence_url": base + evidence_path(record),
    }


def read_observation(conn, observation, version=None, catalog=None):
    return with_links(one(conn, "SELECT matreview.read_observation(%s,%s,%s)", observation, version, catalog))


def search_materials(conn, name, limit=30, offset=0):
    return rows(conn, "SELECT * FROM matreview.find_materials(%s,%s,%s)", name, limit, offset)


def search_terms(conn, name=None, catalog=None):
    return rows(conn, "SELECT * FROM matreview.find_terms(%s,%s)", name, catalog)


def query_rows(conn, material=None, property_id=None, thickness_mm=None, include_typical=False,
               catalog=None, limit=100, offset=0):
    matches = rows(
        conn, "SELECT * FROM matreview.query_rows(%s,%s,%s,%s,%s,%s,%s)",
        material, property_id, thickness_mm, include_typical, catalog, limit + 1, offset,
    )
    result = [
        with_links(row["evidence"]) | {
            "thickness_match": row["thickness_match"] if thickness_mm is not None else None,
            "source_review_pending": row["source_review_pending"],
        }
        for row in matches[:limit] if row["evidence"] is not None
    ]
    return result, len(matches) > limit


def rank_groups(records, *, descending=False):
    """Only sort exact measurements with the same recorded test context."""
    groups = defaultdict(list)
    skipped = []
    for item in records:
        value, projection = item["adopted"], item["projection"]
        if item["source_review_pending"]:
            skipped.append({"id": item["id"], "reason": "source_review_pending"})
            continue
        if value["kind"] != "eq" or projection["status"] != "converted":
            skipped.append({"id": item["id"], "reason": "requires_comparable_point_value"})
            continue
        conditions = sorted(simplejson.dumps(condition, sort_keys=True, use_decimal=True)
                            for condition in value["conditions"])
        context = (
            item["property"]["id"], projection["unit"], value["qualifier"],
            value["condition_note"], tuple(conditions), item["source_display"]["comment"],
        )
        groups[context].append(item)

    ranked = []
    for group in groups.values():
        if len(group) == 1:
            skipped.append({"id": group[0]["id"], "reason": "no_matching_documented_context"})
            continue
        group.sort(key=lambda item: item["projection"]["value"], reverse=descending)
        positions = []
        last_value = None
        for position, item in enumerate(group, 1):
            value = item["projection"]["value"]
            rank = positions[-1]["rank"] if value == last_value else position
            positions.append({"id": item["id"], "rank": rank, "value": value})
            last_value = value
        first = group[0]
        ranked.append({
            "property_id": first["property"]["id"], "unit": first["projection"]["unit"],
            "qualifier": first["adopted"]["qualifier"], "conditions": first["adopted"]["conditions"],
            "note": first["adopted"]["condition_note"], "source_comment": first["source_display"]["comment"],
            "records": positions,
        })
    return {"groups": ranked, "unranked": skipped}


def measurement(value):
    kind = value["kind"]
    if kind == "missing":
        return "缺失"
    if kind == "text":
        return value["text"] or ""
    if kind == "range":
        display = f"{number(value['lower'])}–{number(value['upper'])}"
    elif kind in ("lt", "le", "gt", "ge"):
        symbol, field = {"lt": ("<", "upper"), "le": ("≤", "upper"),
                         "gt": (">", "lower"), "ge": ("≥", "lower")}[kind]
        display = f"{symbol}{number(value[field])}"
    else:
        display = number(value["value"])
    return f"{display} {value['unit']}" if value.get("unit") else display


def number(value):
    if value is None:
        return ""
    if isinstance(value, Decimal):
        text = format(value, "f")
        return text.rstrip("0").rstrip(".") if "." in text else text
    return str(value)
