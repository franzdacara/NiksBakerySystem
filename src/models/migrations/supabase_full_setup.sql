-- =====================================================================
-- NiksBakerySystem - COMPLETE DATABASE SETUP (single file)
-- Developed by Nikko Dacara
--
-- Paste this whole file into Supabase > SQL Editor > New query > Run.
--
-- * This is the ONLY SQL file the project needs.
-- * Safe to re-run: it never drops tables or deletes data.
-- =====================================================================


-- =====================================================================
-- 0. CHOOSE YOUR ADMIN PASSWORD  <-- the ONLY line you need to edit
--    This becomes the password of the 'admin' login (full admin dashboard).
-- =====================================================================
SELECT set_config('app.admin_password', 'CHANGE-ME-before-running', false);


-- Stops the script before anything is created if you forgot to change it.
-- (Not needed on a re-run once the 'admin' login already exists.)
DO $$
DECLARE
    admin_exists BOOLEAN := FALSE;
BEGIN
    IF to_regclass('public.users') IS NOT NULL THEN
        EXECUTE 'SELECT EXISTS (SELECT 1 FROM public.users WHERE username = ''admin'')' INTO admin_exists;
    END IF;
    IF NOT admin_exists AND current_setting('app.admin_password') LIKE 'CHANGE-ME%' THEN
        RAISE EXCEPTION 'Edit the admin password on the set_config line at the top of this file, then run again.';
    END IF;
END $$;


-- =====================================================================
-- 1. ITEMS (product catalog)
--    The app fills this automatically from constants.ts on first load.
-- =====================================================================
CREATE TABLE IF NOT EXISTS items (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name VARCHAR(150) NOT NULL,
    category VARCHAR(50) NOT NULL,
    unit VARCHAR(30) NOT NULL DEFAULT 'pc',
    cost_price DECIMAL(10,2) NOT NULL DEFAULT 0,
    selling_price DECIMAL(10,2) NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ DEFAULT NOW()
);


-- =====================================================================
-- 2. USERS (logins) + ROLES
--    role 'admin' -> Admin Dashboard. role 'staff' -> Point of Sale.
-- =====================================================================
CREATE TABLE IF NOT EXISTS users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    username VARCHAR(50) UNIQUE NOT NULL,
    password VARCHAR(100) NOT NULL,
    display_name VARCHAR(100) NOT NULL,
    is_active BOOLEAN DEFAULT true,
    role VARCHAR(20) NOT NULL DEFAULT 'staff',
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- (for databases that already had a users table without roles)
ALTER TABLE users ADD COLUMN IF NOT EXISTS role VARCHAR(20) NOT NULL DEFAULT 'staff';
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_role_check;
ALTER TABLE users ADD CONSTRAINT users_role_check CHECK (role IN ('admin', 'staff'));

CREATE INDEX IF NOT EXISTS idx_users_username ON users(username);

-- ---- Password encryption (bcrypt) --------------------------------------
-- Passwords are NEVER stored as typed. A trigger hashes anything written to
-- users.password (from this script, the Table Editor, or SQL), so you can
-- keep typing plain passwords when adding a user and they are hashed
-- automatically. A bcrypt hash can't be turned back into the password.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

CREATE OR REPLACE FUNCTION hash_user_password() RETURNS TRIGGER AS $$
BEGIN
    -- Already a bcrypt hash (e.g. an unrelated edit to the row)? leave it alone.
    IF NEW.password !~ '^\$2[aby]\$[0-9]{2}\$' THEN
        NEW.password := crypt(NEW.password, gen_salt('bf', 10));
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, extensions;

DROP TRIGGER IF EXISTS trg_hash_user_password ON users;
CREATE TRIGGER trg_hash_user_password
    BEFORE INSERT OR UPDATE OF password ON users
    FOR EACH ROW EXECUTE FUNCTION hash_user_password();

-- Hash any passwords that were saved as plain text before this ran.
UPDATE users SET password = password WHERE password !~ '^\$2[aby]\$[0-9]{2}\$';

-- ---- Login sessions live in the database -------------------------------
-- Logging in creates a row here. The browser keeps ONLY the random token
-- (so it knows which session is its own); who you are, your role and whether
-- the session is still valid are all decided here. Logging out deletes the
-- row, and deactivating a user (is_active = false) ends their session too.
CREATE TABLE IF NOT EXISTS app_sessions (
    token UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_seen TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    expires_at TIMESTAMPTZ NOT NULL DEFAULT NOW() + INTERVAL '30 days'
);
CREATE INDEX IF NOT EXISTS idx_app_sessions_user ON app_sessions(user_id);

