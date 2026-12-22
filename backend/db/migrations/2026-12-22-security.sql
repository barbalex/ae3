-- Security hardening (2026-12-22).
--
-- Apply manually, as postgres, on every stack (CLAUDE.md "Deploying the
-- backend"):
--   docker exec -i ae_db psql -U postgres -d ae -v ON_ERROR_STOP=1 < backend/db/migrations/2026-12-22-security.sql
-- then recreate the postgrest container - it must connect as "authenticator"
-- (backend/.env.example), not as postgres - and run the regression check:
--   docker exec -i ae_db psql -U postgres -d ae -v ON_ERROR_STOP=1 < backend/db/tests/security_check.sql
--
-- Everything runs in one transaction. Secrets (role passwords, the jwt
-- secret) are deliberately NOT part of this file: rotate them with
-- backend/rotate-secrets.sh after applying this.
--
-- What this changes:
--  1. sql injection. export_all, prop_values_function and
--     prop_values_filtered_function assembled statements from caller
--     supplied text (table names, filter comparators, sort direction,
--     property names). Identifiers now come from a whitelist or are quoted
--     with format(%I), operators from a fixed list.
--  2. login. ae.login is security definer (so anonymous callers need no
--     access to the password column any more), counts failed attempts per
--     user name, and new passwords are hashed with bcrypt cost 12 (was 6).
--  3. ae.user. Anonymous callers and writers could read every password hash
--     and database role. Anonymous callers can now read only id, name and
--     email; the own name/email/password stay changeable, organisation admins
--     keep managing users. The logged-in roles keep reading the whole row
--     until a frontend that names its columns is deployed (section 3 below),
--     then 2026-12-22-security.user-columns.sql closes that too.
--  4. row level security. The writer policies had USING (true), so any
--     writer could change and delete rows of every organisation (DELETE
--     only checks USING). Reading stays open to every role - the data is
--     open data and a logged-in user must see what an anonymous one sees.
--     Changing and deleting is now limited to the own organisation.
--  5. privileges. anon loses pg_authid and the two delete rpcs; PUBLIC
--     loses execute on functions and create on schema public; the writer
--     roles lose truncate/trigger and every write access to the
--     maintenance tables tree_category, pco_of_object, rco_of_object.
--     Objects created later are not exposed through the api until granted
--     explicitly (src/sql/grantRoles.sql).
BEGIN;

-- ============================================================ helpers
-- not exposed by postgrest (schema auth is not in PGRST_DB_SCHEMAS)
CREATE OR REPLACE FUNCTION auth.assert_identifier(p_value text, p_allowed text[])
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  IF p_value IS NULL OR NOT (p_value = ANY (p_allowed)) THEN
    RAISE EXCEPTION 'invalid identifier: %', coalesce(p_value, '<null>')
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN p_value;
END;
$$;

-- the comparison operators the export ui offers (src/components/Export/
-- ChooseColumn/Filter/ComparatorSelect.tsx)
CREATE OR REPLACE FUNCTION auth.export_comparator(p_value text)
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  v text := coalesce(upper(nullif(btrim(p_value), '')), '=');
BEGIN
  IF v NOT IN ('=', '<>', '!=', '>', '>=', '<', '<=', 'LIKE', 'ILIKE') THEN
    RAISE EXCEPTION 'invalid comparator: %', coalesce(p_value, '<null>')
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN v;
END;
$$;

CREATE OR REPLACE FUNCTION auth.export_direction(p_value text)
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  v text := coalesce(upper(nullif(btrim(p_value), '')), 'ASC');
BEGIN
  IF v NOT IN ('ASC', 'DESC') THEN
    RAISE EXCEPTION 'invalid sort direction: %', coalesce(p_value, '<null>')
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN v;
END;
$$;

-- ============================================================ 1. sql injection
-- only the three combinations the export filter uses (Value.tsx files in
-- src/components/Export): object/taxonomy_id/taxonomy,
-- property_collection_object/property_collection_id/property_collection and
-- relation/property_collection_id/property_collection
CREATE OR REPLACE FUNCTION ae.prop_values_function(table_name text, prop_name text, pc_field_name text, pc_table_name text, pc_name text)
  RETURNS SETOF ae.prop_value
  LANGUAGE plpgsql STABLE
AS $$
DECLARE
  t text := format('%I', auth.assert_identifier(table_name, ARRAY['object', 'property_collection_object', 'relation']));
  pc text := format('%I', auth.assert_identifier(pc_table_name, ARRAY['property_collection', 'taxonomy']));
  f text := format('%I', auth.assert_identifier(pc_field_name, ARRAY['property_collection_id', 'taxonomy_id']));
  sql text := format(
    'SELECT DISTINCT properties->>%1$L AS value FROM ae.%2$s INNER JOIN ae.%3$s ON ae.%2$s.%4$s = ae.%3$s.id WHERE ae.%3$s.name = %5$L ORDER BY value',
    prop_name, t, pc, f, pc_name);
BEGIN
  RETURN QUERY EXECUTE sql;
END;
$$;

CREATE OR REPLACE FUNCTION ae.prop_values_filtered_function(table_name text, prop_name text, pc_field_name text, pc_table_name text, pc_name text, prop_value text)
  RETURNS SETOF ae.prop_value
  LANGUAGE plpgsql STABLE
AS $$
DECLARE
  t text := format('%I', auth.assert_identifier(table_name, ARRAY['object', 'property_collection_object', 'relation']));
  pc text := format('%I', auth.assert_identifier(pc_table_name, ARRAY['property_collection', 'taxonomy']));
  f text := format('%I', auth.assert_identifier(pc_field_name, ARRAY['property_collection_id', 'taxonomy_id']));
  sql text := format(
    'SELECT DISTINCT properties->>%1$L AS value FROM ae.%2$s INNER JOIN ae.%3$s ON ae.%2$s.%4$s = ae.%3$s.id WHERE ae.%3$s.name = %5$L and ae.%2$s.properties->>%1$L like %6$L ORDER BY value',
    prop_name, t, pc, f, pc_name, '%' || prop_value || '%');
BEGIN
  RETURN QUERY EXECUTE sql;
END;
$$;

CREATE OR REPLACE FUNCTION ae.export_all(typ text, taxonomies text[], tax_fields tax_field[], tax_filters tax_filter[], pco_filters pco_filter[], pco_properties pco_property[], rco_filters rco_filter[], rco_properties rco_property[], use_synonyms boolean, count integer, object_ids uuid[], sort_field sort_field)
 RETURNS ae.export_data
 LANGUAGE plpgsql
AS $function$
DECLARE
  taxonomy text;
  rows_sql text;
  count_sql text;
  count_count_sql text;
  row_count integer;
  sql text;
  sql2 text;
  taxfilter tax_filter;
  taxfield tax_field;
  pcofilter pco_filter;
  rcofilter rco_filter;
  pc_of_pco_filters text;
  pcs_of_pco_filters text[] :=(
    SELECT
      ARRAY ( SELECT DISTINCT
          _row.pcname
        FROM
          unnest(pco_filters) AS _row(comparator,
            pname,
            pcname,
            value)));
  pcs_of_rco_filters text[] :=(
    SELECT
      ARRAY ( SELECT DISTINCT
          _row.pcname
        FROM
          unnest(rco_filters) AS _row(comparator,
            pname,
            pcname,
            value)));
  pc_of_rco_filters text;
  name text;
  pc_name text;
  pc_name2 text;
  pco_name text;
  pcoo_name text;
  pco_name2 text;
  rco_name text;
  rco_name2 text;
  pcoproperty pco_property;
  rcoproperty rco_property;
  tmprow record;
  tmprow2 record;
  object record;
  fieldname text;
  tablename text;
  taxfield_sql text;
  taxfield_sql2 text;
  object_id uuid;
  return_query text;
  return_data ae.export_data;
  return_data_json jsonb;
  orderby_sql_in_insert text;
  orderby_sql_in_select text;
  rco_properties_non_beziehungspartner rco_property[] :=(
    SELECT
      ARRAY (
        SELECT
          _row
        FROM
          unnest(rco_properties) AS _row(pname,
            pcname,
            relationtype)
        WHERE
          pname != 'Beziehungspartner'));
  rco_properties_beziehungspartner_of_this_pc_bp rco_property[];
BEGIN
  -- RAISE EXCEPTION 'rco_properties_non_beziehungspartner: %, rco_properties: %:', rco_properties_non_beziehungspartner, rco_properties;
  -- create table
  DROP TABLE IF EXISTS _tmp;
  CREATE TEMPORARY TABLE _tmp(
    id uuid PRIMARY KEY
  ) ON COMMIT DROP;
  DROP TABLE IF EXISTS _tmp_count;
  CREATE TEMPORARY TABLE _tmp_count(
    id uuid PRIMARY KEY
  ) ON COMMIT DROP;
  -- insert object_ids
  FOREACH taxonomy IN ARRAY taxonomies LOOP
    -- select
    rows_sql := 'INSERT INTO _tmp (id) select object.id from ae.object object';
    count_sql := 'INSERT INTO _tmp_count (id) select object.id from ae.object object';
    -- join
    sql := ' inner join ae.taxonomy tax on tax.id = object.taxonomy_id';
    rows_sql := rows_sql || sql;
    count_sql := count_sql || sql;
    -- join to filter by pcos
    IF cardinality(pcs_of_pco_filters) > 0 THEN
      FOREACH pc_of_pco_filters IN ARRAY pcs_of_pco_filters LOOP
        name := ae.remove_bad_chars(pc_of_pco_filters);
        pc_name := 'pc_' || name;
        pco_name := 'pco_' || name;
        pcoo_name := 'pcoo_' || name;
        IF use_synonyms = TRUE THEN
          -- if synonyms are used, filter pcos via pco_of_object
          sql := format(' INNER JOIN ae.pco_of_object %4$I ON %4$I.object_id = object.id
                          INNER JOIN ae.property_collection_object %1$I ON %1$I.id = %4$I.pco_id
                          INNER JOIN ae.property_collection %2$I ON %2$I.id = %1$I.property_collection_id and %2$I.name = %3$L', pco_name, pc_name, pc_of_pco_filters, pcoo_name);
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        ELSE
          -- filter directly by property_collection_object
          sql := format(' INNER JOIN ae.property_collection_object %1$I ON %1$I.object_id = object.id
                          INNER JOIN ae.property_collection %2$I ON %2$I.id = %1$I.property_collection_id and %2$I.name = %3$L', pco_name, pc_name, pc_of_pco_filters);
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        END IF;
      END LOOP;
    END IF;
    -- if sorted, left join to pco if not already joined due to filtering
    IF sort_field IS NOT NULL THEN
      CASE sort_field.tname
      WHEN 'property_collection_object' THEN
        -- only join if not already joined due to filtering
        IF cardinality(pcs_of_pco_filters) = 0 THEN
            name := ae.remove_bad_chars(sort_field.pcname); pc_name := 'pc_' || name; pco_name := 'pco_' || name; pcoo_name := 'pcoo_' || name; IF use_synonyms = TRUE THEN
                sql := format(' LEFT JOIN ae.pco_of_object %3$I ON %3$I.object_id = object.id
                          INNER JOIN ae.property_collection_object %1$I ON %1$I.id = %3$I.pco_id
                          INNER JOIN ae.property_collection %2$I ON %2$I.id = %1$I.property_collection_id', pco_name, pc_name, pcoo_name); rows_sql := rows_sql || sql;
              ELSE
                sql := format(' LEFT JOIN ae.property_collection_object %1$I ON %1$I.object_id = object.id
                          INNER JOIN ae.property_collection %2$I ON %2$I.id = %1$I.property_collection_id', pco_name, pc_name); rows_sql := rows_sql || sql;
              END IF;
        END IF;
      WHEN 'relation' THEN
        -- only join if not already joined due to filtering
        IF cardinality(pcs_of_rco_filters) = 0 THEN
          name := ae.remove_bad_chars(sort_field.pcname);
          pc_name2 := 'rpc_' || name;
          rco_name := 'rco_' || name;
          IF use_synonyms = TRUE THEN
            sql := format(' INNER JOIN ae.rco_of_object rcoo ON rcoo.object_id = object.id
                          INNER JOIN ae.relation %1$I ON %1$I.id = rcoo.rco_id
                          INNER JOIN ae.property_collection %2$I ON %2$I.id = %1$I.property_collection_id', rco_name, pc_name2, sort_field.pcname);
            rows_sql := rows_sql || sql;
          ELSE
            -- filter directly by relation
            sql := format(' INNER JOIN ae.relation %1$I ON %1$I.object_id = object.id
                          INNER JOIN ae.property_collection %2$I ON %2$I.id = %1$I.property_collection_id', rco_name, pc_name2, sort_field.pcname);
            rows_sql := rows_sql || sql;
          END IF;
        END IF;
    ELSE
      -- no need to join, data is in object
      rows_sql := rows_sql || '';
      END CASE;
    END IF;
    -- join to filter by rcos
    IF cardinality(pcs_of_rco_filters) > 0 THEN
      FOREACH pc_of_rco_filters IN ARRAY pcs_of_rco_filters LOOP
        name := ae.remove_bad_chars(pc_of_rco_filters);
        pc_name2 := 'rpc_' || name;
        rco_name := 'rco_' || name;
        IF use_synonyms = TRUE THEN
          sql := format(' INNER JOIN ae.rco_of_object rcoo ON rcoo.object_id = object.id
                          INNER JOIN ae.relation %1$I ON %1$I.id = rcoo.rco_id
                          INNER JOIN ae.property_collection %2$I ON %2$I.id = %1$I.property_collection_id and %2$I.name = %3$L', rco_name, pc_name2, pc_of_rco_filters);
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        ELSE
          -- filter directly by relation
          sql := format(' INNER JOIN ae.relation %1$I ON %1$I.object_id = object.id
                          INNER JOIN ae.property_collection %2$I ON %2$I.id = %1$I.property_collection_id and %2$I.name = %3$L', rco_name, pc_name2, pc_of_rco_filters);
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        END IF;
      END LOOP;
    END IF;
    -- add where clauses
    -- for taxonomies
    sql := ' WHERE tax.name = ANY ($1)';
    rows_sql := rows_sql || sql;
    count_sql := count_sql || sql;
    IF typ = 'arten' THEN
      -- include only objects with Taxonomie ID (exclude objects added for hierarchy)
      sql := format(' AND object.properties->>%L is not null', 'Taxonomie ID');
      rows_sql := rows_sql || sql;
      count_sql := count_sql || sql;
    END IF;
    IF cardinality(tax_filters) > 0 THEN
      FOREACH taxfilter IN ARRAY tax_filters LOOP
        IF auth.export_comparator(taxfilter.comparator) IN ('ILIKE', 'LIKE') THEN
          sql := format(' AND object.properties->>%1$L %2$s %3$L', taxfilter.pname, auth.export_comparator(taxfilter.comparator), '%' || taxfilter.value || '%');
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        ELSE
          sql := format(' AND object.properties->>%1$L %2$s %3$L', taxfilter.pname, auth.export_comparator(taxfilter.comparator), taxfilter.value);
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        END IF;
      END LOOP;
    END IF;
    -- add where clauses for pco_filters
    IF cardinality(pco_filters) > 0 THEN
      FOREACH pcofilter IN ARRAY pco_filters LOOP
        pco_name2 := 'pco_' || ae.remove_bad_chars(pcofilter.pcname);
        IF auth.export_comparator(pcofilter.comparator) IN ('ILIKE', 'LIKE') THEN
          sql := format(' AND %1$I.properties->>%2$L %3$s %4$L', pco_name2, pcofilter.pname, auth.export_comparator(pcofilter.comparator), '%' || pcofilter.value || '%');
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        ELSE
          sql := format(' AND %1$I.properties->>%2$L %3$s %4$L', pco_name2, pcofilter.pname, auth.export_comparator(pcofilter.comparator), pcofilter.value);
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        END IF;
      END LOOP;
    END IF;
    -- add where clauses for rco_filters
    IF cardinality(rco_filters) > 0 THEN
      FOREACH rcofilter IN ARRAY rco_filters LOOP
        rco_name2 := 'rco_' || ae.remove_bad_chars(rcofilter.pcname);
        IF auth.export_comparator(rcofilter.comparator) IN ('ILIKE', 'LIKE') THEN
          sql := format(' AND %1$I.properties->>%2$L %3$s %4$L', rco_name2, rcofilter.pname, auth.export_comparator(rcofilter.comparator), '%' || rcofilter.value || '%');
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        ELSE
          sql := format(' AND %1$I.properties->>%2$L %3$s %4$L', rco_name2, rcofilter.pname, auth.export_comparator(rcofilter.comparator), rcofilter.value);
          rows_sql := rows_sql || sql;
          count_sql := count_sql || sql;
        END IF;
        sql := format(' AND %1$I.relation_type = %2$L', rco_name2, rcofilter.relationtype);
        rows_sql := rows_sql || sql;
        count_sql := count_sql || sql;
      END LOOP;
    END IF;
    --
    -- if object_ids were passed, only use them
    IF cardinality(object_ids) > 0 THEN
      sql := ' AND object.id = ANY ($2)';
      rows_sql := rows_sql || sql;
      count_sql := count_sql || sql;
    END IF;
    -- enable limiting for previews
    -- need to join to enable sorting before limiting
    IF sort_field IS NOT NULL THEN
      CASE sort_field.tname
      WHEN 'property_collection_object' THEN
        tablename := 'pco_' || ae.remove_bad_chars(sort_field.pcname); fieldname := substring(ae.remove_bad_chars(sort_field.pcname)
          FROM 1 FOR 20) || '__' || ae.remove_bad_chars(sort_field.pname);
      WHEN 'relation' THEN
        tablename := 'rco_' || ae.remove_bad_chars(sort_field.pcname); fieldname := substring(ae.remove_bad_chars(sort_field.pcname)
          FROM 1 FOR 20) || '__' || substring(ae.remove_bad_chars(sort_field.relationtype)
          FROM 1 FOR 20) || '__' || ae.remove_bad_chars(sort_field.pname);
      WHEN 'object' THEN
        tablename := 'object'; IF cardinality(taxonomies) > 1 THEN
            fieldname := 'taxonomie__' || ae.remove_bad_chars(sort_field.pname);
          ELSE
            fieldname := ae.remove_bad_chars(sort_field.pcname || '__' || sort_field.pname);
          END IF;
      END CASE;
      -- deal with fieldname length max 64
      orderby_sql_in_insert := format(' ORDER BY %1$I.properties->>%2$L %3$s NULLS LAST', tablename, sort_field.pname, auth.export_direction(sort_field.direction));
      orderby_sql_in_select := format(' ORDER BY %1$I %2$s NULLS LAST', fieldname, auth.export_direction(sort_field.direction));
      rows_sql := rows_sql || orderby_sql_in_insert;
    END IF;
    IF count > 0 THEN
      rows_sql := rows_sql || ' LIMIT ' || count;
    END IF;
    -- prevent duplicates
    sql := ' ON CONFLICT DO NOTHING';
    rows_sql := rows_sql || sql;
    count_sql := count_sql || sql;
    -- create _tmp with all object_ids
    -- RAISE EXCEPTION 'rows_sql: %:', rows_sql;
    EXECUTE rows_sql
    USING taxonomies, object_ids;
    EXECUTE count_sql
    USING taxonomies, object_ids;
    count_count_sql := 'SELECT count(*) FROM _tmp_count';
    EXECUTE count_count_sql INTO row_count;
  END LOOP;
    -- add tax_fields and insert values
    IF cardinality(tax_fields) > 0 THEN
      FOREACH taxfield IN ARRAY tax_fields LOOP
        -- several fieldnames exist in many taxonomies, so need not add taxonmy-name if multiple taxonomies are used
        -- if only one taxonomy is used, do add taxonomy-name
        IF cardinality(taxonomies) > 1 THEN
          fieldname := 'taxonomie__' || ae.remove_bad_chars(taxfield.pname);
        ELSE
          fieldname := ae.remove_bad_chars(taxonomies[1] || '__' || taxfield.pname);
        END IF;
        -- TODO: Error fetching data: $Spalte »ch_bafu_2001__trockenwiesen_und_weiden_von_nationaler_bedeutung« von Relation »_tmp« existiert bereits
        EXECUTE format('ALTER TABLE _tmp ADD COLUMN if not exists %I text', fieldname);
        EXECUTE format('UPDATE _tmp SET %1$I = (SELECT properties ->> %2$L FROM ae.object WHERE id = _tmp.id)', fieldname, taxfield.pname);
      END LOOP;
    END IF;
    -- add property fields as extra columns and insert values
    IF cardinality(pco_properties) > 0 THEN
      FOREACH pcoproperty IN ARRAY pco_properties LOOP
        fieldname := substring(ae.remove_bad_chars(pcoproperty.pcname)
          FROM 1 FOR 20) || '__' || ae.remove_bad_chars(pcoproperty.pname);
        EXECUTE format('ALTER TABLE _tmp ADD COLUMN if not exists %I text', fieldname);
        -- join for synonyms if used
        IF use_synonyms = TRUE THEN
          sql2 := format('
            UPDATE _tmp SET %1$I = (
            SELECT distinct on (pcoo.object_id) pco.properties ->> %2$L 
            FROM ae.pco_of_object pcoo
              INNER JOIN ae.property_collection_object pco on pco.id = pcoo.pco_id
              INNER JOIN ae.property_collection pc on pc.id = pco.property_collection_id and pc.name = %3$L
            WHERE 
              pcoo.object_id = _tmp.id)', fieldname, pcoproperty.pname, pcoproperty.pcname);
        ELSE
          sql2 := format('
            UPDATE _tmp SET %1$I = (
            SELECT properties ->> %2$L 
            FROM ae.property_collection_object pco 
            inner join ae.property_collection pc on pc.id = pco.property_collection_id and pc.name = %3$L
            WHERE pco.object_id = _tmp.id)', fieldname, pcoproperty.pname, pcoproperty.pcname);
        END IF;
        EXECUTE sql2;
      END LOOP;
    END IF;
    -- add rco-property fields and insert values
    IF cardinality(rco_properties) > 0 THEN
      FOREACH rcoproperty IN ARRAY rco_properties LOOP
        rco_properties_beziehungspartner_of_this_pc_bp :=(
          SELECT
            ARRAY (
              SELECT
                _row
              FROM
                unnest(rco_properties) AS _row(pname,
                  pcname,
                  relationtype)
              WHERE
                pname != 'Beziehungspartner'
                AND pcname = rcoproperty.pcname
                AND relationtype = rcoproperty.relationtype));
        -- field naming: pcname__relationtype__pname
        IF rcoproperty.pname = 'Beziehungspartner' AND cardinality(rco_properties_beziehungspartner_of_this_pc_bp) > 0 THEN
          -- skip this column
          CONTINUE;
        ELSE
          fieldname := substring(ae.remove_bad_chars(rcoproperty.pcname)
            FROM 1 FOR 20) || '__' || substring(ae.remove_bad_chars(rcoproperty.relationtype)
            FROM 1 FOR 20) || '__' || ae.remove_bad_chars(rcoproperty.pname);
        END IF;
        EXECUTE format('ALTER TABLE _tmp ADD COLUMN if not exists %I text', fieldname);
        -- join for synonyms if used
        IF use_synonyms = TRUE THEN
          IF rcoproperty.pname = 'Beziehungspartner' AND cardinality(rco_properties_beziehungspartner_of_this_pc_bp) = 0 THEN
            sql2 := format('
            UPDATE _tmp SET %1$I = (
              SELECT distinct
                string_agg(rel_object.name || '' ('' || rel_object.id || '')'', '' | '')
              FROM ae.rco_of_object rcoo
                INNER JOIN ae.relation rco on rco.id = rcoo.rco_id
                INNER JOIN ae.property_collection pc on pc.id = rco.property_collection_id and pc.name = %2$L
                INNER JOIN ae.object rel_object ON rel_object.id = rco.object_id_relation
              WHERE
                rco.object_id = _tmp.id
                AND rco.relation_type = %3$L 
              GROUP BY rco.object_id)', fieldname, rcoproperty.pcname, rcoproperty.relationtype);
          ELSE
            sql2 := format('
            UPDATE _tmp SET %1$I = (
              SELECT distinct
                string_agg(rel_object.name || '' ('' || rel_object.id || ''): '' || (rco.properties ->> %2$L), '' | '' ORDER BY (rco.properties ->> %2$L))
              FROM ae.rco_of_object rcoo
                INNER JOIN ae.relation rco on rco.id = rcoo.rco_id
                INNER JOIN ae.property_collection pc on pc.id = rco.property_collection_id and pc.name = %3$L
                INNER JOIN ae.object rel_object ON rel_object.id = rco.object_id_relation
              WHERE
                rco.object_id = _tmp.id
                AND rco.relation_type = %4$L 
              GROUP BY rco.object_id)', fieldname, rcoproperty.pname, rcoproperty.pcname, rcoproperty.relationtype);
          END IF;
        ELSE
          IF rcoproperty.pname = 'Beziehungspartner' AND cardinality(rco_properties_beziehungspartner_of_this_pc_bp) = 0 THEN
            sql2 := format(' UPDATE
              _tmp
            SET
              %1$I = (
                SELECT distinct
                  string_agg(rel_object.name || '' ('' || rel_object.id || '')'', '' | '')
                FROM ae.relation rco
                  INNER JOIN ae.property_collection pc ON pc.id = rco.property_collection_id
                  INNER JOIN ae.object rel_object ON rel_object.id = rco.object_id_relation
                WHERE
                  rco.object_id = _tmp.id
                  AND rco.relation_type = %3$L 
                  AND pc.name = %2$L 
                GROUP BY rco.object_id)', fieldname, rcoproperty.pcname, rcoproperty.relationtype);
          ELSE
            sql2 := format(' UPDATE
              _tmp
            SET
              %1$I = (
                SELECT distinct
                  string_agg(rel_object.name || '' ('' || rel_object.id || ''): '' || (rco.properties ->> %2$L), '' | '' ORDER BY (rco.properties ->> %2$L))
                FROM ae.relation rco
                  INNER JOIN ae.property_collection pc ON pc.id = rco.property_collection_id
                  INNER JOIN ae.object rel_object ON rel_object.id = rco.object_id_relation
                WHERE
                  rco.object_id = _tmp.id
                  AND rco.relation_type = %4$L 
                  AND pc.name = %3$L 
                GROUP BY rco.object_id)', fieldname, rcoproperty.pname, rcoproperty.pcname, rcoproperty.relationtype);
          END IF;
        END IF;
        EXECUTE sql2;
      END LOOP;
    END IF;
    -- RAISE EXCEPTION 'taxonomies: %, tax_fields: %, tax_filters: %, pco_filters: %, pcs_of_pco_filters: %, pco_properties: %, use_synonyms: %, count: %, object_ids: %, rows_sql: %, fieldname: %, taxfield_sql2: %', taxonomies, tax_fields, tax_filters, pco_filters, pcs_of_pco_filters, pco_properties, use_synonyms, count, object_ids, rows_sql, fieldname, taxfield_sql2;
    --RAISE EXCEPTION 'rows_sql: %:', rows_sql;
    return_data.id := gen_random_uuid()::uuid;
    return_data.count = row_count;
    -- need to sort again here
    IF orderby_sql_in_select IS NOT NULL THEN
      return_query := format('
      SELECT
        json_agg(ROW)
      FROM
        (select * from _tmp %s) ROW', orderby_sql_in_select);
    ELSE
      return_query := '
      SELECT
        json_agg(ROW)
      FROM
        _tmp ROW';
    END IF;
    EXECUTE return_query INTO return_data.export_data;
    RETURN return_data;
    DROP TABLE _tmp;
    DROP TABLE _tmp_count;
END
$function$;


-- ============================================================ 2. login
-- failed logins per user name. ae.login raises after recording a failure,
-- which rolls back everything the statement wrote - so the counter is
-- written through a connection of its own (dblink, unix socket, trust).
CREATE EXTENSION IF NOT EXISTS dblink;

CREATE TABLE IF NOT EXISTS auth.login_failure (
  username text PRIMARY KEY,
  fail_count integer NOT NULL DEFAULT 0,
  last_failure timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON auth.login_failure FROM PUBLIC;

CREATE OR REPLACE FUNCTION auth.record_login_failure(p_username text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth AS $$
BEGIN
  -- fails open: bookkeeping must never keep a user from logging in
  BEGIN
    PERFORM public.dblink_exec('dbname=ae user=postgres', format($sql$
      INSERT INTO auth.login_failure (username, fail_count, last_failure)
      VALUES (%L, 1, now())
      ON CONFLICT (username) DO UPDATE SET
        fail_count = CASE
          WHEN auth.login_failure.last_failure < now() - interval '10 minutes' THEN 1
          ELSE auth.login_failure.fail_count + 1 END,
        last_failure = now()$sql$, p_username));
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'could not record failed login for %: %', p_username, SQLERRM;
  END;
END;
$$;

-- bcrypt cost 12 instead of pgcrypto's default 6. Existing hashes stay
-- valid until the password changes.
CREATE OR REPLACE FUNCTION auth.encrypt_pass()
  RETURNS TRIGGER
  LANGUAGE plpgsql
AS $$
BEGIN
  IF tg_op = 'INSERT' OR NEW.pass IS DISTINCT FROM OLD.pass THEN
    NEW.pass = crypt(NEW.pass, gen_salt('bf', 12));
  END IF;
  RETURN new;
END;
$$;

-- security definer: reads the password column with the owner's rights, so
-- anon needs no select on it. The arguments are only ever used as values.
CREATE OR REPLACE FUNCTION ae.login(username text, pass text)
RETURNS auth.jwt_token
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $fn$
declare
  _role name;
  result auth.jwt_token;
  _failures integer;
  _last_failure timestamptz;
begin
  -- at most 10 wrong passwords per user name in 10 minutes. Further
  -- attempts fail without hashing until ten minutes have passed since the
  -- last counted failure, which also keeps the connection pool free.
  -- Trade-off: whoever keeps sending wrong passwords for one user name can
  -- keep that user from logging in (visible in the api access log).
  select lf.fail_count, lf.last_failure into _failures, _last_failure
  from auth.login_failure lf where lf.username = $1;
  if _failures >= 10 and _last_failure > now() - interval '10 minutes' then
    raise exception 'too many failed logins, please try again in a few minutes';
  end if;

  select auth.user_role($1, $2) into _role;
  if _role is null then
    perform auth.record_login_failure($1);
    raise invalid_password using message = 'invalid user or password';
  end if;

  delete from auth.login_failure lf where lf.username = $1;
  delete from auth.login_failure lf where lf.last_failure < now() - interval '1 day';

  select auth.sign(
      row_to_json(r), current_setting('app.jwt_secret')
    ) as token
    from (
      select
        _role as role,
        $1 as username,
        extract(epoch from (now() + interval '1 week'))::integer as exp,
        'postgraphile' as aud
    ) r
    into result;
  return (result.token,
    _role,
    $1,
    extract(epoch FROM (now() + interval '1 week')))::auth.jwt_token;
end;
$fn$;

-- ============================================================ 3. ae.user
-- id, name and email are public (the ui shows them to everyone), pass and
-- role are not. New users are created with an id only, hence insert (id).
REVOKE ALL ON ae.user FROM PUBLIC, anon, org_writer, org_admin;
GRANT SELECT (id, name, email) ON ae.user TO anon;
GRANT INSERT (id), UPDATE (name, email, pass), DELETE ON ae.user TO org_admin;
GRANT UPDATE (name, email, pass) ON ae.user TO org_writer;
-- Transitional, for the logged-in roles only: every frontend up to 3.2.28
-- counts the users with "GET /user?limit=0" without naming columns, and
-- postgREST then selects every column (its schema cache ignores column
-- privileges), which fails and crashes the navigation tree after login. Until
-- a frontend that names the columns is deployed (apiCount('/user?select=id')
-- in src/components/Tree/treeModel.ts), the logged-in roles keep reading the
-- whole row. Row level security confines a writer to the own row, so only
-- organisation admins can still read all hashes.
-- 2026-12-22-security.user-columns.sql ends this.
GRANT SELECT ON ae.user TO org_writer, org_admin;
-- rows in taxonomy, property_collection and organization reference users
GRANT REFERENCES (id) ON ae.user TO org_writer, org_admin;

-- ============================================================ 4. row level security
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

-- ============================================================ 5. privileges
-- postgrest connects as authenticator and switches to the role of the jwt
-- (or to anon), so authenticator must be able to become each of them
GRANT anon, org_writer, org_admin TO authenticator;

-- password hashes of the database roles
REVOKE SELECT ON TABLE pg_authid FROM anon;

-- maintenance tables, rebuilt by scripts (src/sql/setPcoOfObject.sql): the
-- api roles only read them
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON ae.tree_category, ae.pco_of_object, ae.rco_of_object FROM org_writer, org_admin;
GRANT SELECT ON ae.tree_category, ae.pco_of_object, ae.rco_of_object TO org_writer, org_admin;

-- not reachable through postgrest anyway, but there is no reason to hold them
REVOKE TRUNCATE, TRIGGER ON ALL TABLES IN SCHEMA ae FROM org_writer, org_admin;

-- functions: no implicit execute for PUBLIC. Anonymous callers get every
-- read-only rpc, writers and admins get all of them.
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA ae FROM PUBLIC;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA ae TO org_writer, org_admin;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA ae TO anon;
REVOKE EXECUTE ON FUNCTION ae.delete_pco_of_pc(uuid), ae.delete_rco_of_pc(uuid) FROM anon;
-- the trigger function of the error-report migration (2026-11-14), which is
-- not on every stack
DO $$
BEGIN
  IF to_regprocedure('ae.error_report_force_defaults()') IS NOT NULL THEN
    REVOKE EXECUTE ON FUNCTION ae.error_report_force_defaults() FROM anon;
  END IF;
END $$;

-- nobody creates objects in public
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

-- objects created later are not exposed until granted explicitly
-- (src/sql/grantRoles.sql)
ALTER DEFAULT PRIVILEGES IN SCHEMA ae REVOKE ALL ON TABLES FROM anon, org_writer, org_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA ae REVOKE ALL ON SEQUENCES FROM anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA ae REVOKE TRUNCATE, TRIGGER ON TABLES FROM org_writer, org_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA ae REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

NOTIFY pgrst, 'reload schema';

COMMIT;

-- outside the transaction: log every database login (docker logs ae_db).
-- Failed logins were the only trace of the attacks on the open port.
ALTER SYSTEM SET log_connections = on;
SELECT pg_reload_conf();
