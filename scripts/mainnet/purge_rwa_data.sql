-- purge_rwa_data.sql
--
-- One-off for bootstrapping the MAINNET database from a BASENET dump.
--
-- Run it once, right after restoring a basenet dump into the mainnet database
-- and BEFORE the mainnet app starts. It removes every row of network-specific
-- (RWA / Equiteez) data and keeps the schema — tables, hypertables, continuous
-- aggregates and their policies — so RWA can be enabled on mainnet later
-- without a migration.
--
-- Kept untouched (network-independent CoinGecko data):
--   sources, tokens, token_prices (+ aggregates), exchanges, token_tickers,
--   backfill_state rows of source 'coingecko'.
--
-- NEVER run this against the basenet database: it is irreversible there.
--
-- Usage:
--   psql -v ON_ERROR_STOP=1 -h <host> -U <user> -d <db> -f purge_rwa_data.sql
--
-- The whole purge is one transaction: it either fully applies or not at all.

\set ON_ERROR_STOP on

BEGIN;

-- Guard: every rwa_* / equiteez_* table must be listed below. A migration that
-- adds a new one after this script was written would otherwise leave basenet
-- rows behind silently.
DO $$
DECLARE
    known text[] := ARRAY[
        'rwa_pairs', 'rwa_launches',
        'rwa_quote_prices',
        'rwa_market_snapshots', 'rwa_market_observations',
        'rwa_allowlist_versions',
        'rwa_valuation_current', 'rwa_supply_observations', 'rwa_valuation_points',
        'rwa_valuation_backfill', 'rwa_valuation_backfill_results', 'rwa_valuation_attempts',
        'equiteez_allowlist', 'equiteez_recovery_applied'
    ];
    unknown text;
BEGIN
    SELECT string_agg(tablename, ', ' ORDER BY tablename) INTO unknown
    FROM pg_tables
    WHERE schemaname = 'public'
      AND (tablename LIKE 'rwa\_%' OR tablename LIKE 'equiteez\_%')
      AND tablename <> ALL (known);
    IF unknown IS NOT NULL THEN
        RAISE EXCEPTION 'purge_rwa_data: unlisted RWA tables found (%): add them to this script first', unknown;
    END IF;
END $$;

-- One statement so the foreign keys between these tables are satisfied.
TRUNCATE TABLE
    rwa_quote_prices,
    rwa_market_snapshots,
    rwa_market_observations,
    rwa_valuation_backfill_results,
    rwa_valuation_backfill,
    rwa_valuation_attempts,
    rwa_valuation_points,
    rwa_supply_observations,
    rwa_valuation_current,
    rwa_allowlist_versions,
    rwa_launches,
    rwa_pairs,
    equiteez_allowlist,
    equiteez_recovery_applied
RESTART IDENTITY;

-- Continuous aggregates keep their own materialized rows; truncating the raw
-- hypertable does not clear them.
DO $$
DECLARE
    c record;
BEGIN
    FOR c IN
        SELECT view_schema, view_name
        FROM timescaledb_information.continuous_aggregates
        WHERE view_schema = 'public' AND view_name LIKE 'rwa\_%'
        ORDER BY view_name
    LOOP
        -- TimescaleDB forbids truncating the materialization hypertable directly.
        EXECUTE format('TRUNCATE TABLE %I.%I', c.view_schema, c.view_name);
        RAISE NOTICE 'purge_rwa_data: cleared continuous aggregate %', c.view_name;
    END LOOP;
END $$;

-- Equiteez backfill cursors point at basenet orderbook ids.
DELETE FROM backfill_state WHERE source_code = 'equiteez';

-- Report what stays. Tokens other than mvrk/usdt are reported, not deleted.
DO $$
DECLARE
    extra text;
    n bigint;
BEGIN
    SELECT string_agg(symbol, ', ' ORDER BY symbol) INTO extra
    FROM tokens WHERE symbol NOT IN ('mvrk', 'usdt');
    IF extra IS NOT NULL THEN
        RAISE WARNING 'purge_rwa_data: tokens other than mvrk/usdt are present and were kept: %', extra;
    END IF;
    SELECT count(*) INTO n FROM token_prices;
    RAISE NOTICE 'purge_rwa_data: token_prices rows kept: %', n;
    SELECT count(*) INTO n FROM token_tickers;
    RAISE NOTICE 'purge_rwa_data: token_tickers rows kept: %', n;
END $$;

COMMIT;
