
ALTER TABLE ae.user ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader_writer ON ae.user;
CREATE POLICY reader_writer ON ae.user
  USING (
    name = current_user_name()
    OR current_user_name() in (
      select * from ae.organization_admins
    )
    -- TODO: this only for USING, not for CHECK?
    OR current_user = 'anon'
  );

-- The write policies had USING (true): DELETE only checks USING, so every
-- writer could delete every organisation's rows, and change them as far as
-- the WITH CHECK of the new row allowed. USING now carries the same
-- condition as WITH CHECK. Reading stays open to all roles through a
-- separate SELECT policy: the data is open data, and a logged-in user must
-- see what an anonymous one sees.

ALTER TABLE ae.organization ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.organization;
DROP POLICY IF EXISTS writer ON ae.organization;
-- an organisation admin may also create organisations, which the row based
-- USING alone would forbid - hence the broader WITH CHECK
CREATE POLICY writer ON ae.organization
  USING (id IN (SELECT * FROM ae.organizations_currentuser_is_orgadmin))
  WITH CHECK (current_user_name() IN (SELECT * FROM ae.organization_admins));
CREATE POLICY reader ON ae.organization FOR SELECT USING (true);

ALTER TABLE ae.taxonomy ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.taxonomy;
DROP POLICY IF EXISTS updater ON ae.taxonomy;
DROP POLICY IF EXISTS writer ON ae.taxonomy;
CREATE POLICY writer ON ae.taxonomy
  USING (
    (organization_id IS NULL AND current_user_name() IN (SELECT * FROM ae.taxonomy_writers))
    OR organization_id IN (SELECT * FROM ae.organizations_currentuser_is_taxonomywriter)
  )
  WITH CHECK (
    (organization_id IS NULL AND current_user_name() IN (SELECT * FROM ae.taxonomy_writers))
    OR organization_id IN (SELECT * FROM ae.organizations_currentuser_is_taxonomywriter)
  );
CREATE POLICY reader ON ae.taxonomy FOR SELECT USING (true);

ALTER TABLE ae.object ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.object;
DROP POLICY IF EXISTS updater ON ae.object;
CREATE POLICY updater ON ae.object
  USING (taxonomy_id IN (SELECT * FROM ae.current_user_writable_taxonomies))
  WITH CHECK (taxonomy_id IN (SELECT * FROM ae.current_user_writable_taxonomies));
CREATE POLICY reader ON ae.object FOR SELECT USING (true);

ALTER TABLE ae.synonym ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.synonym;
DROP POLICY IF EXISTS writer ON ae.synonym;
CREATE POLICY writer ON ae.synonym
  USING (current_user_name() IN (SELECT * FROM ae.taxonomy_writers))
  WITH CHECK (current_user_name() IN (SELECT * FROM ae.taxonomy_writers));
CREATE POLICY reader ON ae.synonym FOR SELECT USING (true);

ALTER TABLE ae.property_collection ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.property_collection;
DROP POLICY IF EXISTS updater ON ae.property_collection;
DROP POLICY IF EXISTS writer ON ae.property_collection;
CREATE POLICY writer ON ae.property_collection
  USING (
    (organization_id IS NULL AND current_user_name() IN (SELECT * FROM ae.collection_writers))
    OR organization_id IN (SELECT * FROM ae.organizations_currentuser_is_collectionwriter)
  )
  WITH CHECK (
    (organization_id IS NULL AND current_user_name() IN (SELECT * FROM ae.collection_writers))
    OR organization_id IN (SELECT * FROM ae.organizations_currentuser_is_collectionwriter)
  );
CREATE POLICY reader ON ae.property_collection FOR SELECT USING (true);

ALTER TABLE ae.property_collection_object ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.property_collection_object;
DROP POLICY IF EXISTS updater ON ae.property_collection_object;
CREATE POLICY updater ON ae.property_collection_object
  USING (property_collection_id IN (SELECT * FROM ae.current_user_writable_collections))
  WITH CHECK (property_collection_id IN (SELECT * FROM ae.current_user_writable_collections));
CREATE POLICY reader ON ae.property_collection_object FOR SELECT USING (true);

ALTER TABLE ae.relation ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.relation;
DROP POLICY IF EXISTS updater ON ae.relation;
CREATE POLICY updater ON ae.relation
  USING (property_collection_id IN (SELECT * FROM ae.current_user_writable_collections))
  WITH CHECK (property_collection_id IN (SELECT * FROM ae.current_user_writable_collections));
CREATE POLICY reader ON ae.relation FOR SELECT USING (true);

ALTER TABLE ae.role ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.role;
DROP POLICY IF EXISTS writer ON ae.role;
CREATE POLICY writer ON ae.role
  USING (current_user_name() IN (SELECT * FROM ae.organization_admins))
  WITH CHECK (current_user_name() IN (SELECT * FROM ae.organization_admins));
CREATE POLICY reader ON ae.role FOR SELECT USING (true);

ALTER TABLE ae.organization_user ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reader ON ae.organization_user;
DROP POLICY IF EXISTS updater ON ae.organization_user;
CREATE POLICY updater ON ae.organization_user
  USING (organization_id IN (SELECT * FROM ae.organizations_currentuser_is_orgadmin))
  WITH CHECK (organization_id IN (SELECT * FROM ae.organizations_currentuser_is_orgadmin));
CREATE POLICY reader ON ae.organization_user FOR SELECT USING (true);

-- the write policies consult these views; a barrier keeps caller supplied
-- filters from being evaluated ahead of the view's own condition
ALTER VIEW ae.taxonomy_writers SET (security_barrier = true);
ALTER VIEW ae.collection_writers SET (security_barrier = true);
ALTER VIEW ae.organization_admins SET (security_barrier = true);
ALTER VIEW ae.organizations_currentuser_is_taxonomywriter SET (security_barrier = true);
ALTER VIEW ae.organizations_currentuser_is_collectionwriter SET (security_barrier = true);
ALTER VIEW ae.organizations_currentuser_is_orgadmin SET (security_barrier = true);
ALTER VIEW ae.current_user_writable_taxonomies SET (security_barrier = true);
ALTER VIEW ae.current_user_writable_collections SET (security_barrier = true);
