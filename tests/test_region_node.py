"""NFR-06, DR-22: bölge düğümü. Kazakistan kullanıcısının kişisel verisi ayrı veritabanında tutulur.

Demo veritabanının bir kopyası (merkez) ve boş bir bölge veritabanı (düğüm) açılır, scripts/region_node.py ile KZ
düğümü bağlanır. Denetlenenler:
    · bağlamadan önce yazılmış KZ verisi düğüme taşınır; merkezde yalnız işaret kalır, değer aynen okunur
    · yeni KZ kaydı (kayıt olma, vergi no, KYC belgesi) merkezde ciphertext bırakmaz; TR kaydı merkezde kalır
    · uygulamanın okuma fonksiyonları (iletişim adresi, vergi no, veri sahibi dökümü) düğümden okur
    · değer değişince ve satır silinince düğümdeki eski değer silinir; geri alınan işlem düğümde artık bırakmaz
    · düğüme ulaşılamazsa okuma MG064 ile durur (veri boş görünmez)
    · Suudi Arabistan düğümü yalnız e-belge yüklerini kapsar; SA kullanıcısının adresi merkezde kalır
    · Türkiye düğümü: alış KDV'si satırının tedarikçi vergi no'su hesaba değil yargı çevresine bağlıdır (515);
      yalnız eklemeye açık tablonun eski satırları taşınmaz, düğüm bağlandıktan sonra yazılanlar düğüme gider
Kopyalar sonunda silinir. Demo veritabanına bağlı sunucu kapalı olmalıdır (kopya şablondan açılır).

    python tests/test_region_node.py
"""
import os
import sys

import psycopg
from psycopg import sql

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import pg_backup as pg  # noqa: E402
import region_node  # noqa: E402
from app.config import settings  # noqa: E402

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

CENTRAL = f"magfi_merkez_{os.getpid()}"
NODE_KZ = f"magfi_bolge_kz_{os.getpid()}"
NODE_SA = f"magfi_bolge_sa_{os.getpid()}"
NODE_TR = f"magfi_bolge_tr_{os.getpid()}"
MARK = b"MGNODE|"
ok = total = 0


def check(name, cond, detail=""):
    global ok, total
    total += 1
    ok += bool(cond)
    print(f"  {'OK   ' if cond else 'HATA '} {name}{'' if cond else f'  → {detail}'}", flush=True)


def conn(db):
    c = psycopg.connect(host=settings.db_host, port=settings.db_port, dbname=db, user=settings.db_admin_user,
                        password=settings.db_admin_password, autocommit=True)
    if db == CENTRAL:
        c.execute("SELECT set_config('search_path', 'magfi, public', false), set_config('magfi.audit_key', %s, false), "
                  "set_config('magfi.data_key', %s, false)", (settings.audit_key, settings.data_key))
    return c


def one(c, q, *a):
    r = c.execute(q, a).fetchone()
    return r[0] if r else None


def vault(db):
    with conn(db) as n:
        return one(n, "SELECT count(*) FROM regional_vault")


def register(c, country, name):
    acc = one(c, "SELECT fn_register_user('COMMUNITY_OWNER', %s, 'Parola-12345', %s, %s, 'B2C', %s)",
              name, name.title(), country, f"{name}@ornek.kz")
    one(c, "SELECT fn_tax_id_record(%s, %s, 'TEST', 'VALID', NULL)", acc, f"{country}-990011223344")
    return acc


with pg.connect("postgres", autocommit=True) as c:
    c.execute(sql.SQL("CREATE DATABASE {} TEMPLATE {}").format(sql.Identifier(CENTRAL), sql.Identifier(settings.db_name)))