-- ---- Login check happens INSIDE the database --------------------------
-- The browser sends the typed username + password to this function and gets
-- back only id / username / display name / role / session token. It never
-- receives (or can read) any password or hash. Username matching ignores
-- capital letters.
DROP FUNCTION IF EXISTS login_user(TEXT, TEXT);
CREATE FUNCTION login_user(p_username TEXT, p_password TEXT)
RETURNS TABLE (id UUID, username VARCHAR, display_name VARCHAR, role VARCHAR, token UUID)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
#variable_conflict use_column
DECLARE
    u users%ROWTYPE;
    new_token UUID;
BEGIN
    SELECT * INTO u
      FROM users
     WHERE lower(users.username) = lower(btrim(p_username))
       AND users.is_active
       AND users.password = crypt(p_password, users.password)
     LIMIT 1;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    DELETE FROM app_sessions WHERE expires_at < NOW();   -- tidy up old sessions
    INSERT INTO app_sessions (user_id) VALUES (u.id) RETURNING app_sessions.token INTO new_token;

    RETURN QUERY SELECT u.id, u.username, u.display_name, u.role, new_token;
END;
$$;

-- Page reload: is this saved token still a valid session? Who is it?
CREATE OR REPLACE FUNCTION resume_session(p_token UUID)
RETURNS TABLE (id UUID, username VARCHAR, display_name VARCHAR, role VARCHAR)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
#variable_conflict use_column
BEGIN
    UPDATE app_sessions SET last_seen = NOW() WHERE app_sessions.token = p_token AND expires_at > NOW();

    RETURN QUERY
        SELECT u.id, u.username, u.display_name, u.role
          FROM app_sessions s
          JOIN users u ON u.id = s.user_id
         WHERE s.token = p_token
           AND s.expires_at > NOW()
           AND u.is_active;
END;
$$;

-- Log out: delete the session.
CREATE OR REPLACE FUNCTION logout_session(p_token UUID)
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
    DELETE FROM app_sessions WHERE token = p_token;
$$;

-- Lock users + sessions away from the public key; only the functions above may touch them.
-- (You still manage users in the dashboard Table Editor / SQL Editor.)
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        REVOKE ALL ON TABLE users FROM anon, authenticated;
        REVOKE ALL ON TABLE app_sessions FROM anon, authenticated;
        REVOKE ALL ON FUNCTION login_user(TEXT, TEXT) FROM PUBLIC;
        REVOKE ALL ON FUNCTION resume_session(UUID) FROM PUBLIC;
        REVOKE ALL ON FUNCTION logout_session(UUID) FROM PUBLIC;
        GRANT EXECUTE ON FUNCTION login_user(TEXT, TEXT) TO anon, authenticated;
        GRANT EXECUTE ON FUNCTION resume_session(UUID) TO anon, authenticated;
        GRANT EXECUTE ON FUNCTION logout_session(UUID) TO anon, authenticated;
    END IF;
END $$;

-- ---- Starter accounts (passwords are hashed by the trigger above) ------
INSERT INTO users (username, password, display_name, role) VALUES
    ('nikkoStaff', '****', 'nikko', 'staff'),
    ('nikkoAdmin', '****', 'nikko', 'admin')
ON CONFLICT (username) DO NOTHING;

-- Admin login. Re-running never overwrites an existing admin's password.
INSERT INTO users (username, password, display_name, role)
VALUES ('admin', current_setting('app.admin_password'), 'Admin', 'admin')
ON CONFLICT (username) DO UPDATE SET role = 'admin';


-- =====================================================================
-- 3. SHIFTS, STOCK, PRODUCTION, SALES, DISCHARGES, REPORTS
-- =====================================================================

