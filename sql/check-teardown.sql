-- Run on A and B after a successful "teardown --purge", before emptying B.
-- Four true values confirm removal of these objects, not the contents of A.
-- A slot name is unique across the cluster. A slot in another database also
-- prevents this pair from starting. Do not drop it to satisfy this check.
SELECT pg_catalog.to_regnamespace('pgduet') IS NULL AS no_schema,
       NOT EXISTS (SELECT 1 FROM pg_catalog.pg_subscription
                   WHERE subdbid = (SELECT oid FROM pg_catalog.pg_database
                                    WHERE datname = pg_catalog.current_database())
                     AND subname = 'pgduet_sub') AS no_subscription,
       NOT EXISTS (SELECT 1 FROM pg_catalog.pg_publication
                   WHERE pubname IN ('pgduet_pub', 'pgduet_pub_meta')) AS no_publications,
       NOT EXISTS (SELECT 1 FROM pg_catalog.pg_replication_slots
                   WHERE slot_name = 'pgduet_sub') AS no_slot;
