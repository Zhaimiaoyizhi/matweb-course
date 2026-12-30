"""Read the released page for the current database source and render its table vocabulary."""
import gzip
import hashlib
import json
from pathlib import Path

import html5lib
from markupsafe import Markup, escape

MAX_BYTES = 1024 * 1024
TAGS = frozenset("b strong i em sup sub br p div ul ol li table thead tbody tfoot tr th td span".split())
DROP = frozenset("script style form iframe object embed template noscript".split())
HEADINGS = {
    "Physical Properties": "物理性能", "Mechanical Properties": "力学性能",
    "Electrical Properties": "电性能", "Thermal Properties": "热性能",
    "Optical Properties": "光学性能", "Processing Properties": "加工性能",
    "Component Elements Properties": "元素组成", "Descriptive Properties": "描述性数据",
    "Compliance Properties": "合规信息", "Chemical Properties": "化学性能",
}


def safe_fragment(node):
    """Only application-owned tags and validated spans reach the template as markup."""
    tag = node.tag
    if not isinstance(tag, str) or tag in DROP or tag.startswith("{"):
        return Markup("")
    parts = [escape(node.text or "")]
    for child in node:
        parts.extend((safe_fragment(child), escape(child.tail or "")))
    content = Markup("").join(parts)
    if tag not in TAGS:
        return content
    if tag == "br":
        return Markup("<br>")
    attrs = ""
    if tag in ("th", "td"):
        for key in ("rowspan", "colspan"):
            value = node.get(key, "")
            if value.isascii() and value.isdecimal() and len(value) <= 3 and int(value) > 0:
                attrs += f' {key}="{int(value)}"'
    if tag == "span" and "condition" in node.get("class", "").split():
        attrs = ' class="condition"'
    return Markup(f"<{tag}{attrs}>") + content + Markup(f"</{tag}>")


def parse_body(data):
    doc = html5lib.parse(data.decode("utf-8"), namespaceHTMLElements=False)
    sections = doc.findall("./body/main/section")
    if not sections:
        raise ValueError("重建页缺少预期的正文结构")
    result = {"category": "", "notes": [], "sections": [], "rows": 0}
    for section in sections:
        title = section.findtext("h2")
        if not title:
            raise ValueError("重建页缺少章节名称")
        labels = {"Property": "性能", "Metric": "公制", "English": "英制", "Comments": "备注"}
        for cell in section.findall(".//thead/tr/th"):
            if cell.text in labels:
                cell.text = labels[cell.text]
        nodes = [child for child in section if child.tag != "h2"]
        body = Markup("").join(safe_fragment(child) for child in nodes)
        if title == "Categories":
            result["category"] = body.striptags().replace("; ", " › ")
        elif section.find(".//table") is None:
            result["notes"].append((title, body))
        else:
            result["rows"] += len(section.findall(".//tbody/tr"))
            result["sections"].append((HEADINGS.get(title, title), title, body))
    return result


class RebuiltPages:
    def __init__(self, manifest, root):
        self.entries = {}
        self.root = Path(root).resolve() if root else None
        if bool(manifest) != bool(root):
            raise ValueError("重建清单和目录须一起配置")
        if manifest:
            with gzip.open(manifest, "rt", encoding="utf-8") as stream:
                for line in stream:
                    row = json.loads(line)
                    if row["status"] != "parsed":
                        continue
                    key = row["page_id"]
                    if key in self.entries:
                        raise ValueError("发布清单中的来源编号重复")
                    self.entries[key] = row["source_sha256"], row["rebuilt_path"], row["rebuilt_sha256"]

    def read(self, source):
        entry = self.entries.get(source["id"])
        if not entry:
            raise ValueError("当前来源尚无已发布的重建页")
        source_hash, filename, rebuilt_hash = entry
        if source_hash != source["sha256"]:
            raise ValueError("重建清单与当前来源的指纹不一致")
        relative = Path(filename)
        if relative.is_absolute() or ".." in relative.parts or "\\" in filename:
            raise ValueError("重建清单中的路径无效")
        try:
            path = (self.root / relative).resolve()
            if not path.is_relative_to(self.root):
                raise ValueError("重建文件超出发布目录")
            with path.open("rb") as file:
                data = file.read(MAX_BYTES + 1)
        except (OSError, RuntimeError) as exc:
            raise ValueError("无法读取已发布的重建文件") from exc
        if len(data) > MAX_BYTES or hashlib.sha256(data).hexdigest() != rebuilt_hash:
            raise ValueError("重建文件大小或指纹校验失败")
        try:
            return parse_body(data)
        except (UnicodeError, RecursionError) as exc:
            raise ValueError("重建正文无法解析") from exc