-- Work sessions
CREATE TABLE IF NOT EXISTS shifts (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id VARCHAR(50),
    user_display_name VARCHAR(100),
    status VARCHAR(20) NOT NULL DEFAULT 'OPEN',
    start_time TIMESTAMPTZ DEFAULT NOW(),
    end_time TIMESTAMPTZ,
    opening_cash DECIMAL(10,2) DEFAULT 0,
    closing_cash DECIMAL(10,2),
    inventory_start JSONB NOT NULL DEFAULT '{}'::jsonb,   -- stock counts when the shift began  {item_id: qty}
    inventory_end   JSONB NOT NULL DEFAULT '{}'::jsonb,   -- verified ending counts            {item_id: qty}
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- (for databases whose shifts table was created before these columns existed)
ALTER TABLE shifts ADD COLUMN IF NOT EXISTS inventory_start JSONB NOT NULL DEFAULT '{}'::jsonb;
ALTER TABLE shifts ADD COLUMN IF NOT EXISTS inventory_end   JSONB NOT NULL DEFAULT '{}'::jsonb;

-- Running stock - the source of truth for "stock remaining"
CREATE TABLE IF NOT EXISTS global_inventory (
    item_id UUID PRIMARY KEY REFERENCES items(id) ON DELETE CASCADE,
    quantity INTEGER NOT NULL DEFAULT 0,
    updated_at TIMESTAMPTZ DEFAULT NOW()
);

-- Production history
CREATE TABLE IF NOT EXISTS productions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    item_id UUID NOT NULL REFERENCES items(id) ON DELETE CASCADE,
    quantity INTEGER NOT NULL,
    user_id VARCHAR(50),
    user_display_name VARCHAR(100),
    shift_id UUID REFERENCES shifts(id) ON DELETE SET NULL,
    timestamp TIMESTAMPTZ DEFAULT NOW()
);

-- Sales (read by the admin dashboard across ALL shifts)
CREATE TABLE IF NOT EXISTS sales (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    shift_id UUID NOT NULL REFERENCES shifts(id) ON DELETE CASCADE,
    item_id UUID NOT NULL REFERENCES items(id) ON DELETE CASCADE,
    quantity INTEGER NOT NULL,
    unit_price DECIMAL(10,2),
    timestamp TIMESTAMPTZ DEFAULT NOW()
);

-- BO (back office) / waste
CREATE TABLE IF NOT EXISTS discharges (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    shift_id UUID NOT NULL REFERENCES shifts(id) ON DELETE CASCADE,
    item_id UUID NOT NULL REFERENCES items(id) ON DELETE CASCADE,
    quantity INTEGER NOT NULL,
    reason VARCHAR(50),
    notes TEXT,
    timestamp TIMESTAMPTZ DEFAULT NOW()
);

-- End-of-shift snapshots
CREATE TABLE IF NOT EXISTS shift_reports (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    shift_id UUID REFERENCES shifts(id) ON DELETE SET NULL,
    user_id VARCHAR(50),
    user_display_name VARCHAR(100),
    start_time TIMESTAMPTZ,
    end_time TIMESTAMPTZ,
    opening_cash DECIMAL(10,2),
    closing_cash DECIMAL(10,2),
    inventory_start JSONB,
    inventory_end JSONB,
    total_production INTEGER DEFAULT 0,
    total_sales DECIMAL(10,2) DEFAULT 0,
    total_sold_qty INTEGER DEFAULT 0,
    total_discharges INTEGER DEFAULT 0,
    created_at TIMESTAMPTZ DEFAULT NOW()
);


-- =====================================================================
-- 4. ROW LEVEL SECURITY - ON for every table
--    The public (anon) key is visible to anyone who opens the site, so it
--    must not be enough to read or change data on its own.
--
--    The app signs in with login_user() above, not Supabase Auth, so after
--    login the browser sends its session token in an "x-session-token"
--    header on every request (src/lib/supabase.ts). Each policy below lets
--    a request through only when that token belongs to a live session of an
--    active user. No token / expired / logged out / deactivated -> no rows.
--
--    users and app_sessions get RLS with NO policies: nobody can reach them
--    through the API; only the login functions above (SECURITY DEFINER) can.
-- =====================================================================

-- Lives outside "public" so the API can't call it directly; policies can.
CREATE SCHEMA IF NOT EXISTS private;

CREATE OR REPLACE FUNCTION private.has_valid_session() RETURNS BOOLEAN
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
    raw TEXT := NULLIF(current_setting('request.headers', true), '')::json ->> 'x-session-token';
BEGIN
    IF raw IS NULL OR raw !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RETURN FALSE;
    END IF;
    RETURN EXISTS (
        SELECT 1
          FROM app_sessions s
          JOIN users u ON u.id = s.user_id
         WHERE s.token = raw::uuid
           AND s.expires_at > NOW()
           AND u.is_active
    );
END;
$$;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        REVOKE ALL ON FUNCTION private.has_valid_session() FROM PUBLIC;
        GRANT USAGE ON SCHEMA private TO anon, authenticated;
        GRANT EXECUTE ON FUNCTION private.has_valid_session() TO anon, authenticated;
    END IF;
