"""Bütün defteri okuyan özetler: finans ana sayfası ve mutabakat (NFR-08, NFR-09).

Küçük defterde her açılışta yeniden hesaplanır. Hesap SLOW saniyeyi aşınca sayfa onu beklemez: son sonuç gösterilir,
eskiyince arkada yenilenir. Henüz sonuç yokken (süreç yeni açılmış) sayfa en çok WAIT saniye bekler.
"""
import datetime as dt
import logging
import threading
import time

log = logging.getLogger("magfi.summary")
SLOW, WAIT = 1.0, 3.0
SHARE = 20   # uzun süren hesaba zamanın en çok yirmide biri ayrılır


class Summary:
    def __init__(self, name, compute):
        self.name, self.compute = name, compute
        self.value = self.computed_at = None
        self._last, self._took, self._thread, self._lock = None, 0.0, None, threading.Lock()

    def get(self, max_age=0):
        """Son sonuç; ilk hesap bitmediyse None. `max_age`: bu kadar saniyelik sonuç yeniden hesaplanmaz."""
        with self._lock:
            slow = self._took > SLOW
            limit = max(max_age, SHARE * self._took) if slow else max_age
            work = self._thread if self._thread and self._thread.is_alive() else None
            if not work and (self.value is None or time.monotonic() - self._last >= limit):
                work = self._thread = threading.Thread(target=self._work, daemon=True, name=f"ozet-{self.name}")
                work.start()
        if work and (self.value is None or not slow):
            work.join(WAIT)
        return self.value

    @property
    def as_of(self):
        """Gösterilen sonuç bir dakikadan eskiyse hesaplandığı an, değilse None."""
        old = self.computed_at and dt.datetime.now(dt.timezone.utc) - self.computed_at > dt.timedelta(minutes=1)
        return self.computed_at if old else None

    def _work(self):
        start = time.monotonic()
        try:
            self.value, self.computed_at = self.compute(), dt.datetime.now(dt.timezone.utc)
        except Exception:  # noqa: BLE001 — sayfa önceki sonucu gösterir
            log.exception("özet hesaplanamadı (%s)", self.name)
        self._last = time.monotonic()
        self._took = self._last - start
