-- Compatibility functions, run once when the cluster is initialised (start.sh).
-- All T-SQL databases live in one Postgres database, so once is enough.

-- Computed columns. Babelfish maps them to Postgres generated columns, which accept only IMMUTABLE
-- functions. T-SQL string concatenation ('+') goes through sys.babelfish_concat_wrapper*, which are STABLE,
-- so a column like  Name AS ltrim(first) + ' ' + ltrim(last)  was rejected ("generation expression is not
-- immutable"). The result depends only on the arguments, so IMMUTABLE is accurate; SQL Server NULL
-- semantics are unchanged.
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as f from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'sys' and p.proname like 'babelfish\_concat\_wrapper%' and p.provolatile <> 'i'
  loop
    execute 'alter function ' || r.f || ' immutable';
  end loop;
end $$;

-- BINARY_CHECKSUM(varbinary). Babelfish has no BINARY_CHECKSUM. Here: the first 4 bytes of SHA2_256 as int,
-- IMMUTABLE so it may stand in a computed column. The values differ from SQL Server's (its algorithm is not
-- documented); like there, a changed value almost always changes the checksum, so change detection works.
-- plpgsql, not sql: a sql function body is inlined and parsed in the caller's T-SQL dialect, where $1 is a
-- money literal.
create or replace function sys.binary_checksum(data sys.bbf_varbinary) returns int
language plpgsql immutable parallel safe as
$$ begin return cast(sys.substring(sys.hashbytes('SHA2_256'::sys.varchar, data), 1, 4) as int); end $$;
grant execute on function sys.binary_checksum(sys.bbf_varbinary) to public;

