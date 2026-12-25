"""Yüklenen belge dosyaları (DR-27, FR-35): tür denetimi, kaydetme ve güvenli indirme yanıtı."""
from fastapi import UploadFile
from fastapi.responses import Response

from .. import db

MAX_BYTES = 5 * 1024 * 1024
MAGIC = ((b"%PDF-", "application/pdf"), (b"\xff\xd8\xff", "image/jpeg"), (b"\x89PNG\r\n\x1a\n", "image/png"))
EXT = {"application/pdf": "pdf", "image/jpeg": "jpg", "image/png": "png"}


def sniff(data: bytes) -> str:
    """Tür, tarayıcının söylediğine değil dosyanın ilk baytlarına bakılarak belirlenir; büyük dosya tanınmaz sayılır."""
    if len(data) > MAX_BYTES:
        return "application/octet-stream"
    return next((m for magic, m in MAGIC if data.startswith(magic)), "application/octet-stream")


async def read(file: UploadFile | None):
    """(ad, tür, içerik) ya da dosya seçilmediyse None."""
    if file is None or not file.filename:
        return None
    data = await file.read(MAX_BYTES + 1)
    return file.filename[:200], sniff(data), data


def add(cur, account: int, kind: str, doc, actor: int) -> int:
    cur.execute("SELECT fn_document_file_add(%s::bigint, %s::text, %s::text, %s::text, %s::bytea, %s::bigint) AS id", (account, kind, *doc, actor))
    return cur.fetchone()["id"]


def response(name: str, mime: str, content: bytes) -> Response:
    return Response(content, media_type=mime, headers={
        "Content-Disposition": f'inline; filename="{name}.{EXT[mime]}"', "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff",
        "Content-Security-Policy": "default-src 'none'; img-src 'self'"})


def open_file(fid: int, actor: int) -> Response | None:
    """Şifresi çözülmüş dosya; belge kullanıcıya açık değilse None (yetkiyi fn_document_file_get denetler)."""
    r = db.run("document_open", lambda cur: cur.execute("SELECT * FROM fn_document_file_get(%s::bigint, %s::bigint)", (fid, actor)).fetchone(),
               actor, str(fid), serializable=False)
    return response(f"belge-{fid}", r["mime_type"], bytes(r["content"])) if r else None