try:
    with conn(CENTRAL) as c:
        print("Düğüm bağlanmadan önce")
        old_kz = register(c, "KZ", "almaty_eski")
        old_cp = one(c, "SELECT contact_point_id FROM contact_point WHERE crm_account_id = %s", old_kz)
        before = one(c, "SELECT fn_contact_address(%s)", old_cp)
        raw = one(c, "SELECT address_enc FROM contact_point WHERE contact_point_id = %s", old_cp)
        check("KZ kaydı düğüm yokken merkezde şifreli durur", raw is not None and not bytes(raw).startswith(MARK))

    print("\nKZ düğümü bağlanıyor")
    region_node.main(["--region", "KZ", "--db", CENTRAL, "--node-db", NODE_KZ])
    with conn(CENTRAL) as c:
        raw = bytes(one(c, "SELECT address_enc FROM contact_point WHERE contact_point_id = %s", old_cp))
        check("önceki KZ verisi düğüme taşındı: merkezde yalnız işaret", raw.startswith(MARK + b"KZ|"), raw[:40])
        check("taşınan değer aynen okunur (fn_contact_address)", one(c, "SELECT fn_contact_address(%s)", old_cp) == before)
        moved = vault(NODE_KZ)
        check(f"düğümde {moved} değer var (iletişim adresi + vergi no)", moved >= 2, moved)

        kz_scope = [r[0] for r in c.execute("SELECT table_name FROM region_node_scope WHERE region_code = 'KZ' ORDER BY 1")]
        check("KZ kapsamı bütün kişisel veri tablolarını alır (tax_line dahil)", "tax_line" in kz_scope, kz_scope)

        print("\nYeni kayıtlar")
        kz = register(c, "KZ", "astana_yeni")
        tr = register(c, "TR", "ankara_yeni")
        cols = ["full_name_enc", "tax_number_enc", "address_enc", "birth_date_enc", "registration_no_enc"]
        kz_row = c.execute(sql.SQL("SELECT {} FROM crm_account WHERE crm_account_id = %s").format(
            sql.SQL(", ").join(map(sql.Identifier, cols))), (kz,)).fetchone()
        leaked = [col for col, v in zip(cols, kz_row) if v is not None and not bytes(v).startswith(MARK)]
        check("yeni KZ hesabının kişisel sütunlarında merkezde ciphertext yok", not leaked and kz_row[1] is not None, leaked)
        kz_cp = one(c, "SELECT contact_point_id FROM contact_point WHERE crm_account_id = %s", kz)
        check("KZ iletişim adresi düğümden okunur", one(c, "SELECT fn_contact_address(%s)", kz_cp) == "astana_yeni@ornek.kz")
        check("KZ vergi no düğümden okunur (fn_tax_number)", one(c, "SELECT fn_tax_number(%s)", kz) == "KZ990011223344")
        tr_tax = bytes(one(c, "SELECT tax_number_enc FROM crm_account WHERE crm_account_id = %s", tr))
        check("TR hesabı merkezde kalır (işaret yok)", not tr_tax.startswith(MARK))
        c.execute("SELECT set_config('magfi.actor_id', %s, false)", (str(kz),))
        doc = one(c, "SELECT fn_kyc_upload(%s, 'IDENTITY', 'kimlik.pdf', 'application/pdf', %s)", kz, b"%PDF-1.4 test")
        k = bytes(one(c, "SELECT content_enc FROM kyc_document WHERE kyc_document_id = %s", doc))
        back = one(c, "SELECT pgp_sym_decrypt_bytea(fn_pii(content_enc), fn_data_key()) FROM kyc_document WHERE kyc_document_id = %s", doc)
        check("KZ KYC belgesi düğümde, içerik aynen okunur", k.startswith(MARK) and bytes(back) == b"%PDF-1.4 test")
        exp = one(c, "SELECT fn_dsr_export(%s)", kz)
        check("veri sahibi dökümü düğümdeki veriyi içerir (fn_dsr_export)",
              "astana_yeni@ornek.kz" in str(exp) and "KZ990011223344" in str(exp), str(exp)[:200])

        print("\nDeğişiklik, silme, geri alma")
        n0 = vault(NODE_KZ)
        c.execute("UPDATE contact_point SET address_enc = pgp_sym_encrypt('yeni@ornek.kz', fn_data_key()) WHERE contact_point_id = %s", (kz_cp,))
        check("değer değişince düğümdeki eski değer silinir", vault(NODE_KZ) == n0, (n0, vault(NODE_KZ)))
        check("yeni değer okunur", one(c, "SELECT fn_contact_address(%s)", kz_cp) == "yeni@ornek.kz")
        c.execute("DELETE FROM contact_point WHERE contact_point_id = %s", (kz_cp,))
        check("satır silinince düğümdeki değer de silinir", vault(NODE_KZ) == n0 - 1, (n0, vault(NODE_KZ)))
        with c.transaction(force_rollback=True):
            c.execute("INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash) VALUES (%s, 'EMAIL', pgp_sym_encrypt('x@ornek.kz', fn_data_key()), repeat('b', 64))", (kz,))
            inside = vault(NODE_KZ)   # ayrı bağlantı: onaylanmamış uzak satırı görmez
        check("geri alınan işlem düğümde artık bırakmaz", vault(NODE_KZ) == n0 - 1 and inside == n0 - 1, (inside, vault(NODE_KZ)))

        print("\nDüğüme ulaşılamıyor")
        c.execute("ALTER SERVER magfi_node_kz OPTIONS (SET port '1')")
        c.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = %s AND pid <> pg_backend_pid()", (NODE_KZ,))
        err = None
        try:
            c.execute("SELECT fn_tax_number(%s)", (kz,))
        except psycopg.Error as e:
            err = e.sqlstate
        check("okuma MG064 ile durur, boş değer dönmez", err == "MG064", err)
        c.execute(sql.SQL("ALTER SERVER magfi_node_kz OPTIONS (SET port {})").format(sql.Literal(one(c, "SHOW port"))))
        c.execute("DISCARD ALL")
        c.execute("SELECT set_config('search_path', 'magfi, public', false), set_config('magfi.data_key', %s, false)", (settings.data_key,))
        check("düğüm dönünce okuma sürer", one(c, "SELECT fn_tax_number(%s)", kz) == "KZ990011223344")

    print("\nSA düğümü (yalnız e-belge yükleri)")
    region_node.main(["--region", "SA", "--db", CENTRAL, "--node-db", NODE_SA])
    with conn(CENTRAL) as c:
        scope = [r[0] for r in c.execute("SELECT table_name FROM region_node_scope WHERE region_code = 'SA'")]
        check("SA kapsamı yalnız external_compliance_queue", scope == ["external_compliance_queue"], scope)
        sa = register(c, "SA", "riyadh_yeni")
        sa_tax = bytes(one(c, "SELECT tax_number_enc FROM crm_account WHERE crm_account_id = %s", sa))
        check("SA kullanıcısının vergi no'su merkezde (kapsam dışı)", not sa_tax.startswith(MARK))
        q = one(c, """INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region)
                      VALUES ('ZATCA', 'INVOICE', 1, repeat('a', 64), pgp_sym_encrypt('<Invoice/>', fn_data_key()), 'SA') RETURNING queue_id""")
        p = bytes(one(c, "SELECT payload_enc FROM external_compliance_queue WHERE queue_id = %s", q))
        check("SA e-fatura yükü SA düğümünde", p.startswith(MARK + b"SA|") and vault(NODE_SA) == 1, p[:30])
        check("yük aynen okunur",
              one(c, "SELECT pgp_sym_decrypt(fn_pii(payload_enc), fn_data_key()) FROM external_compliance_queue WHERE queue_id = %s", q) == "<Invoice/>")

    print("\nTR düğümü (alış KDV'si: hesaba bağlı olmayan satır, 515)")
    region_node.main(["--region", "TR", "--db", CENTRAL, "--node-db", NODE_TR, "--tables", "tax_line"])
    with conn(CENTRAL) as c:
        fin = one(c, "SELECT min(crm_account_id) FROM crm_account WHERE role = 'FINANCE'")
        before = vault(NODE_TR)
        check("yalnız eklemeye açık tablonun eski satırları taşınmadı (MG005 geçmişi korur)", before == 0, before)
        txn = one(c, """SELECT fn_input_vat_record('TEST', 'bolge-1', 1000, 'TRY', TRUE, TRUE, 'BUSINESS_USE',
                               'INV-BOLGE-1', fn_entity_today(fn_default_entity()), '1234567890', %s)""", fin)
        enc = bytes(one(c, "SELECT supplier_tax_no_enc FROM tax_line WHERE transaction_id = %s", txn))
        check("alış KDV'sinin tedarikçi vergi no'su TR düğümünde (merkezde yalnız işaret)",
              enc.startswith(MARK + b"TR|"), enc[:30])
        check("düğüme bir değer yazıldı", vault(NODE_TR) == 1, vault(NODE_TR))
        check("değer aynen okunur (v_input_vat)",
              one(c, "SELECT supplier_tax_no FROM v_input_vat WHERE transaction_id = %s", txn) == "1234567890")
finally:
    with pg.connect("postgres", autocommit=True) as c:
        for db in (CENTRAL, NODE_KZ, NODE_SA, NODE_TR):
            c.execute(sql.SQL("DROP DATABASE IF EXISTS {} WITH (FORCE)").format(sql.Identifier(db)))

print(f"\n{ok}/{total} kontrol geçti")
sys.exit(0 if ok == total else 1)
