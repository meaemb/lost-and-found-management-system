-- Proof of concept: data isolation between two organizations (PostgreSQL RLS).
-- Run in an EMPTY TEST database as the postgres superuser. All data is fictional.
-- It recreates the schema "poc" on every run. The last query shows the results.

DROP SCHEMA IF EXISTS poc CASCADE;
CREATE SCHEMA poc;
SET search_path = poc;

-- The application role: not a superuser and not a table owner, so RLS applies to it.
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'poc_app') THEN
    CREATE ROLE poc_app NOLOGIN;
  END IF;
END $$;

CREATE TABLE memberships (user_id int, organization_id int);
-- Public fields: everyone can search them.
CREATE TABLE found_items (id int PRIMARY KEY, organization_id int NOT NULL, title text);
-- Secret details: only staff of the owning organization.
CREATE TABLE found_item_private (item_id int PRIMARY KEY REFERENCES found_items, details text);

INSERT INTO memberships VALUES (1, 100), (2, 200);   -- user 1 works in A, user 2 in B
INSERT INTO found_items VALUES (10, 100, 'Black backpack'), (20, 200, 'Silver phone');
INSERT INTO found_item_private VALUES (10, 'Red keychain inside'), (20, 'Crack on the back');

-- Is the current user staff of this organization?
-- The application sets app.user_id after sign-in.
CREATE FUNCTION is_staff(org int) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM poc.memberships
                 WHERE user_id = nullif(current_setting('app.user_id', true), '')::int
                   AND organization_id = org)
$$;

ALTER TABLE found_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE found_item_private ENABLE ROW LEVEL SECURITY;

CREATE POLICY public_read ON found_items FOR SELECT USING (true);
CREATE POLICY staff_update ON found_items FOR UPDATE
  USING (is_staff(organization_id)) WITH CHECK (is_staff(organization_id));
CREATE POLICY staff_only ON found_item_private
  USING (EXISTS (SELECT 1 FROM found_items f
                 WHERE f.id = item_id AND is_staff(f.organization_id)));

CREATE TABLE results (test text, expected int, actual int);
GRANT USAGE ON SCHEMA poc TO poc_app;
GRANT SELECT ON memberships, found_items, found_item_private TO poc_app;
GRANT UPDATE ON found_items, found_item_private TO poc_app;
GRANT INSERT ON results TO poc_app;

SET ROLE poc_app;

-- Employee of organization A
SELECT set_config('app.user_id', '1', false);
INSERT INTO results SELECT 'PoC-01 A reads own secret details', 1,
  count(*) FROM found_item_private WHERE item_id = 10;
INSERT INTO results SELECT 'PoC-02a A reads B secret details', 0,
  count(*) FROM found_item_private WHERE item_id = 20;
WITH u AS (UPDATE found_item_private SET details = 'changed' WHERE item_id = 20 RETURNING 1)
INSERT INTO results SELECT 'PoC-02b A updates B secret details', 0, count(*) FROM u;
WITH u AS (UPDATE found_items SET title = 'changed' WHERE id = 20 RETURNING 1)
INSERT INTO results SELECT 'PoC-02c A updates B item', 0, count(*) FROM u;

-- General user (not staff anywhere)
SELECT set_config('app.user_id', '3', false);
INSERT INTO results SELECT 'PoC-03a public search sees both organizations', 2,
  count(*) FROM found_items;
INSERT INTO results SELECT 'PoC-03b public user sees no secret details', 0,
  count(*) FROM found_item_private;

RESET ROLE;

SELECT test, expected, actual,
       CASE WHEN expected = actual THEN 'PASS' ELSE 'FAIL' END AS result
FROM results ORDER BY test; 
