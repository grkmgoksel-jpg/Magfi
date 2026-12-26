-- pgbench işlemi: rastgele bir reklamveren cüzdanından kampanyaya 0,01 USD harcar (NFR-03, NFR-08). tests/test_pgbench.py çalıştırır.
\set i random(1, :n)
SELECT wallet_id, campaign_id, actor_id FROM pgbench_spend WHERE id = :i \gset
SELECT fn_wallet_spend('PGBENCH', gen_random_uuid()::text, :wallet_id, :campaign_id, 0.01, :actor_id);
