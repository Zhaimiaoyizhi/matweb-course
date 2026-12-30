"""Material evidence, revision and dictionary views."""

import gzip
import hashlib
import hmac
import os
import secrets
from decimal import Decimal, InvalidOperation
from io import BytesIO
from pathlib import Path, PurePosixPath
from zipfile import BadZipFile, ZipFile

import psycopg
import simplejson
from flask import Flask, Response, abort, redirect, render_template, request, send_file, session, url_for

from .rebuilt import RebuiltPages
from .store import (
    database, evidence_path, jsonb, measurement, number, one, query_rows, read_observation,
    search_terms,
)

# Top-level entries in the two archived MatWeb MaterialGroupSearch snapshots.
DIRECTORY_ROOTS = frozenset({
    "Carbon", "Ceramic", "Fluid", "Metal", "Other Engineering Material", "Polymer",
    "Pure Element", "Wood and Natural Products",
})


def page_kind(title):
    name = title.casefold()
    if name.startswith(("overview of materials for ", "overview - ")):
        return "材料族概览"
    if "spelling note" in name:
        return "拼写说明"
    return ""


IDENTIFIER_LABELS = {
    "article_number": "货号", "CAS registry number (CARN)": "CAS",
    "Chemical Formula": "化学式", "Molecular Formula": "分子式", "Molecular formula": "分子式",
    "EC Number": "EC 编号", "MDL Number": "MDL 编号", "ISO designation": "ISO 代号",
    "DIN designation": "DIN 代号", "Resin Designation": "树脂代号", "Compound Number": "胶料编号",
    "ASTM B774(a) Alloy Designation": "ASTM B774(a) 合金代号",
    "Part Marking Code": "部件标记", "Part Marking Code [ISO 11469]": "ISO 11469 部件标记",
    "Part Marking Code, ISO 11469": "ISO 11469 部件标记", "IUPAC": "IUPAC 名称",
}

CATEGORY_NAMES = {
    "Polymer": "聚合物", "Metal": "金属", "Ceramic": "陶瓷", "Fluid": "流体",
    "Other Engineering Material": "其他工程材料", "Carbon": "碳材料",
    "Wood and Natural Products": "木材与天然材料", "Color": "颜色",
    "Pure Element": "纯元素", "Gas": "气体", "Solid": "固体",
    "Thermoplastic": "热塑性塑料", "Thermoset": "热固性材料", "Film": "薄膜",
    "Nonferrous Metal": "有色金属", "Ferrous Metal": "黑色金属", "Aluminum Alloy": "铝合金",
    "2000 Series Aluminum Alloy": "2000 系铝合金", "Solvent": "溶剂",
}

COMPARISONS = (
    ("eq", "等于"), ("ge", "大于等于"), ("gt", "大于"), ("le", "小于等于"),
    ("lt", "小于"), ("range", "范围"), ("text", "文本"), ("missing", "缺失"),
)


def pretty(value):
    return simplejson.dumps(value, ensure_ascii=False, use_decimal=True, indent=2)


def optional(form, key):
    return form.get(key, "").strip() or None


def numeric(form, key):
    value = optional(form, key)
    if value is None:
        return None
    parsed = simplejson.loads(value, use_decimal=True)
    if type(parsed) not in (int, Decimal):
        raise ValueError("数值请填数字")
    return parsed


def revised_value(form):
    return {
        "kind": form["kind"], "unit": optional(form, "unit"), "text": optional(form, "text"),
        "value": numeric(form, "value"), "lower": numeric(form, "lower"), "upper": numeric(form, "upper"),
        "qualifier": optional(form, "qualifier"), "condition_note": optional(form, "condition_note"),
        "conditions": simplejson.loads(form["conditions"], use_decimal=True),
    }


def credential_pair():
    auth = request.authorization
    return ((auth.username, auth.password) if auth and auth.type == "basic"
            and auth.username and auth.password else None)


def challenge():
    return Response("请使用自己的 PostgreSQL 审阅账号登录。", 401,
                    {"WWW-Authenticate": 'Basic realm="MatWeb review", charset="UTF-8"'})


def csrf_token():
    if "csrf" not in session:
        session["csrf"] = secrets.token_urlsafe(32)
    return session["csrf"]


def check_submission():
    token = session.get("csrf", "")
    submitted = request.form.get("csrf", "")
    if not token or not hmac.compare_digest(token.encode(), submitted.encode()):
        abort(403, "表单已过期，请重新打开页面")


def error_status(error):
    if isinstance(error, psycopg.errors.SerializationFailure):
        return 409
    if isinstance(error, psycopg.errors.InsufficientPrivilege):
        return 403
    return 400