END $$;

ALTER TABLE items            ENABLE ROW LEVEL SECURITY;
ALTER TABLE users            ENABLE ROW LEVEL SECURITY;   -- no policies: API locked out
ALTER TABLE app_sessions     ENABLE ROW LEVEL SECURITY;   -- no policies: API locked out
ALTER TABLE shifts           ENABLE ROW LEVEL SECURITY;
ALTER TABLE global_inventory ENABLE ROW LEVEL SECURITY;
ALTER TABLE productions      ENABLE ROW LEVEL SECURITY;
ALTER TABLE sales            ENABLE ROW LEVEL SECURITY;
ALTER TABLE discharges       ENABLE ROW LEVEL SECURITY;
ALTER TABLE shift_reports    ENABLE ROW LEVEL SECURITY;

-- Staff and admin both use every screen (incl. Items Library), so any
-- signed-in session gets full access. "(SELECT ...)" makes Postgres check
-- the session once per request instead of once per row.
DROP POLICY IF EXISTS "Signed-in app users" ON items;
CREATE POLICY "Signed-in app users" ON items FOR ALL
    USING ((SELECT private.has_valid_session())) WITH CHECK ((SELECT private.has_valid_session()));

DROP POLICY IF EXISTS "Signed-in app users" ON shifts;
CREATE POLICY "Signed-in app users" ON shifts FOR ALL
    USING ((SELECT private.has_valid_session())) WITH CHECK ((SELECT private.has_valid_session()));

DROP POLICY IF EXISTS "Signed-in app users" ON global_inventory;
CREATE POLICY "Signed-in app users" ON global_inventory FOR ALL
    USING ((SELECT private.has_valid_session())) WITH CHECK ((SELECT private.has_valid_session()));

DROP POLICY IF EXISTS "Signed-in app users" ON productions;
CREATE POLICY "Signed-in app users" ON productions FOR ALL
    USING ((SELECT private.has_valid_session())) WITH CHECK ((SELECT private.has_valid_session()));

DROP POLICY IF EXISTS "Signed-in app users" ON sales;
CREATE POLICY "Signed-in app users" ON sales FOR ALL
    USING ((SELECT private.has_valid_session())) WITH CHECK ((SELECT private.has_valid_session()));

DROP POLICY IF EXISTS "Signed-in app users" ON discharges;
CREATE POLICY "Signed-in app users" ON discharges FOR ALL
    USING ((SELECT private.has_valid_session())) WITH CHECK ((SELECT private.has_valid_session()));

DROP POLICY IF EXISTS "Signed-in app users" ON shift_reports;
CREATE POLICY "Signed-in app users" ON shift_reports FOR ALL
    USING ((SELECT private.has_valid_session())) WITH CHECK ((SELECT private.has_valid_session()));


-- =====================================================================
-- 5. AUTOMATIC STOCK TRACKING
--    Production adds stock; sales and discharges remove it. Unlike the
--    old triggers, editing or deleting an entry also corrects the stock,
--    so correcting a sale or production count can't skew the numbers.
-- =====================================================================

-- Adds p_delta (may be negative) to an item's stock, never below zero.
CREATE OR REPLACE FUNCTION adjust_global_inventory(p_item UUID, p_delta INTEGER)
RETURNS void AS $$
BEGIN
    UPDATE global_inventory
       SET quantity = GREATEST(0, quantity + p_delta),
           updated_at = NOW()
     WHERE item_id = p_item;

    -- First time this item gets stock: create its row (only if the item still exists,
    -- so deleting an item never trips over its own cascade).
    IF NOT FOUND AND p_delta > 0 AND EXISTS (SELECT 1 FROM items WHERE id = p_item) THEN
        INSERT INTO global_inventory (item_id, quantity, updated_at)
        VALUES (p_item, p_delta, NOW())
        ON CONFLICT (item_id) DO UPDATE
            SET quantity = GREATEST(0, global_inventory.quantity + p_delta), updated_at = NOW();
    END IF;
END;
$$ LANGUAGE plpgsql SET search_path = public;

