"""NFR-12: WAL arşivleme ve geri okuma yardımcısı (RPO ≤ 5 dakika).

postgresql.conf (Windows'ta yollar çift tırnak içinde, ters bölü yerine / kullanılabilir):
    wal_level = replica
    archive_mode = on
    archive_timeout = 60
    archive_command = 'python scripts/wal_archive.py push "%p" "/yedek/wal/%f"'
Kurtarmada (recovery.signal ile):
    restore_command = 'python scripts/wal_archive.py pull "/yedek/wal/%f" "%p"'
    recovery_target_time = '2026-12-22 14:05:00+03'

push önce geçici dosyaya yazar, sonra adını değiştirir: yarım kalan kopya arşivde tam dosya gibi görünmez. Aynı adla
farklı içerik gelirse başarısız döner (PostgreSQL yeniden dener, arşiv bozulmaz); aynı içerik ise başarılı sayılır.
"""
import filecmp
import os
import shutil
import sys


def push(src, dst):
    if os.path.exists(dst):
        return 0 if filecmp.cmp(src, dst, shallow=False) else 1
    os.makedirs(os.path.dirname(dst) or ".", exist_ok=True)
    tmp = dst + ".tmp"
    shutil.copyfile(src, tmp)
    with open(tmp, "r+b") as f:   # Windows: salt okunur dosyada fsync çalışmaz
        os.fsync(f.fileno())
    os.replace(tmp, dst)
    return 0


def pull(src, dst):
    if not os.path.exists(src):
        return 1   # arşivde yok: PostgreSQL kurtarmanın sonuna geldiğini anlar
    shutil.copyfile(src, dst)
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[1] not in ("push", "pull"):
        sys.exit("kullanım: wal_archive.py push|pull KAYNAK HEDEF")
    sys.exit((push if sys.argv[1] == "push" else pull)(sys.argv[2], sys.argv[3]))
