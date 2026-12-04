# babelfish-compat

A Docker image of [Babelfish for PostgreSQL](https://babelfishpg.org/) 5.6.0, built from source, with a
few small compatibility patches and settings for existing T-SQL applications (ADO / OLE DB /
SqlClient clients, EF Core migrations and MERGE, bulk loads, computed columns, multilingual data,
FILESTREAM columns read as varbinary).

This is a personal project by Krzysiek Niedziela. It is not part of the Babelfish project, and the
patches have not been submitted upstream.

**AI assistance:** the patches and scripts were written with an AI coding assistant (Claude, by
Anthropic) and tested by me against a real application database (restore comparison with SQL Server,
an end-to-end test suite). Read them before you rely on them.

## Why 5.6.0 from source

Babelfish 5.4.0 (the newest official bundle and the newest community image) has BABEL-6317: in a bulk
load (SqlBulkCopy / TDS BulkLoadBCP) a DONE token split across two TDS packets is misparsed, the
server drops the connection, and the client only sees the error on its next command. Rows disappear
silently. It is fixed upstream in 8e8f182 (tag `BABEL_5_6_0`). There is no release bundle for 5.6.0,
so the Dockerfile assembles one the same way the bundle is made: the `BABEL_5_6_0__PG_17_10` tag of
`postgresql_modified_for_babelfish` plus the `contrib/babelfishpg_*` folders of `babelfish_extensions`
tag `BABEL_5_6_0`.

## Build and run

```
docker build -t babelfish-compat .
docker run -d --name bbf -p 1433:1433 -v bbfdata:/var/lib/babelfish/data babelfish-compat -u sa -p <password> -d babelfishdb -m multi-db
```

`start.sh` flags: `-u` superuser, `-p` password (also set for `postgres`; required on the first start,
there is no default), `-d` the Babelfish
database, `-m` migration mode (`single-db` / `multi-db`), `-l` default session language (default
`us_english`; any SQL Server language name or alias, e.g. `polski` / `Polish`). They only matter on
the first start, when the data volume is empty.

The first start also writes into `postgresql.conf`:

- `babelfishpg_tsql.language`: the default session language (needs `language-default.patch`).
- `babelfishpg_tsql.isolation_level_repeatable_read = 'pg_isolation'`: `SET TRANSACTION ISOLATION
  LEVEL REPEATABLE READ` works instead of failing.
- the `babelfishpg_tsql.escape_hatch_*` settings = `ignore`: unsupported options (`WITH NOCHECK`,
  `rowversion`, table hints, ...) are ignored instead of failing the statement. These cannot be set
  with `ALTER SYSTEM`. The `escape_hatch_login_*` ones stay `strict`, so login options Babelfish
  cannot honour (hashed or old passwords, MUST_CHANGE, UNLOCK) fail instead of being dropped.

and runs `init.sql` once (see below).

### TLS and TDS 8.0 strict encryption

Mount a server certificate and key at `/run/secrets/server.crt` and `/run/secrets/server.key` (or set
`TLS_CERT` / `TLS_KEY`); `start.sh` then starts with `ssl=on`. Both ports accept TLS, and with
`tds8-strict.patch` SqlClient can use `Encrypt=Strict` (TDS 8.0: TLS before any TDS byte, TLS 1.2 or
1.3, ALPN `tds/8.0`). `-e TDS_STRICT_ONLY=on` refuses TDS clients that do not start with TLS.

```
tools/make-dev-certs.sh ./certs bbf.example.local 127.0.0.1   # throwaway CA + server cert, dev only
docker run -d --name bbf -p 1433:1433 -v bbfdata:/var/lib/babelfish/data \
  -v $PWD/certs/server.crt:/run/secrets/server.crt:ro -v $PWD/certs/server.key:/run/secrets/server.key:ro \
  babelfish-compat -p <password>
```

The certificate's SAN must contain the name clients put in `Server=` (or in `HostNameInCertificate`), and
`server.crt` should hold the full chain. Under `Encrypt=Strict` SqlClient always validates the
certificate and ignores `TrustServerCertificate`: trust the issuing CA on the client, or pin the
certificate with `ServerCertificate=<path to server.crt>` (a pinned certificate is compared byte for
byte; SqlClient then does not check the host name). On Git Bash run the script with
`MSYS_NO_PATHCONV=1` and a `C:/...` output path.

The ANTLR / PostgreSQL / extension build steps come from
[jonathanpotts/docker-babelfishpg](https://github.com/jonathanpotts/docker-babelfishpg). Nothing in
the Dockerfile is amd64-specific; `docker buildx build --platform linux/arm64` works (slow under QEMU).

## Patches

Applied with `patch -p1` on top of the tags, in name order; a failing hunk stops the build.

| Patch | Files | What it fixes |
|---|---|---|
| `empty-lob-not-null.patch` | tdsbulkload.c | A bulk load stored an empty `text` / `ntext` / `image` value as NULL. TDS marks NULL for these types with a zero-length text pointer; the code also treated a value of length 0 as NULL. |
| `session-language.patch` | gram-tsql-rule.y, guc.c | `SET LANGUAGE` and the login language always ended on `us_english`. The SQL Server languages (by name or alias) are now kept as the session language, so `@@langid` (`sys.langid()` in `init.sql`) and the `babelfishpg_tsql.language` setting follow `SET LANGUAGE`, and applications that select data by language see it. `@@language` itself still returns `us_english`. Dates and messages stay `us_english`. |
| `language-default.patch` | guc.c | A server default language (`babelfishpg_tsql.language` in `postgresql.conf` or `ALTER SYSTEM`) crashed backends on start and on a configuration reload: the assign hook sent the change to the client through the protocol plugin also where there is no request. Now only inside a transaction. A connection without a login language then gets the server default, as on SQL Server. |
| `session-langid.patch` | guc.c | `@@langid` as a number kept in the session: `babelfishpg_tsql.langid` (read only) is the SQL Server langid of the session language, set by the language assign hook (login language, `SET LANGUAGE`, connection reset), so `sys.langid()` only reads it. Uses the language table of `session-language.patch`. Without this patch `sys.langid()` maps the language name itself. |
| `udt-arg-quote.patch` | hooks.c | Scalar functions with user-defined-type arguments failed to create in databases whose name needs quoting (e.g. starts with a digit): the schema name was put bare into a re-parsed GRANT list. |
| `xml-strip-bom.patch` | PostgreSQL xml.c, tdstypeio.c | SQL Server never stores or returns a byte order mark in an `xml` value; Babelfish kept a leading U+FEFF. SqlClient sends every `xml` parameter and bulk value as UTF-16 with FF FE, so every .NET write stored one, and `XDocument.Parse` then failed on read. Stripped on input and on output (output also covers values stored earlier). |
| `applock-per-database.patch` | applock.c | `sp_getapplock` locks belong to a database on SQL Server, but all Babelfish databases share one Postgres database, so two databases taking the same resource name blocked each other. The resource is now prefixed with the T-SQL database id. `@LockTimeout = 0` returns -1 when the lock is taken, as on SQL Server. |
| `object-id-type.patch` | functions.c | `OBJECT_ID(name, 'U')` and `OBJECT_ID(name, 'V')` ignored the type and returned the id of any relation with that name. `'U'` now finds only tables and `'V'` only views. |
| `odbc-date-literals.patch` | TSqlParser.g4, tsqlIface.cpp, tsqlUnsupportedFeatureHandler.cpp | ODBC escapes `{d 'yyyy-mm-dd'}` and `{ts 'yyyy-mm-dd hh:mi:ss[.fff]'}` are read as `datetime` in the ODBC canonical format (CONVERT style 121) whatever the session language, also in `sp_*` parameters. |
| `select-lock-hints.patch` | tsqlIface.cpp | Lock hints in a SELECT (`HOLDLOCK` / `SERIALIZABLE` / `REPEATABLEREAD`, `UPDLOCK`, `XLOCK` / `TABLOCKX`, `NOWAIT`, `READPAST`) were dropped, so read-then-update code (numbering, upserts) ran without its lock and could produce duplicates. They become row locks (`FOR SHARE` / `FOR NO KEY UPDATE` / `FOR UPDATE OF`, `NOWAIT`, `SKIP LOCKED`), also inside procedures, triggers and functions created after the patch. PostgreSQL has no key-range locks, so rows inserted by other sessions are not blocked. Where Postgres accepts no locking clause (UNION, DISTINCT, GROUP BY, aggregates, window functions, SELECT INTO, FOR XML/JSON, outer joins) the hints stay ignored. |
| `numeric-junk.patch` | PostgreSQL scan.l | Since PostgreSQL 15 a number glued to a word (`WHEN 111THEN`, `1.5AS`) is "trailing junk after numeric literal". SQL Server reads it as the number followed by the word; in T-SQL mode the scanner now does the same. PostgreSQL mode still rejects it. |
| `enr-type-default.patch` | PostgreSQL queryenvironment.c | A table variable with a default or check on a column of a user-defined type (`declare @t table(c MyType not null default '')`) failed with "temporary objects cannot reference permanent non-system objects": the default casts to the type, and only the column itself was allowed to reference a permanent type. References to types and collations now stay with the table variable, like the column's type. |
| `tsql-merge.patch` | kwlist.h, gram-tsql-rule.y, tsqlUnsupportedFeatureHandler.cpp, tsqlIface.cpp, multidb.c, pl_exec.c, pl_exec-2.c, prepare.c, tdsresponse.c; PostgreSQL nodeModifyTable.c, execMain.c, rewriteHandler.c/.h | T-SQL `MERGE` was "not currently supported". It now runs on PostgreSQL 17's MERGE (see "MERGE limits" below). The T-SQL front end adds the optional `INTO`, drops table hints (`WITH (HOLDLOCK)`) and `OPTION (...)`, and turns `OUTPUT` into `RETURNING`: `$action` -> `merge_action()`, `inserted.c` -> the target column, `deleted.c` -> the target column on DELETE rows (NULL on the others), `OUTPUT ... INTO @t / #t / table` -> `WITH m AS (MERGE ... RETURNING ...) INSERT INTO t SELECT * FROM m`. Covers the usual upsert (`MERGE t WITH (HOLDLOCK) USING (SELECT ...) ON ... WHEN MATCHED THEN UPDATE ... WHEN NOT MATCHED THEN INSERT`) and EF Core's batched insert (`MERGE ... USING (VALUES ...) ON 1=0 WHEN NOT MATCHED THEN INSERT ... OUTPUT INSERTED.[Id], i._Position INTO @inserted0`). Schema-qualified and cross-database targets and sources get the same name mapping as INSERT / UPDATE / DELETE. The MERGE keywords are unreserved, so `merge`, `matched`, `source` and `target` stay usable as names. Targets with T-SQL INSTEAD OF triggers (views and tables) work: matched UPDATE / DELETE rows reach the trigger's `inserted` / `deleted` as in a plain UPDATE / DELETE. TDS reports the row count as SQL Server does. |
| `sp-helptext.patch` | tsqlUnsupportedFeatureHandler.cpp | Takes `sp_helptext` off the "not supported" list; the procedure itself is in `init.sql`. |
| `insert-exec-batch.patch` | pl_exec-2.c, pl_handler.c | `EXEC (@sql)` inside a procedure that runs under `INSERT ... EXECUTE` sent its result set to the client instead of the INSERT, so e.g. `INSERT INTO @t EXEC sp_MSforeachdb ...` stayed empty. The dynamic batch now gets the caller's row type and puts its rows into the caller's result, as on SQL Server. `sp_executesql` inside such a procedure is not changed. |
| `bulk-varchar-encoding.patch` | pltsql_bulkcopy.c/.h | A bulk load (SqlBulkCopy / TDS BulkLoadBCP) stored `char(n)` / `nchar(n)` values at their received length, without the padding INSERT applies, and did not check `n` in the column's code page. Reading such a row back failed in the TDS writer (error 2600, "Number of bytes required for the field of char(n) does not match") after the row had started, and the client then waited forever. The bulk copy now runs each string column's length coercion function, as INSERT does. (This change was in the p13–p16 images but missing from the repository, so p17/p18 lost it.) |
| `computed-default.patch` | tablecmds.c | A computed column that reads no columns and whose only non-immutable parts are the current date/time functions (`[Created] AS GETDATE()` as EF Core migrations create it; also `GETUTCDATE()`, `SYSDATETIME()`, `SYSUTCDATETIME()`, `SYSDATETIMEOFFSET()`, `CURRENT_TIMESTAMP`) failed with "generation expression is not immutable". **Semantic change:** it becomes a plain column with that expression as its DEFAULT, so the value is the insert time, not "now" on every read, and the column can be written by INSERT / UPDATE (on SQL Server a computed column cannot). Fine for insert timestamps; see "Security notes". Other non-immutable expressions (`RAND()`, `NEWID()`, language-dependent string-to-date casts, `CAST(GETDATE() AS date)`) and expressions that also read columns (`DATEDIFF(day, x, GETDATE())`) still fail as before. `AS GETDATE() PERSISTED` is converted too, where SQL Server refuses it (error 4936). |
| `drop-listed-default.patch` | pl_handler.c | `sys.default_constraints` names a column default `DF_<table>_<oid>` (PostgreSQL defaults are not constraints and have no names). EF Core's DropColumn / AlterColumn reads that name and runs `ALTER TABLE t DROP CONSTRAINT [DF_t_12345]`, which failed. A DROP CONSTRAINT with a name of that form that is not a real constraint, and whose oid is a default of the same table, now drops the column default. Real constraints are dropped as before. |
| `index-rename.patch` | procedures.c | Babelfish stores an index under a name built from the index name and the table name and looks it up that way. After `sp_rename 'Old', 'New'` the indexes kept the old table name, so a following `sp_rename 'New.IX_Old_x', 'IX_New_x', 'INDEX'` or `DROP INDEX ... ON New` (both in EF Core migrations) failed. A table rename now renames its indexes to the new table's names. Indexes of constraints are not named that way and stay. A rename done on the PostgreSQL side (`ALTER TABLE ... RENAME`) does not rename them, so do not mix the two on one table. |
| `filestream-pathname.patch` | tsqlIface.cpp | `col.PathName()` and `t.col.PathName()` on a FILESTREAM column failed with 'schema "col" does not exist': the call parsed as function `PathName` in schema `col`. Babelfish keeps a `varbinary(max) FILESTREAM` column as a plain `varbinary(max)` (`escape_hatch_storage_options = 'ignore'`), so there is no file behind the value. The call becomes `CASE WHEN col IS NULL THEN NULL ELSE N'\\BABELFISH\FILESTREAM' END`: clients that read the column itself and only carry the path along work; opening the path (`SqlFileStream`, `OpenSqlFilestream`) does not. Only calls without arguments named `PathName`, and not when `col` is a real schema of the database (a function `dbo.PathName()` stays a call). See the FILESTREAM block in `init.sql`. |
| `temp-owner.patch` | hooks.c | For a login that is a `db_owner` member but not `dbo`, Babelfish hands every object it creates to the database owner role (`REASSIGN OWNED`) right after creation. For a `#temp` table or a table variable with an `IDENTITY` column the identity sequence was created and reassigned first, while the table stayed with the user, so the statement failed with "sequence must have same owner as table it is linked to" (later "no owned sequence found"). Objects in a temporary namespace (`#temp` tables, table variables, their sequences and types) and column defaults and constraints are no longer reassigned; they are session-private and dropped with the session. Permanent objects are reassigned as before. |
| `insert-exec-expr.patch` | gram-tsql-rule.y, gram-tsql-prologue.y.h, gram-tsql-epilogue.y.c | `INSERT ... EXEC (...)` took only a string literal: `INSERT INTO @t EXEC ('select ... from dbo.' + @tbl)` or `EXEC (@sql)` was a syntax error. A literal still runs as before; any other expression becomes a call of `sys.bbf_compat_insert_exec(@sql)` from `init.sql`, whose `EXEC (@sql)` hands its rows to the INSERT (needs `insert-exec-batch.patch`). Variables resolve like any procedure argument. |
| `insert-exec-tupdesc.patch` | PostgreSQL nodeModifyTable.c, functioncmds.c | Every `INSERT ... EXECUTE` left the target table's row descriptor pinned, and the server logged `WARNING: resource was not closed: TupleDesc` at the end of the transaction (one per statement, two when the rows came through a procedure call, e.g. `EXEC (@sql)` with `insert-exec-expr.patch`). Clients that show server messages got the warning with every such batch. The results were right; only the reference was not released. The slot made for the rows is now dropped when the rows end, and the procedure-call path releases its row type as the `DO` path already did. |
| `serialization-failure-1205.patch` | babelfishpg_tds error_mapping.txt | With `isolation_level_serializable` / `isolation_level_repeatable_read = 'pg_isolation'` a conflicting transaction fails with SQLSTATE 40001 ("could not serialize access due to read/write dependencies among transactions" / "... concurrent update" / "... concurrent delete"). That reached clients as the generic error 33557097, so retry logic written for SQL Server, which reports the same conflict by making one transaction the deadlock victim, did not retry. The three messages now map to 1205 (severity 13), like `deadlock detected`, and Babelfish treats them as batch- and transaction-aborting, as SQL Server does with 1205. Only the TDS module changes. |

| `tds8-strict.patch` | tdslogin.c, tdssecure.c, tds-secure-openssl.c, guc.c, guc.h, tds_secure.h | TDS 8.0 strict encryption (`Encrypt=Strict`, SQL Server 2022): Babelfish only knew TDS 7.x, where TLS is wrapped in PRELOGIN packets. The listener now peeks at the first byte of a connection; a TLS ClientHello (0x16) starts TLS at once with raw TLS records, then PRELOGIN (answered with ENCRYPT_NOT_SUP, as the connection is already encrypted) and LOGIN7 run inside TLS. LOGIN7 version 8.0 is handled as 7.4. ALPN `tds/8.0` is negotiated, TLS 1.3 is allowed (`TLSv1.3` added to `babelfishpg_tds.tds_ssl_max_protocol_version`; strict connections are always capped at 1.3), TLS 1.3 session tickets are off (SqlClient's native SNI fails on them). New setting `babelfishpg_tds.tds_ssl_strict_only` (sighup, default off) refuses connections that do not start with TLS. Needs `ssl=on` with a certificate (see "TLS and TDS 8.0 strict encryption"); without one a TLS-first connection is closed. TDS 7.x clients (`Encrypt=Optional` / `Mandatory` / `False`) keep the PRELOGIN-wrapped handshake, with one fix: each server handshake flight now goes out as one TDS message (4 KB PRELOGIN packets, EOM on the last), sent when OpenSSL flushes the BIO. Before, every OpenSSL write was its own message and OpenSSL's handshake buffer cuts records, so with a certificate chain over about 4 KB (a public CA's chain) Windows clients using SChannel (native SNI: SqlClient, ODBC, OLE DB) failed with SEC_E_INCOMPLETE_MESSAGE / SEC_E_INVALID_TOKEN. |

### MERGE limits

- Refused with an error, because PostgreSQL 17 cannot do them: `OUTPUT deleted.*` / `deleted.c` in a MERGE
  that updates (PostgreSQL 17 cannot return the row before an UPDATE), `MERGE TOP (n)`, more than one OUTPUT
  clause, `OUTPUT inserted.*` / `deleted.*` in a MERGE that both inserts and deletes, and `UPDATE SET @var = ...`
  or a method call in the SET list.
- Table hints are dropped. `WITH (HOLDLOCK)` does not serialise on the key range as on SQL Server: PostgreSQL
  locks the target rows MERGE matches but has no key-range locks, so two concurrent upserts of the same new key
  end in a unique-key violation (or a duplicate row, if the key has no unique index) instead of one waiting for
  the other. Keep a unique index on the MERGE key and retry on the error.
- MERGE runs with PostgreSQL 17 semantics. `WHEN NOT MATCHED BY SOURCE` is supported, and a target row matched
  twice is an error, as on SQL Server.

## init.sql

- `sys.babelfish_concat_wrapper*` made `IMMUTABLE`. Babelfish maps computed columns to Postgres
  generated columns, which accept only immutable functions, and T-SQL string `+` goes through these
  STABLE wrappers, so `Name AS ltrim(first) + ' ' + last` was rejected. The result depends only on the
  arguments; NULL semantics are unchanged.
- `sys.binary_checksum(varbinary)`: Babelfish has no `BINARY_CHECKSUM`. This one returns the first 4
  bytes of SHA2_256 as `int` and is immutable, so it can stand in a computed column. **The values
  differ from SQL Server's**; use it for change detection, not to compare with checksums computed on
  SQL Server.
- `sys.langid()` (`@@langid`): the SQL Server langid of the session language, so data keyed by
  `@@langid` keeps working. One expression with no `FROM`, so the planner inlines it: a join or index
  condition on `@@langid` reads a setting instead of calling a function per row. With
  `session-langid.patch` the body is only `current_setting('babelfishpg_tsql.langid')::smallint`;
  without it (`init.sql` checks for the setting) a `CASE` maps `babelfishpg_tsql.language`.
- T-SQL wrappers of `@@langid`: a scalar function whose whole body is `BEGIN RETURN @@langid END`
  (`smallint` or `int`, no parameters) is a pltsql function, which PostgreSQL never inlines, so a view
  joining on `langid = dbo.f()` called it once per row. The event trigger `bbf_compat_langid_inline`
  (on `CREATE` / `ALTER FUNCTION`) turns every such function into a SQL function `select sys.langid()`;
  `init.sql` also converts the ones that exist already. Only `pg_proc` changes: `OBJECT_DEFINITION`,
  `sys.sql_modules` and `sys.objects` (`FN`) still show the T-SQL function, and `DROP FUNCTION` and
  `CREATE FUNCTION` work as before. The original `pg_proc` values are kept in
  `sys.bbf_compat_langid_inlined`. The trigger also grants `EXECUTE` on each converted function to
  `PUBLIC` (it returns only the session language; the old ACL is kept in the table). PostgreSQL
  inlines a SQL function only for a user who may execute it, and checks a view's functions against
  the user of the view, not its owner. So a database whose views read another database's views
  called that database's function per row, and parallel workers failed with "permission denied for
  function". Known gap: `ALTER FUNCTION` on a converted function fails ("No
  existing TSQL procedure found"; Babelfish accepts only pltsql functions there): drop and create it.
- `sp_rename` without `@objtype`: SQL Server's inference (an object, else `table.column`, else
  `table.index`, else a user-defined type, else "No item by the given @objname could be found") is put in
  front of the stock procedure's body; it only looks the name up (no dynamic SQL). EF Core's RenameTable
  and plain `EXEC sp_rename 'dbo.Old', 'New'` need it. Rerunnable.
- `sp_helptext` (with `sp-helptext.patch`): one row per line with its CR LF, lines over 255 characters in
  255-character pieces, column `Text nvarchar(255)`, from `OBJECT_DEFINITION` (views, procedures,
  functions, triggers), so concatenating the rows gives the definition back exactly. `@columnname` is
  refused.
- `sp_MSforeachdb`: `@command1..3`, `@replacechar`, `@precommand` / `@postcommand`, for every database the
  caller can access, with the caller's rights. `[?]` becomes `QUOTENAME(name)`, a bare `?` the name with
  `'` doubled. `INSERT INTO @t EXEC sp_MSforeachdb ...` needs `insert-exec-batch.patch`. Known gap:
  Babelfish resolves a cross-database `[db].sys.x` reference only in DML statements, not in an `IF`
  condition, so `IF EXISTS (SELECT ... FROM [?].sys.tables ...)` finds nothing; `IF OBJECT_ID('[?].dbo.t',
  'U') IS NOT NULL` works on both servers.
- `sys.bbf_compat_insert_exec(@sql)` (with `insert-exec-expr.patch`): runs `EXEC (@sql)` so that
  `INSERT ... EXEC (<expression>)` gets its rows. Caller's rights, no `SECURITY DEFINER`.
- FILESTREAM (with `filestream-pathname.patch`): `sys.filegroups` also lists a FILESTREAM filegroup (type
  `FD`) and `sys.database_files` (empty in Babelfish) a FILESTREAM file (type 2), so a client that checks
  for FILESTREAM support before using such a column finds it. `GET_FILESTREAM_TRANSACTION_CONTEXT()`
  returns NULL (no files, so no token; SQL Server's answer outside a transaction). Every database then
  reports FILESTREAM: leave this block out if no client should use FILESTREAM columns. The column itself
  needs no patch: `escape_hatch_storage_options` and `escape_hatch_rowguidcol_column` (both `'ignore'` in
  `start.sh`) keep it as `varbinary(max)` and drop `ROWGUIDCOL`; `NEWSEQUENTIALID()` works as its default.
- `sp_tablecollations_100` (SqlBulkCopy calls it once per destination table): the stock procedure filters
  `sys.spt_tablecollations_view` on `oid::integer`, so every call evaluated `sys.all_columns` for all
  databases (~15-20 ms). It now reads `sys.bbf_compat_spt_tablecollations_view` (same filters and expressions, raw
  oid) by index (~1 ms). Output identical (606 objects, 10207 columns compared over TDS).
- `OBJECTPROPERTYEX`: the stock function first checks `EXISTS (... FROM sys.all_objects WHERE object_id = id)`,
  which scans every catalog with a privilege check per row because `object_id` is a cast of the oid (~7 s per
  call on a database with 9,000 objects). SSMS calls `OBJECTPROPERTYEX(object_id, 'IsSchemaBound')` once per
  view when the Views node is expanded, so the node seemed to hang (279 views: about half an hour). The check
  is now `sys.bbf_compat_object_visible(id)`: `sys.all_objects`' filters (an object of `sys` or of the current
  database, the same privilege checks, triggers by their `pg_trigger` oid) applied to that one oid through the
  catalog indexes (~0.7 ms). The C `OBJECTPROPERTY` alone is not enough: it answers for functions of other
  databases. `BaseType` keeps the stock lookup. Same answers as `sys.all_objects` for all 92,394 catalog oids
  in two databases; the SSMS Views query took 3.1 s.
- SSMS's Tables node (`sys.tables` and `OBJECTPROPERTY(..., 'OwnerId')`): `sys.table_types_internal`, which
  `sys.tables`, `sys.all_objects`, `sys.types` and `sys.table_types` use to leave out the tables of table types,
  joined `pg_depend` on `objid` alone, so the index (which starts with `classid`) could not be used: ~15 ms per
  table, 7 s per read of `sys.tables` on a database with 450 tables. The view is replaced with the same query plus
  `classid = pg_class` (every such dependency has it, so no row changes): 43 ms. With `sys.tables` that cheap the
  planner ran SSMS's owner join (`principal_id = ISNULL(principal_id, OBJECTPROPERTY(object_id, 'OwnerId'))`) as a
  nested loop, calling the C `OBJECTPROPERTY` (~33 ms) for every table x principal pair. `sys.objectproperty` is
  now a plpgsql wrapper with `COST 1000`: `OwnerId` of a table or view is answered from the catalogs (the schema
  owner when the object is visible, else NULL, as the C function answers; same results for 1,057 tables and
  views), everything else goes to the C function (`sys.bbf_compat_objectproperty_c`). SSMS's Tables query: 21 s
  before, 0.5 s after; the Views query 2 s. Ship the two together: the view alone made the Tables query slower.
- `sys.all_columns` (SSMS's Columns node): the stock view calls `has_column_privilege('schema.table', 'column',
  ...)` by name for every column of every database before it keeps the current database's (3.3 s for a full read
  with 107k columns on the server). The check is now by oid and attnum and runs only on the columns of `sys` and
  the current database's schemas, which a fenced subquery picks first (the `CASE` on `s.oid` stops the planner
  from pushing the check down to the `pg_attribute` scan): 0.33 s, same rows in grafitex and master. SSMS's
  Columns query for one table: 3.7 s before, 0.9 s after; the rest is other catalog views (indexes, keys).

None of these is `SECURITY DEFINER`.

On an existing data volume (a new image on the old volume), `start.sh` applies `init.sql` by itself when it
differs from the one applied last: the SHA-256 of the applied file is kept in `<data>/init.sql.sha256`. It
runs in one transaction with Postgres TCP closed, before the server starts for clients. If it fails, nothing
changes, the container log says `start.sh: WARNING init.sql failed`, the server starts with the old objects,
and the next start tries again. Volumes made before this have no hash file, so the first start of a new image
applies `init.sql` once. The session language is not part of it: set it with
`ALTER SYSTEM SET babelfishpg_tsql.language = '...'` + `select pg_reload_conf()`.

## Security notes

A review of the patches and `init.sql` found no privilege escalation; nothing in `init.sql` runs with
elevated rights. Two low-severity behaviour differences remain, by design:

- **`sp_helptext` shows definitions to anyone with SELECT / EXECUTE on the object.** It uses Babelfish's
  `OBJECT_DEFINITION`, which is gated by the object privilege, not by SQL Server's VIEW DEFINITION, and
  Babelfish does not honour `WITH ENCRYPTION` (it stores the text in clear). `sp_helptext` adds no access:
  `sys.sql_modules` and `OBJECT_DEFINITION()` already return the same text to the same login in stock
  Babelfish. It only answers for the current database. If module source is confidential in your setup, do
  not rely on `WITH ENCRYPTION` on Babelfish.
- **Columns converted by `computed-default.patch` are writable.** On SQL Server `[Created] AS GETDATE()`
  cannot be the target of INSERT or UPDATE, so it is tamper-proof for every login. Here any login with
  INSERT / UPDATE on the table can set it. If you rely on such columns as audit stamps, add a trigger that
  rejects explicit values.

The superuser password has no default (`-p` is required on the first start) and is passed to psql as a
variable, not spliced into SQL.

## Tests

Run on x64 in throwaway containers, against a baseline image built the same way without the six patches
added in this update (`tsql-merge`, `sp-helptext`, `insert-exec-batch`, `computed-default`,
`drop-listed-default`, `index-rename`) and without the new init.sql blocks:

- PostgreSQL `make check`: 227/227 passed; isolation suite: 118/118 passed (both images, including the
  PostgreSQL MERGE tests).
- Babelfish JDBC test suite (3598 test files, multi-db): 144 failing files on the baseline (unsupported
  features such as spatial types and linked servers, environment-dependent output). With the patches, 5
  further files differ, all because of intended behaviour changes:
  - `4936_2`, `Test-Computed-Columns-vu-verify`: a computed column `AS GETDATE()` is now accepted (see
    `computed-default.patch`); the tests expect the old error.
  - `Test-sp_rename-vu-verify`: `sp_rename` without `@objtype` now reports SQL Server's "No item by the given
    @objname could be found" instead of "Please provide @objtype".
  - `db_owner-vu-verify`: index names now follow a renamed table (`index-rename.patch`).
  - `PARTITION-vu-cleanup`: the test renames a table with `sp_rename` and back with a PostgreSQL-side
    `ALTER TABLE ... RENAME`, which does not rename the indexes (see `index-rename.patch`).
- The first run found two regressions, both fixed before publishing: a schema-qualified MERGE target or
  source outside `master` was not mapped to the database's schema, and `computed-default` converted every
  column-free volatile expression (now limited to the current date/time functions).
- Application checks, on the final build: MERGE upserts (with HOLDLOCK, on views with INSTEAD OF triggers,
  cross-database), EF Core batched inserts through MERGE ... OUTPUT INTO, a real application's 80 EF Core
  migrations on an empty database with the stock SQL Server provider (DropColumn, RenameTable / RenameIndex,
  computed GETDATE columns), `sp_helptext`, `sp_MSforeachdb` under INSERT EXEC.

FILESTREAM update (`filestream-pathname.patch` and the FILESTREAM block in `init.sql`), on x64:

- The image with all patches builds; a fresh container starts and runs `init.sql`.
- A SqlClient program running a real application's attachment SQL (FILESTREAM detection,
  `GET_FILESTREAM_TRANSACTION_CONTEXT()`, `[Data].PathName()` next to `Data`) stored and read back values
  from 0 bytes to 8 MB with identical SHA-256; list, update, delete and CHECKPOINT work, as a
  non-superuser `db_owner` login too.
- The PostgreSQL and Babelfish JDBC suites were not rerun for this update.

Temp-table owner and INSERT ... EXEC (expression) update (`temp-owner.patch`, `insert-exec-expr.patch`,
`sys.bbf_compat_insert_exec` in `init.sql`):

- All patches apply in name order to fresh 5.6.0 / PG 17.10 sources; the image builds on arm64, and an x64
  build with the same patches ran the tests below.
- As a `db_owner` login that is not `dbo`: table variables and `#temp` tables with `IDENTITY` columns create,
  insert and read; tables, procedures and views created by that login still end up owned by the database
  owner, as before.
- `INSERT INTO @t EXEC (...)` with a concatenation, a variable and a literal, inside and outside procedures and
  transactions, and `INSERT ... EXEC proc args`, return the expected rows.
- Full rerun on x64 with this repository as published (all 20 patches, `init.sql`): PostgreSQL `make check`
  227/227, isolation 118/118. Babelfish JDBC suite (3598 files, multi-db): 148 failing files. Against the
  previous build, 3 newly failing files are the intended FILESTREAM catalog rows (`sys-database_files`,
  `sys-database_files-vu-verify`, `sys-filegroups-vu-verify`: one extra FILESTREAM file / filegroup row);
  4 files now pass that failed there only because of a private init script of that build. No file fails
  because of `temp-owner.patch` or `insert-exec-expr.patch`.

INSERT ... EXECUTE descriptor leak update (`insert-exec-tupdesc.patch`), on x64 with all 21 patches:

- PostgreSQL `make check` 227/227, isolation 118/118.
- Babelfish JDBC suite (3598 files, multi-db): the same 148 failing files as the previous build, none new.
- Over TDS (sqlcmd), against the previous build: `INSERT ... EXEC` with a literal, an N-literal and a variable, into table variables and `#temp` tables, zero and 5000 rows, procedures with arguments and a column list, inside committed and rolled-back transactions, after an error caught by TRY / CATCH, and 200 times in a loop return the same results on both builds. The previous build logged 421 "resource was not closed" warnings for that script, this one none. A nested `INSERT ... EXEC` is still refused, as on SQL Server.

TDS 8.0 strict update (`tds8-strict.patch`, `start.sh` TLS options), locally on x64 Docker Desktop
(Windows client, Microsoft.Data.SqlClient 7.1.2, both native and managed SNI):

- `Encrypt=Strict` with the server certificate pinned connects (`encrypt_option` TRUE); an untrusted
  certificate, `TrustServerCertificate=true` under Strict, and pinning a different certificate are refused
  by the client.
- `Encrypt=Mandatory` and `Encrypt=Optional` (TDS 7.4) still connect; with `TDS_STRICT_ONLY=on` they are
  refused and the server logs why.
- `openssl s_client` and .NET `SslStream`: TLS 1.3 and 1.2 handshakes with ALPN `tds/8.0`.
- Not run yet: the PostgreSQL and Babelfish JDBC suites with this patch.

## Licence

- `Dockerfile`, `start.sh`, `init.sql`: MIT, see `LICENSE` (based on jonathanpotts/docker-babelfishpg,
  MIT).
- `patches/`: each patch is released under the licence of the files it changes: Apache 2.0 for
  `contrib/babelfishpg_*` (`LICENSE-APACHE-2.0`) and the PostgreSQL licence for the PostgreSQL source
  (`LICENSE-POSTGRESQL`).
- Babelfish itself is downloaded from the upstream tags at build time and keeps its own licences.