-- Production: stock goes UP by the quantity
CREATE OR REPLACE FUNCTION trg_production_inventory() RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM adjust_global_inventory(NEW.item_id, NEW.quantity);
    ELSIF TG_OP = 'DELETE' THEN
        PERFORM adjust_global_inventory(OLD.item_id, -OLD.quantity);
    ELSIF OLD.item_id = NEW.item_id THEN
        -- one net change, so the "never below zero" floor can't distort an edit
        PERFORM adjust_global_inventory(NEW.item_id, NEW.quantity - OLD.quantity);
    ELSE
        PERFORM adjust_global_inventory(OLD.item_id, -OLD.quantity);
        PERFORM adjust_global_inventory(NEW.item_id,  NEW.quantity);
    END IF;
    RETURN COALESCE(NEW, OLD);
END;
$$ LANGUAGE plpgsql SET search_path = public;

-- Sales and discharges: stock goes DOWN by the quantity
CREATE OR REPLACE FUNCTION trg_outflow_inventory() RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM adjust_global_inventory(NEW.item_id, -NEW.quantity);
    ELSIF TG_OP = 'DELETE' THEN
        PERFORM adjust_global_inventory(OLD.item_id, OLD.quantity);
    ELSIF OLD.item_id = NEW.item_id THEN
        PERFORM adjust_global_inventory(NEW.item_id, OLD.quantity - NEW.quantity);
    ELSE
        PERFORM adjust_global_inventory(OLD.item_id,  OLD.quantity);
        PERFORM adjust_global_inventory(NEW.item_id, -NEW.quantity);
    END IF;
    RETURN COALESCE(NEW, OLD);
END;
$$ LANGUAGE plpgsql SET search_path = public;

-- Remove the old insert-only triggers if an earlier setup created them
DROP TRIGGER IF EXISTS trigger_production_update_inventory ON productions;
DROP TRIGGER IF EXISTS trigger_sale_update_inventory ON sales;
DROP TRIGGER IF EXISTS trigger_discharge_update_inventory ON discharges;

DROP TRIGGER IF EXISTS trg_production_inventory ON productions;
CREATE TRIGGER trg_production_inventory
    AFTER INSERT OR UPDATE OR DELETE ON productions
    FOR EACH ROW EXECUTE FUNCTION trg_production_inventory();

DROP TRIGGER IF EXISTS trg_sales_inventory ON sales;
CREATE TRIGGER trg_sales_inventory
    AFTER INSERT OR UPDATE OR DELETE ON sales
    FOR EACH ROW EXECUTE FUNCTION trg_outflow_inventory();

DROP TRIGGER IF EXISTS trg_discharges_inventory ON discharges;
CREATE TRIGGER trg_discharges_inventory
    AFTER INSERT OR UPDATE OR DELETE ON discharges
    FOR EACH ROW EXECUTE FUNCTION trg_outflow_inventory();

-- Give every existing item a stock row (starts at 0)
INSERT INTO global_inventory (item_id, quantity)
SELECT id, 0 FROM items
ON CONFLICT (item_id) DO NOTHING;