-- @@langid. Babelfish has no sys.langid(), and its sys.syslanguages lists locales, not SQL Server languages.
-- The session language is babelfishpg_tsql.language (session-language.patch stores it by name, like SQL
-- Server's @@language); the number is SQL Server's langid, so data keyed by langid keeps working.
-- One expression, no FROM: the planner inlines it, so  WHERE langid = @@langid  (or a view joining on it)
-- costs a GUC read per evaluation, not a function call. With session-langid.patch the number is kept in
-- the session (babelfishpg_tsql.langid, set together with the language) and the body only reads it;
-- without the patch (no such setting) a CASE maps the name. Both bodies parse in either dialect (an
-- inlined sql body is parsed in the caller's dialect).
create or replace function sys.langid() returns smallint
language sql stable parallel safe as $$ select (case lower(current_setting('babelfishpg_tsql.language'))
      when 'us_english' then 0 when 'deutsch' then 1 when 'français' then 2 when '日本語' then 3
      when 'dansk' then 4 when 'español' then 5 when 'italiano' then 6 when 'nederlands' then 7
      when 'norsk' then 8 when 'português' then 9 when 'suomi' then 10 when 'svenska' then 11
      when 'čeština' then 12 when 'magyar' then 13 when 'polski' then 14 when 'română' then 15
      when 'hrvatski' then 16 when 'slovenčina' then 17 when 'slovenski' then 18 when 'ελληνικά' then 19
      when 'български' then 20 when 'русский' then 21 when 'türkçe' then 22 when 'british' then 23
      when 'eesti' then 24 when 'latviešu' then 25 when 'lietuvių' then 26 when 'português (brasil)' then 27
      when '繁體中文' then 28 when '한국어' then 29 when '简体中文' then 30 when 'arabic' then 31
      when 'ไทย' then 32 when 'norsk (bokmål)' then 33 else 0 end)::smallint $$;
do $$
begin
  if current_setting('babelfishpg_tsql.langid', true) is not null then
    create or replace function sys.langid() returns smallint
    language sql stable parallel safe as 'select current_setting(''babelfishpg_tsql.langid'')::smallint';
  end if;
end $$;
grant execute on function sys.langid() to public;

-- T-SQL wrappers of @@langid. A T-SQL scalar function  RETURNS smallint|int AS BEGIN RETURN @@langid END  is
-- a pltsql function, which the planner never inlines: in a join on  langid = dbo.f()  it is called once per
-- row. An event trigger turns every such function, when it is created or altered, into a sql function
-- with the body  select sys.langid()  (inlined like sys.langid itself). Only pg_proc is changed (language,
-- body, PARALLEL SAFE); babelfish_function_ext keeps the T-SQL text, so OBJECT_DEFINITION, sys.sql_modules
-- and sp_helptext show what the client sent, and ALTER / DROP FUNCTION from T-SQL work as before (an ALTER
-- with another body stays pltsql). The original pg_proc values are kept in sys.bbf_compat_langid_inlined
-- (rollback). A failure is logged and never fails the CREATE.
-- EXECUTE is granted to PUBLIC on each converted function (it returns only the session language). The
-- planner inlines a SQL function only when the calling user may execute it, and a view's functions are
-- checked against the user of the view, not its owner: a dealer database whose views read a producer
-- database's views called the producer's function per row, and parallel workers failed with
-- "permission denied for function". The ACL before the grant is kept in the table too.
create table if not exists sys.bbf_compat_langid_inlined (
  fn oid primary key, nspname name, proname name, prolang oid, prosrc text, probin text,
  provolatile "char", proparallel "char", inlined_at timestamptz not null default now());
alter table sys.bbf_compat_langid_inlined add column if not exists proacl aclitem[];

create or replace function sys.bbf_compat_langid_inline(f oid) returns boolean
language plpgsql security definer set search_path = pg_catalog as $$
declare p record;
declare body text;
begin
  select pr.oid, pr.pronamespace::regnamespace::name as nsp, pr.proname, pr.prolang, pr.prosrc, pr.probin,
         pr.provolatile, pr.proparallel, pr.prorettype, pr.proacl
    into p
    from pg_proc pr join pg_language l on l.oid = pr.prolang
   where pr.oid = f and l.lanname = 'pltsql' and pr.prokind = 'f' and pr.pronargs = 0 and not pr.proretset
     and not pr.prosecdef and pr.proconfig is null and pr.prorettype in ('int2'::regtype, 'int4'::regtype)
     and pr.prosrc ~* '^\s*begin\s+return\s*(@@langid|\(\s*@@langid\s*\))\s*;?\s*end\s*;?\s*$';
  if not found then return false; end if;
  delete from sys.bbf_compat_langid_inlined i where not exists (select 1 from pg_proc x where x.oid = i.fn);
  body := case when p.prorettype = 'int2'::regtype then 'select sys.langid()'
               else 'select cast(sys.langid() as integer)' end;
  insert into sys.bbf_compat_langid_inlined (fn, nspname, proname, prolang, prosrc, probin, provolatile, proparallel, proacl)
    values (p.oid, p.nsp, p.proname, p.prolang, p.prosrc, p.probin, p.provolatile, p.proparallel, p.proacl)
    on conflict (fn) do update set nspname = excluded.nspname, proname = excluded.proname,
      prolang = excluded.prolang, prosrc = excluded.prosrc, probin = excluded.probin,
      provolatile = excluded.provolatile, proparallel = excluded.proparallel, proacl = excluded.proacl,
      inlined_at = now();
  update pg_proc set prolang = (select oid from pg_language where lanname = 'sql'), prosrc = body,
         probin = null, provolatile = 's', proparallel = 's'
   where oid = p.oid;
  -- sql is a pinned language (no pg_depend row); drop the row that pointed at pltsql
  delete from pg_depend where classid = 'pg_proc'::regclass and objid = p.oid
     and refclassid = 'pg_language'::regclass and refobjid = p.prolang;
  execute format('grant execute on function %s to public', p.oid::regprocedure);
  return true;
end $$;
revoke all on function sys.bbf_compat_langid_inline(oid) from public;

create or replace function sys.bbf_compat_langid_inline_trg() returns event_trigger
language plpgsql security definer set search_path = pg_catalog as $$
declare r record;
begin
  for r in select distinct c.objid from pg_event_trigger_ddl_commands() c where c.classid = 'pg_proc'::regclass loop
    begin
      perform sys.bbf_compat_langid_inline(r.objid);
    exception when others then
      raise log 'bbf_compat_langid_inline(%): %', r.objid, sqlerrm;
    end;
  end loop;
end $$;
revoke all on function sys.bbf_compat_langid_inline_trg() from public;

drop event trigger if exists bbf_compat_langid_inline;
create event trigger bbf_compat_langid_inline on ddl_command_end
  when tag in ('CREATE FUNCTION', 'ALTER FUNCTION')
  execute function sys.bbf_compat_langid_inline_trg();

-- functions that exist already (a restored or converted database)
select count(*) filter (where sys.bbf_compat_langid_inline(p.oid)) as langid_functions_inlined
  from pg_proc p join pg_language l on l.oid = p.prolang where l.lanname = 'pltsql' and p.pronargs = 0;

-- sp_rename without @objtype. SQL Server then works out what the name is (an object, else table.column,
-- else table.index, else a user-defined type); Babelfish threw "Please provide @objtype" (EF Core's
-- RenameTable, EXEC sp_rename 'dbo.OldView', 'NewView'). The stock procedure gets the inference in front of
-- its own body; rerunnable (marker comment). No dynamic SQL: the name is only looked up (OBJECT_ID,
-- COL_LENGTH, sys.indexes, TYPE_ID), and the stock body checks it again.
do $$
declare d text := pg_get_functiondef('sys.sp_rename'::regproc);
declare n text;
begin
  if d like '%init.sql: infer%' then return; end if;
  n := replace(d, E' SET @objtype = sys.TRIM(@objtype);\n', E' SET @objtype = sys.TRIM(@objtype);
 -- init.sql: infer @objtype like SQL Server
 IF @objtype IS NULL AND @objname IS NOT NULL
  BEGIN
   DECLARE @c_tab sys.nvarchar(776) = CASE WHEN PARSENAME(@objname, 2) IS NOT NULL THEN
     COALESCE(QUOTENAME(PARSENAME(@objname, 4)) + N''.'', N'''') + COALESCE(QUOTENAME(PARSENAME(@objname, 3)) + N''.'', N'''') + QUOTENAME(PARSENAME(@objname, 2)) END;
   IF OBJECT_ID(@objname) IS NOT NULL
     SET @objtype = ''OBJECT'';
   ELSE IF @c_tab IS NOT NULL AND COL_LENGTH(@c_tab, PARSENAME(@objname, 1)) IS NOT NULL
     SET @objtype = ''COLUMN'';
   ELSE IF @c_tab IS NOT NULL AND EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(@c_tab) AND name = PARSENAME(@objname, 1))
     SET @objtype = ''INDEX'';
   ELSE IF TYPE_ID(@objname) IS NOT NULL
     SET @objtype = ''USERDATATYPE'';
   ELSE
     THROW 33557097, N''No item by the given @objname could be found in the current database'', 1;
  END
');
  if n = d then raise exception 'sys.sp_rename: SET @objtype line not found'; end if;
  execute n;
end $$;

-- sp_helptext (needs sp-helptext.patch, which takes it off the "not supported" list). One row per line with
-- its line end (CR LF kept), lines over 255 characters in 255-character pieces, column Text nvarchar(255), as
-- on SQL Server, so a program that concatenates the rows gets the definition back exactly. The text is
-- OBJECT_DEFINITION's: the original T-SQL of views, procedures, functions and triggers. @columnname (computed
-- columns) is not supported.
create or replace function sys.bbf_compat_helptext_lines(def text)
returns table (n bigint, line text)
language plpgsql immutable
set search_path = pg_catalog as $$
begin
  return query
    select row_number() over (order by l.ord, p.i), substr(l.t, p.i * 255 + 1, 255)
    from regexp_matches(def collate "C", E'[^\\n]*\\n|[^\\n]+$', 'g') with ordinality as l0(m, ord)
    cross join lateral (select l0.m[1] as t, l0.ord) l
    cross join lateral generate_series(0, greatest((length(l.t) - 1) / 255, 0)) as p(i);
end $$;
grant execute on function sys.bbf_compat_helptext_lines(text) to public;

create or replace procedure sys.sp_helptext(IN "@objname" sys.nvarchar, IN "@columnname" sys.sysname DEFAULT NULL::sys.varchar)
language pltsql
as '{"version_num": "1", "typmod_array": ["776", "-1"], "original_probin": ""}', $procedure$
BEGIN
 DECLARE @c_id INT = OBJECT_ID(@objname);
 DECLARE @c_def sys.nvarchar(MAX);
 DECLARE @c_msg sys.nvarchar(4000);
 IF @columnname IS NOT NULL
  THROW 33557097, N'sp_helptext @columnname is not supported in Babelfish', 1;
 IF @c_id IS NULL
  BEGIN
   SET @c_msg = N'The object ''' + @objname + N''' does not exist in database ''' + DB_NAME() + N''' or is invalid for this operation.';
   THROW 33557097, @c_msg, 1;
  END
 SET @c_def = OBJECT_DEFINITION(@c_id);
 IF @c_def IS NULL
  BEGIN
   SET @c_msg = N'There is no text for object ''' + @objname + N'''.';
   THROW 33557097, @c_msg, 1;
  END
 SELECT CAST(line AS sys.nvarchar(255)) AS [Text] FROM sys.bbf_compat_helptext_lines(@c_def) ORDER BY n;
END;
$procedure$;
grant execute on procedure sys.sp_helptext(sys.nvarchar, sys.sysname) to public;

-- sp_MSforeachdb: @command1..3, @replacechar, @precommand/@postcommand, for every database the caller may
-- use (HAS_DBACCESS), as on SQL Server. The commands are the caller's own SQL and run with the caller's
-- rights (no SECURITY DEFINER). The name goes in quoted: [?] becomes QUOTENAME(name), a bare ? the name with
-- ' doubled (the usual '?' inside a string literal), so a database name cannot end the bracket or the
-- literal it stands in. INSERT INTO @t EXEC sp_MSforeachdb ... needs insert-exec-batch.patch.
-- Known gap: Babelfish resolves a cross-database [?].sys.x reference only in DML statements, not in an IF
-- condition, so IF EXISTS (SELECT ... FROM [?].sys.tables ...) finds nothing; use
-- IF OBJECT_ID('[?].dbo.t', 'U') IS NOT NULL instead (works on both servers).
create or replace procedure sys.sp_msforeachdb(IN "@command1" sys.nvarchar, IN "@replacechar" sys.nchar DEFAULT '?'::sys.nchar,
  IN "@command2" sys.nvarchar DEFAULT NULL::sys.varchar, IN "@command3" sys.nvarchar DEFAULT NULL::sys.varchar,
  IN "@precommand" sys.nvarchar DEFAULT NULL::sys.varchar, IN "@postcommand" sys.nvarchar DEFAULT NULL::sys.varchar)
language pltsql
as '{"version_num": "1", "typmod_array": ["2000", "1", "2000", "2000", "2000", "2000"], "original_probin": ""}', $procedure$
BEGIN
 DECLARE @c_name sys.sysname;
 DECLARE @c_cmd sys.nvarchar(MAX);
 DECLARE @c_i INT;
 IF @command1 IS NULL
  THROW 33557097, N'Procedure or function ''sp_MSforeachdb'' expects parameter ''@command1'', which was not supplied.', 1;
 IF @precommand IS NOT NULL EXEC (@precommand);
 DECLARE c_dbs CURSOR LOCAL FAST_FORWARD FOR
  SELECT name FROM sys.databases WHERE HAS_DBACCESS(name) = 1 ORDER BY database_id;
 OPEN c_dbs;
 FETCH NEXT FROM c_dbs INTO @c_name;
 WHILE @@FETCH_STATUS = 0
  BEGIN
   SET @c_i = 1;
   WHILE @c_i <= 3
    BEGIN
     SET @c_cmd = CASE @c_i WHEN 1 THEN @command1 WHEN 2 THEN @command2 ELSE @command3 END;
     IF @c_cmd IS NOT NULL
      BEGIN
       SET @c_cmd = REPLACE(@c_cmd, N'[' + @replacechar + N']', QUOTENAME(@c_name));
       SET @c_cmd = REPLACE(@c_cmd, @replacechar, REPLACE(@c_name, N'''', N''''''));
       EXEC (@c_cmd);
      END
     SET @c_i = @c_i + 1;
    END
   FETCH NEXT FROM c_dbs INTO @c_name;
  END
 CLOSE c_dbs;
 DEALLOCATE c_dbs;
 IF @postcommand IS NOT NULL EXEC (@postcommand);
END;
$procedure$;
grant execute on procedure sys.sp_msforeachdb(sys.nvarchar, sys.nchar, sys.nvarchar, sys.nvarchar, sys.nvarchar, sys.nvarchar) to public;

-- FILESTREAM columns read as varbinary (with filestream-pathname.patch). Babelfish already accepts
-- varbinary(max) FILESTREAM (escape_hatch_storage_options = 'ignore' keeps a plain varbinary(max) column) and
-- drops ROWGUIDCOL (escape_hatch_rowguidcol_column = 'ignore'). Clients that check for FILESTREAM support
-- before using such a column look in sys.filegroups (a type FD filegroup) and sys.database_files (a type 2
-- file). sys.filegroups lists one after its stock rows; Babelfish's sys.database_files is empty (WHERE false),
-- and lists that one file. The views belong to the extension: replaced in place,
-- same columns and types. Every database then reports FILESTREAM; leave this block out if a client should
-- not use FILESTREAM columns at all.
create or replace view sys.filegroups as
 select name, data_space_id, type collate sys.database_default as type, type_desc, is_default, is_system,
   null::sys.uniqueidentifier as filegroup_guid, 0 as log_filegroup_id, 0::sys.bit as is_read_only,
   0::sys.bit as is_autogrow_all_files
 from sys.data_spaces ds where type = 'FG'::sys.bpchar
 union all
 select 'FILESTREAM'::sys.nvarchar(128), 2, ('FD'::sys.bpchar(2)) collate sys.database_default,
   'FILESTREAM_DATA_FILEGROUP'::sys.nvarchar(60), 0::sys.bit, 0::sys.bit,
   null::sys.uniqueidentifier, 0, 0::sys.bit, 0::sys.bit;
grant select on sys.filegroups to public;

create or replace view sys.database_files as
 select 65537 as file_id, null::sys.uniqueidentifier as file_guid, 2::sys.tinyint as type,
   'FILESTREAM'::sys.varchar::sys.nvarchar(60) as type_desc, 2 as data_space_id,
   'FILESTREAM'::sys.varchar::sys.sysname as name, ''::sys.varchar::sys.nvarchar(260) as physical_name,
   0::sys.tinyint as state, 'ONLINE'::sys.varchar::sys.nvarchar(60) as state_desc,
   0 as size, -1 as max_size, 0 as growth, 0::sys.bit as is_media_read_only, 0::sys.bit as is_read_only,
   0::sys.bit as is_sparse, 0::sys.bit as is_percent_growth, 0::sys.bit as is_name_reserved,
   0::numeric(25,0) as create_lsn, 0::numeric(25,0) as drop_lsn, 0::numeric(25,0) as read_only_lsn,
   0::numeric(25,0) as read_write_lsn, 0::numeric(25,0) as differential_base_lsn,
   null::sys.uniqueidentifier as differential_base_guid, null::sys.datetime as differential_base_time,
   0::numeric(25,0) as redo_start_lsn, null::sys.uniqueidentifier as redo_start_fork_guid,
   0::numeric(25,0) as redo_target_lsn, null::sys.uniqueidentifier as redo_target_fork_guid,
   0::numeric(25,0) as backup_lsn;
grant select on sys.database_files to public;

-- GET_FILESTREAM_TRANSACTION_CONTEXT(): the token for opening a FILESTREAM value as a file (SqlFileStream).
-- There are no such files here, so there is no token: NULL, as SQL Server answers outside a transaction.
create or replace function sys.get_filestream_transaction_context() returns sys.bbf_varbinary
language plpgsql immutable as $$ begin return null; end $$;
grant execute on function sys.get_filestream_transaction_context() to public;

-- INSERT ... EXEC (<expression>) (with insert-exec-expr.patch and insert-exec-batch.patch). Babelfish took only
-- a string literal there; INSERT INTO @t EXEC ('select ... from dbo.' + @tbl) or EXEC (@sql) was a syntax error.
-- The patch turns any other expression into a call of this procedure, whose EXEC (@sql) hands its rows to the
-- INSERT. Caller's rights (no SECURITY DEFINER), as the caller's own EXEC (...) would run.
create or replace procedure sys.bbf_compat_insert_exec(IN "@sql" sys.nvarchar)
language pltsql
as '{"version_num": "1", "typmod_array": ["-1"], "original_probin": ""}', $procedure$
BEGIN
 EXEC (@sql);
END;
$procedure$;
grant execute on procedure sys.bbf_compat_insert_exec(sys.nvarchar) to public;

-- sp_tablecollations_100 (SqlBulkCopy runs it once per destination table before every bulk load). The stock
-- procedure reads sys.spt_tablecollations_view, whose object_id is pg_class.oid::integer, so its
-- "object_id = OBJECT_ID(@object)" cannot use the catalog indexes: every call builds sys.all_columns (type
-- helpers, defaults, check constraints, privilege checks) for every column of every table in every database
-- and keeps one table (~15-20 ms per call with a dozen databases). This view has the same filters and
-- expressions for the four columns the procedure returns, plus the raw oid, so the lookup is an index scan
-- (~1 ms). Same result rows, column types and order; the stock view is left as it is.
create or replace view sys.bbf_compat_spt_tablecollations_view as
select a.attrelid as relid,
       a.attnum::integer as colid,
       a.attname::sys.sysname::sys."varchar" as name,
       sys.collationproperty(coll.collname::sys.sysname::text, 'tdscollation'::text)::sys."binary"(5) as tds_collation_100,
       coll.collname::sys.sysname::sys.nvarchar(128) as collation_100
  from pg_catalog.pg_attribute a
  join pg_catalog.pg_class c on c.oid = a.attrelid
  join pg_catalog.pg_namespace s on s.oid = c.relnamespace
  left join sys.babelfish_namespace_ext ext on s.nspname = ext.nspname and ext.dbid = sys.db_id()
  left join pg_catalog.pg_collation coll on coll.oid = a.attcollation
 where not a.attisdropped
   and (s.nspname = 'sys'::name or ext.nspname is not null)
   and c.relkind = any (array['r'::"char", 'v'::"char", 'm'::"char", 'f'::"char", 'p'::"char"])
   and c.relispartition = false
   and has_column_privilege((quote_ident(s.nspname::text) || '.'::text) || quote_ident(c.relname::text), a.attname::text, 'SELECT,INSERT,UPDATE,REFERENCES'::text)
   and a.attnum > 0;
grant select on sys.bbf_compat_spt_tablecollations_view to public;
-- The stock body with only the view and the filter column changed. A view, not a table-valued function: a
-- function call in a pltsql body's FROM is parsed as a relation name.
CREATE OR REPLACE PROCEDURE sys.sp_tablecollations_100(IN "@object" sys.nvarchar)
 LANGUAGE pltsql
AS '{"version_num": "1", "typmod_array": ["4000"], "original_probin": ""}', $procedure$
BEGIN
    select
        s_tcv.colid AS colid,
        s_tcv.name AS name,
        s_tcv.tds_collation_100 AS tds_collation,
        s_tcv.collation_100 AS collation
    from
        sys.bbf_compat_spt_tablecollations_view s_tcv
    where
        s_tcv.relid = (SELECT sys.object_id(@object))
    order by colid;
END;
$procedure$;

-- OBJECTPROPERTYEX. The stock body first checks that the object exists with
-- EXISTS (SELECT ... FROM sys.all_objects WHERE object_id = id). object_id there is a cast of the oid, so no
-- branch of that union uses an index: every call scans pg_class, pg_proc, pg_constraint and pg_attrdef with a
-- privilege check per row (about 7 s per call on a database with 9,000 objects). SSMS's Views node calls
-- OBJECTPROPERTYEX(object_id, 'IsSchemaBound') once per view, so expanding it took half an hour. The check below
-- applies the same filters as sys.all_objects (an object of sys or of the current database, the same privilege
-- checks) to that one oid in each catalog, through the oid indexes. The C OBJECTPROPERTY alone is not enough: it
-- answers for functions of other databases. BaseType keeps the stock lookup (it needs the object's type).
create or replace function sys.bbf_compat_object_visible(id integer) returns boolean
language plpgsql stable as
$function$
declare o oid := id::oid;   -- object_id is oid::integer, so negative ids are the high oids
begin
  return exists (                      -- tables, views, sequences (all_objects' U, V, SO branches)
           select 1 from pg_catalog.pg_class c
             join pg_catalog.pg_namespace s on s.oid = c.relnamespace
             left join sys.babelfish_namespace_ext ext on ext.nspname = s.nspname and ext.dbid = sys.db_id()
            where c.oid = o and (s.nspname = 'sys' or ext.nspname is not null)
              and (   (c.relkind = 'S')
                   or (c.relkind = 'v' and has_table_privilege(c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,TRIGGER'))
                   or (c.relkind in ('r', 'p') and c.relpersistence in ('p', 'u', 't')
                       and (c.relkind = 'r' and (s.nspname = 'sys' or not c.relispartition)
                            or c.relkind = 'p' and s.nspname <> 'sys' and not c.relispartition)
                       -- not the table of a table type (sys.table_types_internal, which only the owner reads)
                       and not (s.nspname <> 'sys' and c.relkind = 'r'
                                and exists (select 1 from pg_catalog.pg_type pt where pt.oid = c.reltype and pt.typtype = 'c')
                                and exists (select 1 from pg_catalog.pg_depend dep
                                             where dep.classid = 'pg_catalog.pg_class'::regclass and dep.objid = c.oid
                                               and dep.deptype = 'i'))
                       and has_table_privilege(c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,TRIGGER'))))
      or exists (                      -- table types (TT): the table of a table type of the current database
           select 1 from pg_catalog.pg_class c     -- (sys.table_types' filters; that view takes ~150 ms a lookup)
             join pg_catalog.pg_type pt on pt.oid = c.reltype and pt.typtype = 'c'
             join pg_catalog.pg_namespace s on s.oid = c.relnamespace
             join sys.babelfish_namespace_ext ext on ext.nspname = s.nspname and ext.dbid = sys.db_id()
            where c.oid = o and c.relkind = 'r'
              and exists (select 1 from pg_catalog.pg_depend dep
                           where dep.classid = 'pg_catalog.pg_class'::regclass and dep.objid = c.oid and dep.deptype = 'i'))
      or exists (                      -- foreign key, primary key, check constraints (F, PK, C)
           select 1 from pg_catalog.pg_constraint k
             join pg_catalog.pg_namespace s on s.oid = k.connamespace
             left join sys.babelfish_namespace_ext ext on ext.nspname = s.nspname and ext.dbid = sys.db_id()
            where k.oid = o and (s.nspname = 'sys' or ext.nspname is not null)
              and (k.contype in ('f', 'p') or k.contype = 'c' and k.conrelid <> 0))
      or exists (                      -- procedures and functions (P, FN, IF, TF, AF)
           select 1 from pg_catalog.pg_proc p
             join pg_catalog.pg_namespace s on s.oid = p.pronamespace
             left join sys.babelfish_namespace_ext ext on ext.nspname = s.nspname and ext.dbid = sys.db_id()
            where p.oid = o and p.prorettype <> 'pg_catalog.trigger'::regtype
              and (s.nspname = 'sys' or ext.nspname is not null)
              and p.proname <> 'pltsql_call_handler' and has_function_privilege(p.oid, 'EXECUTE'))
      or exists (                      -- triggers (TR): all_objects lists them by the pg_trigger oid
           select 1 from pg_catalog.pg_trigger tr
             join pg_catalog.pg_proc p on p.oid = tr.tgfoid and p.prorettype = 'pg_catalog.trigger'::regtype
             join pg_catalog.pg_namespace s on s.oid = p.pronamespace
             left join sys.babelfish_namespace_ext ext on ext.nspname = s.nspname and ext.dbid = sys.db_id()
            where tr.oid = o and (s.nspname = 'sys' or ext.nspname is not null)
              and has_function_privilege(p.oid, 'EXECUTE'))
      or exists (                      -- defaults (D)
           select 1 from pg_catalog.pg_attrdef d
             join pg_catalog.pg_attribute a on a.attrelid = d.adrelid and a.attnum = d.adnum
             join pg_catalog.pg_class r on r.oid = d.adrelid
             join pg_catalog.pg_namespace s on s.oid = r.relnamespace
             left join sys.babelfish_namespace_ext ext on ext.nspname = s.nspname and ext.dbid = sys.db_id()
            where d.oid = o and a.atthasdef and a.attgenerated = '' and (s.nspname = 'sys' or ext.nspname is not null)
              and has_column_privilege(a.attrelid, a.attname, 'SELECT,INSERT,UPDATE,REFERENCES'));
end
$function$;
grant execute on function sys.bbf_compat_object_visible(integer) to public;

create or replace function sys.objectpropertyex(id integer, property sys."varchar") returns sys.sql_variant
language plpgsql stable as
$function$
begin
  property := pg_catalog.rtrim(lower(coalesce(property, '')));
  if property = 'basetype' collate "C" then
    return (select cast(ao.type as sys.sql_variant) from sys.all_objects ao where ao.object_id = id limit 1);
  end if;
  if not sys.bbf_compat_object_visible(id) then
    return null;
  end if;
  return cast(sys.objectproperty(id, property) as sys.sql_variant);
end
$function$;

-- sys.table_types_internal: the typrelid of every table type of the current database. sys.tables, sys.all_objects,
-- sys.types and sys.table_types use it to leave out the tables behind table types. The stock view joins pg_depend
-- on objid alone; pg_depend's index starts with classid, so each probe walked the whole index (~15 ms), once per
-- table: reading sys.tables took 7 s on a database with 450 tables, and SSMS's Tables node reads it several times.
-- The dependency of a table type's table is recorded with classid pg_class, so naming it changes no row and lets
-- the index answer. Replaced in place: same column, owner and grants.
create or replace view sys.table_types_internal as
 select pt.typrelid
   from pg_catalog.pg_type pt
     join sys.schemas sch on pt.typnamespace = sch.schema_id
     join pg_catalog.pg_depend dep on dep.classid = 'pg_catalog.pg_class'::regclass and pt.typrelid = dep.objid
     join pg_catalog.pg_class pc on pc.oid = dep.objid
  where pt.typtype = 'c' and dep.deptype = 'i' and pc.relkind = 'r';

-- OBJECTPROPERTY(id, 'OwnerId'). The C function takes ~33 ms a call. SSMS's Tables and Views queries join
-- sys.database_principals ON principal_id = ISNULL(principal_id, OBJECTPROPERTY(object_id, 'OwnerId')); when the
-- planner runs that as a nested loop the call is made for every table x principal pair (with sys.tables fast, the
-- Tables query of a 450-table database ran over 10 minutes). For a table or view the C function answers the owner
-- of its schema (pg_namespace.nspowner) when the object is visible in the current database, else NULL (compared
-- for all 757 tables and views of one database and 300 of others); that is answered here from the catalogs. Every
-- other object and property goes to the C function, kept as sys.bbf_compat_objectproperty_c. COST 1000 tells the
-- planner the call is not free, so it evaluates it once per row (hash join) instead of once per pair.
create or replace function sys.bbf_compat_objectproperty_c(id integer, property sys."varchar") returns integer
language c stable as 'babelfishpg_tsql', 'objectproperty_internal';
grant execute on function sys.bbf_compat_objectproperty_c(integer, sys."varchar") to public;

create or replace function sys.objectproperty(id integer, property sys."varchar") returns integer
language plpgsql stable cost 1000 as
$function$
declare owner_id integer;
begin
  if pg_catalog.rtrim(pg_catalog.lower(property)) = 'ownerid' collate "C" then
    select n.nspowner::integer into owner_id
      from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where c.oid = id::oid and c.relkind in ('r', 'v');
    if found then
      return case when sys.bbf_compat_object_visible(id) then owner_id end;
    end if;
  end if;
  return sys.bbf_compat_objectproperty_c(id, property);
end
$function$;

-- sys.all_columns (SSMS's Columns node, sp_columns, ...): the stock view checks
-- has_column_privilege('schema.table', 'column', ...) by name for every column of every database before it keeps
-- the current database's (~3.3 s for a full read on a box with 107k columns, 3.7 s for SSMS's Columns query of one
-- table). The same check by oid and attnum, done only on the columns of `sys` and the current database's schemas
-- (picked first in a fenced subquery; the CASE on s.oid keeps the check from being pushed below that join): 0.33 s,
-- same rows in grafitex and master.
create or replace view sys.all_columns as
 SELECT (c.oid)::integer AS object_id,
    (a.attname)::sys.sysname AS name,
    (a.attnum)::integer AS column_id,
    (t.oid)::integer AS system_type_id,
    (t.oid)::integer AS user_type_id,
    sys.tsql_type_max_length_helper(COALESCE(tsql_type_name.tsql_type_name, tsql_base_type_name.tsql_base_type_name), (a.attlen)::integer, a.atttypmod) AS max_length,
        CASE
            WHEN (a.atttypmod <> '-1'::integer) THEN sys.tsql_type_precision_helper(COALESCE(tsql_type_name.tsql_type_name, tsql_base_type_name.tsql_base_type_name), a.atttypmod)
            ELSE sys.tsql_type_precision_helper(COALESCE(tsql_type_name.tsql_type_name, tsql_base_type_name.tsql_base_type_name), t.typtypmod)
        END AS "precision",
        CASE
            WHEN (a.atttypmod <> '-1'::integer) THEN sys.tsql_type_scale_helper(COALESCE(tsql_type_name.tsql_type_name, tsql_base_type_name.tsql_base_type_name), a.atttypmod, false)
            ELSE sys.tsql_type_scale_helper(COALESCE(tsql_type_name.tsql_type_name, tsql_base_type_name.tsql_base_type_name), t.typtypmod, false)
        END AS scale,
    (coll.collname)::sys.sysname AS collation_name,
        CASE
            WHEN a.attnotnull THEN (0)::sys."bit"
            ELSE (1)::sys."bit"
        END AS is_nullable,
    (0)::sys."bit" AS is_ansi_padded,
    (0)::sys."bit" AS is_rowguidcol,
    ((a.attidentity <> ''::"char"))::sys."bit" AS is_identity,
    ((a.attgenerated <> ''::"char"))::sys."bit" AS is_computed,
    (0)::sys."bit" AS is_filestream,
    (0)::sys."bit" AS is_replicated,
    (0)::sys."bit" AS is_non_sql_subscribed,
    (0)::sys."bit" AS is_merge_published,
    (0)::sys."bit" AS is_dts_replicated,
    (0)::sys."bit" AS is_xml_document,
    0 AS xml_collection_id,
    (COALESCE(d.oid, (0)::oid))::integer AS default_object_id,
    (COALESCE(( SELECT pg_constraint.oid
           FROM pg_constraint
          WHERE ((pg_constraint.conrelid = t.oid) AND (pg_constraint.contype = 'c'::"char") AND (a.attnum = ANY (pg_constraint.conkey)))
         LIMIT 1), (0)::oid))::integer AS rule_object_id,
    (0)::sys."bit" AS is_sparse,
    (0)::sys."bit" AS is_column_set,
    (0)::sys.tinyint AS generated_always_type,
    ('NOT_APPLICABLE'::sys."varchar")::sys.nvarchar(60) AS generated_always_type_desc
   FROM (((((pg_attribute a
     JOIN pg_class c ON ((c.oid = a.attrelid)))
     JOIN pg_type t ON ((t.oid = a.atttypid)))
     JOIN ( SELECT s_1.oid, s_1.nspname
           FROM (pg_namespace s_1
             LEFT JOIN sys.babelfish_namespace_ext ext ON (((s_1.nspname = ext.nspname) AND (ext.dbid = sys.db_id()))))
          WHERE ((s_1.nspname = 'sys'::name) OR (ext.nspname IS NOT NULL))
         OFFSET 0) s ON ((s.oid = c.relnamespace)))
     LEFT JOIN pg_attrdef d ON (((c.oid = d.adrelid) AND (a.attnum = d.adnum))))
     LEFT JOIN pg_collation coll ON ((coll.oid = a.attcollation))),
    LATERAL sys.translate_pg_type_to_tsql(a.atttypid) tsql_type_name(tsql_type_name),
    LATERAL sys.translate_pg_type_to_tsql(t.typbasetype) tsql_base_type_name(tsql_base_type_name)
  WHERE ((NOT a.attisdropped) AND (c.relkind = ANY (ARRAY['r'::"char", 'v'::"char", 'm'::"char", 'f'::"char", 'p'::"char"])) AND (c.relispartition = false) AND CASE WHEN s.oid IS NULL THEN false ELSE has_column_privilege(a.attrelid, a.attnum, 'SELECT,INSERT,UPDATE,REFERENCES'::text) END AND (a.attnum > 0))
;
