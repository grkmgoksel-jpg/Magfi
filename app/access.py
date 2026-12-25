"""Hangi rol hangi sayfayı görür: menü ve erişim izni aynı tablodan üretilir.

Bir sayfanın menüde görünüp açılmaması ya da menüde gizliyken adresinden açılabilmesi mümkün değildir.
read: sayfayı açabilen roller; write: sayfadaki işlemleri (POST) yapabilen roller. Denetçi hiçbir yerde write değildir;
uyum ekibi kimlik, şüpheli işlem ve veri koruma sayfalarını kullanır, müşteri profilini görür;
yönetici her finans sayfasını görür ama kur, kural, dönem ve ekstre işlemlerini yalnız finans yapar (görevler ayrılığı).
"""
from typing import NamedTuple

ADV, OWN, FIN, ADM, AUD, CMP = "ADVERTISER", "COMMUNITY_OWNER", "FINANCE", "PLATFORM_ADMIN", "AUDITOR", "COMPLIANCE"


class Page(NamedTuple):
    path: str
    label: str
    icon: str
    read: tuple
    write: tuple = ()
    also: tuple = ()   # bu ön eklerle başlayan adreslerde de menü öğesi seçili görünür


PAGES = (
    Page("/reklamveren", "Özet", "grid", (ADV,), (ADV,)),
    Page("/reklamveren/bakiye-yukle", "Bakiye yükle", "wallet2", (ADV,), (ADV,), ("/reklamveren/odeme",)),
    Page("/reklamveren/kampanyalar", "Kampanyalar", "megaphone", (ADV,), (ADV,)),
    Page("/reklamveren/islemler", "İşlemler", "receipt", (ADV,), (ADV,)),
    Page("/reklamveren/faturalar", "Faturalar", "file-earmark-text", (ADV,)),   # FR-39

    Page("/topluluk", "Özet", "grid", (OWN,), (OWN,)),
    Page("/topluluk/cekim", "Para çek", "bank", (OWN,), (OWN,)),
    Page("/topluluk/kimlik", "Kimlik doğrulama", "person-vcard", (OWN,), (OWN,)),   # FR-35
    Page("/topluluk/mukimlik", "Mukimlik belgesi", "globe2", (OWN,), (OWN,)),   # FR-51
    Page("/topluluk/faturalar", "Faturalar", "file-earmark-text", (OWN,), (OWN,)),
    Page("/topluluk/stopaj", "Stopaj belgeleri", "file-earmark-check", (OWN,)),

    Page("/yonetim", "Özet", "speedometer2", (ADM,)),
    Page("/yonetim/topluluklar", "Topluluk doğrulama", "patch-check", (ADM,), (ADM,)),
    Page("/yonetim/kimlik", "Kimlik onayı", "person-check", (ADM, CMP), (ADM, CMP)),   # FR-35
    Page("/yonetim/musteriler", "Müşteriler", "people", (ADM, CMP, FIN, AUD), (ADM, CMP, FIN)),   # FR-34
    Page("/yonetim/veri-koruma", "Veri koruma", "shield-lock", (ADM, CMP, AUD), (ADM, CMP)),   # FR-61, FR-46
    Page("/yonetim/supheli", "Şüpheli işlemler", "shield-exclamation", (ADM, CMP, AUD), (ADM, CMP)),   # FR-38

    Page("/finans", "Finans özeti", "speedometer2", (FIN, ADM, AUD)),
    Page("/finans/kurlar", "Kurlar", "currency-exchange", (FIN, ADM, AUD), (FIN,)),
    Page("/finans/kurallar", "Vergi ve komisyon", "sliders", (FIN, ADM, AUD), (FIN,)),
    Page("/finans/alis-kdv", "Alış KDV'si", "receipt-cutoff", (FIN, ADM, AUD), (FIN,)),   # FR-58
    Page("/finans/banka", "Banka", "bank", (FIN, ADM, AUD), (FIN,)),   # FR-01, FR-09, FR-10: havale onayı, ödeme emirleri
    Page("/finans/yevmiye", "Yevmiye", "journal-text", (FIN, ADM, AUD), (FIN, ADM)),   # FR-12: düzeltmeyi yönetici de yapar
    Page("/finans/mutabakat", "Mutabakat", "check2-square", (FIN, ADM, AUD), (FIN,)),
    Page("/finans/ters-ibraz", "Ters ibraz", "arrow-counterclockwise", (FIN, ADM, AUD), (FIN,)),   # FR-11
    Page("/finans/stopaj", "Stopaj belgeleri", "file-earmark-check", (FIN, ADM, AUD), (FIN,)),
    Page("/finans/donemler", "Dönemler", "calendar-check", (FIN, ADM, AUD), (FIN,)),
    Page("/finans/raporlar", "Raporlar", "bar-chart", (FIN, ADM, AUD), (FIN,)),   # yazma: raporu hazırlat (FR-64)
    Page("/finans/e-belge", "e-Belge", "send-check", (FIN, ADM, AUD), (FIN,)),   # yazma: beyanı kuyruğa yaz, yeniden gönder (FR-41)

    Page("/yonetim/hatalar", "Hata günlüğü", "bug", (ADM,), (ADM,)),   # NFR-13 eşik ayarı
    Page("/yonetim/denetim", "Denetim izi", "shield-check", (ADM, AUD)),
)
_BY_PATH = {p.path: p for p in PAGES}


def menu(role: str) -> list[Page]:
    return [p for p in PAGES if role in p.read]


def can(role: str, path: str, write: bool = False) -> bool:
    page = _BY_PATH[path]  # tanımsız sayfa sessizce açık kalmasın: KeyError
    return role in (page.write if write else page.read)


def active(path: str) -> str:
    """Açık adresin menüdeki karşılığı: en uzun eşleşen sayfa."""
    hits = [(len(pre), p.path) for p in PAGES for pre in (p.path, *p.also) if path == pre or path.startswith(pre + "/")]
    return max(hits)[1] if hits else ""