def read_html(file, entry, size):
    if entry.suffix.lower() == ".gz":
        with gzip.GzipFile(fileobj=file) as compressed:
            return compressed.read(size + 1)
    return file.read(size + 1)


def source_bytes(archive, record):
    entry = PurePosixPath(record["html_path"])
    if entry.is_absolute() or ".." in entry.parts or "\\" in str(entry):
        abort(404, "来源地址无效")
    try:
        if archive.is_dir():
            path = (archive / entry).resolve()
            if not path.is_relative_to(archive.resolve()):
                abort(404, "来源地址超出归档范围")
            with path.open("rb") as file:
                data = read_html(file, entry, record["byte_length"])
        else:
            with ZipFile(archive) as bundle, bundle.open(str(entry)) as file:
                data = read_html(file, entry, record["byte_length"])
    except (OSError, EOFError, KeyError, BadZipFile):
        abort(404, "归档中找不到该来源页")
    if len(data) != record["byte_length"] or hashlib.sha256(data).hexdigest() != record["sha256"]:
        abort(409, "归档内容与原始记录的 SHA-256 或字节数不一致")
    return data, entry.stem if entry.suffix.lower() == ".gz" else entry.name


def create_app():
    app = Flask(__name__)
    app.config.update(
        SECRET_KEY=os.environ["MATREVIEW_SESSION_KEY"],
        SESSION_COOKIE_SECURE=os.environ.get("MATREVIEW_COOKIE_SECURE", "1") != "0",
        SESSION_COOKIE_SAMESITE="Strict", MAX_CONTENT_LENGTH=256 * 1024,
    )
    rebuilt = RebuiltPages(os.getenv("MATREVIEW_REBUILT_MANIFEST"), os.getenv("MATREVIEW_REBUILT_ROOT"))
    app.jinja_env.filters.update(page_kind=page_kind, pretty=pretty, measurement=measurement, numeric=number)
    app.jinja_env.globals.update(evidence_path=evidence_path, csrf_token=csrf_token, comparisons=COMPARISONS)

    @app.after_request
    def response_headers(response):
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "no-referrer"
        if request.authorization is not None or request.endpoint in ("edit", "catalog_admin"):
            response.headers["Cache-Control"] = "no-store"
        return response

    def page_number(key, default, minimum, maximum):
        value = request.args.get(key, default)
        try:
            value = int(value)
        except (ValueError, TypeError):
            abort(400, "分页参数须为整数")
        if not minimum <= value <= maximum:
            abort(400, "分页参数超出范围")
        return value

    def browse(page_size):
        term = request.args.get("q", "").strip()
        categories = list(dict.fromkeys(request.args.getlist("category")))
        missing = page_number("uncategorized", 0, 0, 1)
        if (categories and missing) or any(not c or len(c) > 512 for c in categories):
            abort(400, "分类路径无效")
        if "page" in request.args and "offset" in request.args:
            abort(400, "请选择页码或偏移量中的一种")
        if "page" in request.args:
            offset = (page_number("page", 1, 1, 2147483647) - 1) * page_size
        else:
            offset = page_number("offset", 0, 0, 2147483647)
        with database(consistent_read=True) as conn:
            result = one(conn, "SELECT matreview.browse_directory(%s,%s::text[],%s,%s,%s,%s)",
                         term, categories, bool(missing), page_size, offset, "page" in request.args)
        return result, term, categories, missing

    @app.get("/api/materials")
    def material_list():
        limit = page_number("limit", 30, 1, 100)
        result, _, _, _ = browse(limit)
        base = os.environ.get("MATREVIEW_PUBLIC_BASE", "").rstrip("/")
        items = [item | {"material_url": base + url_for("material", material_id=item["id"])}
                 for item in result["items"]]
        following = result["offset"] + limit
        return {"items": items, "next_offset": following if following < result["total"] else None,
                "mode": "live" if os.getenv("COURSE_LIVE_CONFIG") else "sample",
                "offset": result["offset"],
                "total": result["total"], "total_pages": (result["total"] + limit - 1) // limit}

    @app.get("/api/materials/<int:material_id>")
    def material_detail(material_id):
        limit = page_number("limit", 100, 1, 100)
        offset = page_number("offset", 0, 0, 2147483647)
        if material_id > 2147483647:
            abort(404)
        thickness = None
        if "thickness_mm" in request.args:
            raw = request.args["thickness_mm"]
            try:
                thickness = Decimal(raw)
            except InvalidOperation:
                abort(400)
            if (len(raw) > 32 or not thickness.is_finite() or thickness <= 0
                    or abs(thickness.as_tuple().exponent) > 32):
                abort(400)
        with database(consistent_read=True) as conn:
            card = one(conn, "SELECT matreview.read_material(%s)", material_id)
            if card is None:
                abort(404)
            records, more = query_rows(conn, material=material_id, limit=limit, offset=offset,
                                       thickness_mm=thickness)
            page = card["page"] or {}
            grade = card["grade"]
            if not grade and page:
                extracted = one(conn, "SELECT matreview.read_extracted_grade(%s)", page["id"])
                grade = extracted and extracted["value"]
        # Keep the full source and revision payload on the existing evidence endpoint.
        items = [{
            "id": row["id"], "version": row["version"], "catalog": row["catalog"],
            "section": row["property"]["section"], "name": row["property"]["name_zh"],
            "label": row["property"]["source_name"], "value": measurement(row["adopted"]),
            "qualifier": row["adopted"]["qualifier"], "condition": row["adopted"]["condition_note"],
            "comment": row["source_display"]["comment"], "row_no": row["block"]["row_no"],
            "pending": row["source_review_pending"],
        } for row in records]
        return {"id": card["id"], "full_name": card["full_name"], "grade": grade,
                "sample_no": page.get("sample_no"), "items": items,
                "next_offset": offset + limit if more else None}

    @app.get("/")
    def index():
        size = 30
        result, term, categories, missing = browse(size)
        total = result["total"]
        pages = (total + size - 1) // size
        if result["offset"] and result["offset"] >= total:
            return redirect(url_for("index", q=term or None, category=categories,
                                    uncategorized=missing or None, page=max(1, pages)))
        return render_template("index.html", result=result, term=term, categories=categories,
                               missing=missing, page=result["offset"] // size + 1, pages=pages,
                               category_names=CATEGORY_NAMES, directory_roots=DIRECTORY_ROOTS,
                               identifier_labels=IDENTIFIER_LABELS)

    @app.get("/materials/<int:material_id>")
    def material(material_id):
        offset = page_number("offset", 0, 0, 2147483647)
        property_id = request.args.get("property_id", type=int)
        with database(consistent_read=True) as conn:
            card = one(conn, "SELECT matreview.read_material(%s)", material_id)
            if card is None:
                abort(404)
            records, more = query_rows(conn, material=material_id, property_id=property_id, limit=50, offset=offset)
            pending = [
                (review, read_observation(conn, review["revised_observation_id"], review["revised_version"]))
                for review in card["pending"]
            ]
            if card["page"] and not card.get("grade"):
                grade_record = one(conn, "SELECT matreview.read_extracted_grade(%s)", card["page"]["id"])
                if grade_record:
                    card["grade"] = grade_record["value"]
                    card["grade_rule"] = grade_record["rule"]
        body, issue = None, None
        if card["page"]:
            try:
                body = rebuilt.read(card["page"])
            except ValueError as exc:
                issue = str(exc)
        return render_template("material.html", body=body, issue=issue, card=card, records=records, pending=pending, offset=offset,
                               more=more, property_id=property_id)

    @app.get("/observations/<int:observation_id>")
    def current(observation_id):
        with database(consistent_read=True) as conn:
            record = read_observation(conn, observation_id)
        if record is None:
            abort(404)
        response = redirect(evidence_path(record), 302)
        response.headers["Cache-Control"] = "no-store"
        return response

    @app.get("/evidence/<int:observation_id>/v<int:version>/catalog/<int:catalog>")
    def evidence(observation_id, version, catalog):
        with database(consistent_read=True) as conn:
            record = read_observation(conn, observation_id, version, catalog)
            if record is None:
                abort(404)
            head = read_observation(conn, observation_id)
            history = one(conn, "SELECT matreview.read_history(%s)", observation_id)
            card = one(conn, "SELECT matreview.read_material(%s)", record["material"]["id"])
        return render_template("evidence.html", record=record, head=head, history=history, card=card)

    @app.get("/api/observations/<int:observation_id>")
    def evidence_json(observation_id):
        version = request.args.get("version", type=int)
        catalog = request.args.get("catalog", type=int)
        if ("version" in request.args or "catalog" in request.args) and (version is None or catalog is None):
            abort(400, "指定版本时请同时填写 version 和 catalog")
        if any(x is not None and not 0 <= x <= 2147483647 for x in (observation_id, version, catalog)):
            abort(400)
        with database(consistent_read=True) as conn:
            record = read_observation(conn, observation_id, version, catalog)
        if record is None:
            abort(404)
        return Response(simplejson.dumps(record, use_decimal=True, ensure_ascii=False), mimetype="application/json")

    @app.get("/sources/<int:page_id>/original")
    def original(page_id):
        archive = os.environ.get("MATREVIEW_RAW_ARCHIVE")
        if not archive:
            abort(404, "服务尚未配置原始 HTML 归档")
        with database(consistent_read=True) as conn:
            record = one(conn, "SELECT matreview.read_source(%s)", page_id)
        if record is None:
            abort(404)
        data, filename = source_bytes(Path(archive), record)
        return send_file(BytesIO(data), mimetype="application/octet-stream", as_attachment=True, download_name=filename)

    @app.route("/observations/<int:observation_id>/edit", methods=("GET", "POST"))
    def edit(observation_id):
        credentials = credential_pair()
        if not credentials:
            return challenge()
        submitted = request.form if request.method == "POST" else None
        error = None
        status = 200
        try:
            with database(credentials) as conn:
                allowed = one(conn, "SELECT pg_has_role('matreview_editor', 'MEMBER')")
                if not allowed:
                    abort(403, "此账号没有材料修订权限")
                if submitted is not None:
                    check_submission()
                    expected = int(submitted["version"])
                    reason = submitted.get("reason", "")
                    if submitted["action"] == "restore":
                        saved = one(conn, "SELECT matreview.restore(%s,%s,%s,%s)", observation_id, expected,
                                    int(submitted["restore_version"]), reason)
                    elif submitted["action"] == "save":
                        saved = one(conn, "SELECT matreview.revise(%s,%s,%s,%s)", observation_id, expected,
                                    jsonb(revised_value(submitted)), reason)
                    else:
                        abort(400)
                    catalog = one(conn, "SELECT matreview.read_catalog(NULL)")["id"]
            if submitted is not None:
                return redirect(url_for("evidence", observation_id=observation_id, version=saved, catalog=catalog),
                                code=303)
        except psycopg.OperationalError as exc:
            if not isinstance(exc, psycopg.errors.SerializationFailure):
                return challenge()
            error, status = exc.diag.message_primary, 409
        except psycopg.Error as exc:
            error, status = exc.diag.message_primary, error_status(exc)
        except (ValueError, TypeError) as exc:
            error, status = str(exc), 400

        with database(consistent_read=True) as conn:
            record = read_observation(conn, observation_id)
        if record is None:
            abort(404)
        return render_template("edit.html", record=record, submitted=submitted, error=error,
                               conflict=(status == 409), actor=credentials[0]), status

    @app.get("/dictionary")
    def dictionary():
        name = request.args.get("q", "").strip()
        with database(consistent_read=True) as conn:
            catalog = one(conn, "SELECT matreview.read_catalog(NULL)")
            terms = search_terms(conn, name or None, catalog["id"])
        return render_template("dictionary.html", name=name, catalog=catalog, terms=terms)

    @app.route("/dictionary/manage", methods=("GET", "POST"))
    def catalog_admin():
        credentials = credential_pair()
        if not credentials:
            return challenge()
        error = None
        status = 200
        try:
            with database(credentials) as conn:
                if not one(conn, "SELECT pg_has_role('matreview_catalog_admin', 'MEMBER')"):
                    abort(403, "此账号没有字典维护权限")
                if request.method == "POST":
                    check_submission()
                    form = request.form
                    action, reason = form["action"], form.get("reason", "")
                    if action == "draft":
                        one(conn, "SELECT matreview.draft_catalog(%s)", reason)
                    else:
                        catalog_id = int(form["catalog"])
                        if action == "term":
                            one(conn, "SELECT matreview.set_term(%s,%s,%s,%s,%s,%s)", catalog_id,
                                int(form["property"]), form["name_zh"], form["aliases"].splitlines(),
                                optional(form, "dimension"), reason)
                        elif action == "unit":
                            one(conn, "SELECT matreview.set_unit_rule(%s,%s,%s,%s,%s,%s,%s)", catalog_id,
                                form["dimension"], form["from_unit"], optional(form, "canonical"),
                                numeric(form, "factor"), numeric(form, "offset"), reason)
                        elif action == "verify":
                            one(conn, "SELECT matreview.check_catalog(%s)", catalog_id)
                        elif action == "activate":
                            one(conn, "SELECT matreview.activate_catalog(%s,%s)", catalog_id, reason)
                        else:
                            abort(400)
            if request.method == "POST":
                return redirect(url_for("catalog_admin"), code=303)
        except psycopg.OperationalError as exc:
            if not isinstance(exc, psycopg.errors.SerializationFailure):
                return challenge()
            error, status = exc.diag.message_primary, 409
        except psycopg.Error as exc:
            error, status = exc.diag.message_primary, error_status(exc)
        except (ValueError, TypeError) as exc:
            error, status = str(exc), 400
        with database(credentials, consistent_read=True) as conn:
            state = one(conn, "SELECT matreview.catalog_admin()")
        return render_template("catalog_admin.html", state=state, error=error), status

    return app


if __name__ == "__main__":
    create_app().run(host="127.0.0.1", port=int(os.environ.get("MATREVIEW_PORT", "8800")))