-- =====================================================================
-- 6. INDEXES
-- =====================================================================
CREATE INDEX IF NOT EXISTS idx_productions_item_id   ON productions(item_id);
CREATE INDEX IF NOT EXISTS idx_productions_shift_id  ON productions(shift_id);
CREATE INDEX IF NOT EXISTS idx_sales_shift_id        ON sales(shift_id);
CREATE INDEX IF NOT EXISTS idx_sales_item_id         ON sales(item_id);
CREATE INDEX IF NOT EXISTS idx_sales_timestamp       ON sales(timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_discharges_shift_id   ON discharges(shift_id);
CREATE INDEX IF NOT EXISTS idx_shift_reports_end_time ON shift_reports(end_time DESC);


-- =====================================================================
-- 7. ACTIVITY LOGS (who did what, and when)
--    Each module's "Activity log" panel reads this table. The app adds one
--    row per action: production added / edited / deleted, sale completed or
--    corrected, BO recorded, item added / edited, ending counts entered,
--    shift started / ended, report downloaded, ...
--
--    WHO and WHEN are stamped here in the database from the session token,
--    so a browser can't write an entry in someone else's name or backdate
--    it. Entries can be added and read through the app, never changed or
--    deleted (no UPDATE / DELETE policy).
--
--    Already ran this file before? You can paste just this section.
-- =====================================================================
CREATE TABLE IF NOT EXISTS activity_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    module VARCHAR(20) NOT NULL,                  -- sales | production | items | inventory | discharge | shift
    action VARCHAR(20) NOT NULL,                  -- add | edit | delete | sale | correct | start | end | ...
    description TEXT NOT NULL,                    -- plain-language summary shown in the log
    details JSONB NOT NULL DEFAULT '{}'::jsonb,   -- extra facts: before/after values, order lines, notes
    item_id UUID,                                 -- no foreign key: the log outlives deleted items
    shift_id UUID,
    user_id UUID,
    username VARCHAR(50),
    user_display_name VARCHAR(100),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_activity_logs_created        ON activity_logs(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_activity_logs_module_created ON activity_logs(module, created_at DESC);

CREATE SCHEMA IF NOT EXISTS private;

-- Fills in the signed-in user and the server time on every new entry.
CREATE OR REPLACE FUNCTION private.stamp_activity_log() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    raw TEXT := NULLIF(current_setting('request.headers', true), '')::json ->> 'x-session-token';
    u users%ROWTYPE;
BEGIN
    IF raw ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        SELECT us.* INTO u
          FROM app_sessions s
          JOIN users us ON us.id = s.user_id
         WHERE s.token = raw::uuid
           AND s.expires_at > NOW()
           AND us.is_active;
        IF FOUND THEN
            NEW.user_id           := u.id;
            NEW.username          := u.username;
            NEW.user_display_name := u.display_name;
            NEW.created_at        := NOW();
        END IF;
    END IF;
    -- No session (e.g. typed into the SQL Editor): keep what was given.
    -- Requests through the app without a valid session are refused by RLS below.
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.stamp_activity_log() FROM PUBLIC;

DROP TRIGGER IF EXISTS trg_stamp_activity_log ON activity_logs;
CREATE TRIGGER trg_stamp_activity_log
    BEFORE INSERT ON activity_logs
    FOR EACH ROW EXECUTE FUNCTION private.stamp_activity_log();

ALTER TABLE activity_logs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Signed-in app users read" ON activity_logs;
CREATE POLICY "Signed-in app users read" ON activity_logs FOR SELECT
    USING ((SELECT private.has_valid_session()));

DROP POLICY IF EXISTS "Signed-in app users add" ON activity_logs;
CREATE POLICY "Signed-in app users add" ON activity_logs FOR INSERT
    WITH CHECK ((SELECT private.has_valid_session()));

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        REVOKE ALL ON TABLE activity_logs FROM anon, authenticated;
        GRANT SELECT, INSERT ON TABLE activity_logs TO anon, authenticated;
    END IF;
END $$;


-- =====================================================================
-- 8. ONLY THE PERSON WHO STARTED A SHIFT CAN END IT
--    Anyone signed in can work in the open shift (sales, production, BO),
--    but closing it and entering its ending counts are reserved for the
--    user who started it (shifts.user_id holds their username). An admin
--    may still do it for them, e.g. if they went home without ending it.
--    The app shows a warning / error first; this is the safety net for
--    out-of-date screens and other devices.
--
--    Already ran this file before? You can paste just this section.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS private;

CREATE OR REPLACE FUNCTION private.guard_shift_owner() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    raw TEXT := NULLIF(current_setting('request.headers', true), '')::json ->> 'x-session-token';
    me users%ROWTYPE;
BEGIN
    -- Only closing the shift and changing its ending counts are guarded,
    -- and only for shifts whose starter is known.
    IF OLD.user_id IS NULL
       OR (NEW.status IS NOT DISTINCT FROM OLD.status
           AND NEW.inventory_end IS NOT DISTINCT FROM OLD.inventory_end) THEN
        RETURN NEW;
    END IF;

    -- No app session (e.g. the SQL Editor): allowed. App requests without a
    -- live session never get this far - RLS refuses them.
    IF raw IS NULL OR raw !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RETURN NEW;
    END IF;
    SELECT us.* INTO me
      FROM app_sessions s
      JOIN users us ON us.id = s.user_id
     WHERE s.token = raw::uuid
       AND s.expires_at > NOW()
       AND us.is_active;
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    IF me.username = OLD.user_id OR me.role = 'admin' THEN
        RETURN NEW;
    END IF;

    RAISE EXCEPTION 'This shift was started by %. Only they (or an admin) can end it or change its ending counts.',
        COALESCE(OLD.user_display_name, OLD.user_id);
END;
$$;
REVOKE ALL ON FUNCTION private.guard_shift_owner() FROM PUBLIC;

DROP TRIGGER IF EXISTS trg_guard_shift_owner ON shifts;
CREATE TRIGGER trg_guard_shift_owner
    BEFORE UPDATE ON shifts
    FOR EACH ROW EXECUTE FUNCTION private.guard_shift_owner();
