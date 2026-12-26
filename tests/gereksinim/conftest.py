"""Gereksinim sınamalarını pytest ile çalıştırır:  python -m pytest  [-k "fr_38 or S17"]

Dosyalar kendi başına da çalıştığı için sınamalar test_* fonksiyonu değil, ortak.py'deki @test kaydıdır; burada her kayıt
bir pytest maddesine dönüşür. Kurallar aynıdır: her sınama tek transaction'da çalışır ve geri alınır. @gap maddesi eksikse
xfail, giderilmişse hata olur. Veritabanı bağlantısı istemeyen sınamalar ayrı süreçte koşar: bazıları uygulamayı veritabanının
kopyasına bağlar (ortak.app_copy) ve bu süreç başına bir kez yapılabilir.
"""
import importlib.util
import inspect
import os
import pathlib
import subprocess
import sys

import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import ortak  # noqa: E402


# Dosyayı yükler, sıra numarası verilen tek sınamayı çalıştırır
ALONE = ("import importlib.util, sys; sys.path.insert(0, sys.argv[1]); import ortak; "
         "s = importlib.util.spec_from_file_location('sinama', sys.argv[2]); s.loader.exec_module(importlib.util.module_from_spec(s)); "
         "ortak._tests[int(sys.argv[3])][1]()")


class RequirementItem(pytest.Item):
    def __init__(self, *, fn, is_gap, index, **kw):
        super().__init__(**kw)
        self.fn, self.index = fn, index
        if is_gap:
            self.add_marker(pytest.mark.xfail(raises=AssertionError, strict=True))

    def runtest(self):
        if not inspect.signature(self.fn).parameters:
            r = subprocess.run([sys.executable, "-c", ALONE, str(self.path.parent), str(self.path), str(self.index)],
                               capture_output=True, text=True, encoding="utf-8", errors="replace", env={**os.environ, "PYTHONUTF8": "1"})
            assert r.returncode == 0, r.stderr[-3000:]
            return
        with ortak.connect() as conn:
            try:
                self.fn(ortak.DB(conn))
            finally:
                conn.rollback()

    def reportinfo(self):
        return self.path, self.fn.__code__.co_firstlineno, self.name


class RequirementFile(pytest.File):
    def collect(self):
        ortak._tests.clear()
        spec = importlib.util.spec_from_file_location(self.path.stem, self.path)
        spec.loader.exec_module(importlib.util.module_from_spec(spec))
        for i, (title, fn, is_gap) in enumerate(list(ortak._tests)):
            yield RequirementItem.from_parent(self, name=title, fn=fn, is_gap=is_gap, index=i)


def pytest_pycollect_makemodule(module_path, parent):
    if module_path.parent == pathlib.Path(__file__).resolve().parent and module_path.name.startswith("test_"):
        return RequirementFile.from_parent(parent, path=module_path)
