#' Rows of a repeating table, with unique row keys
#'
#' @description
#' Selects the terminal cells of one `RDB_TABLE` from `FLATXML` and gives each
#' cell the `TABLE_ID` of the row it belongs to, ready for the pivot in
#' [build_rdb_table()].
#'
#' `FLATXML.TABLE_ID` comes from the **last** repeat index in an xpath
#' ([get_table_id()]). When a group repeats inside a document or group that
#' also repeats, rows from different copies share it:
#' `IRS990TScheduleA[1]/OfficerDirTrstCompGrp[2]` and
#' `IRS990TScheduleA[3]/OfficerDirTrstCompGrp[2]` are both `TID-000-000-002`,
#' and the pivot keeps one value per cell (EF2-13). This function:
#'
#' 1. finds the table's row group: for each xpath, the deepest element above
#'    the field that carries a repeat index in any filing of this database;
#' 2. keeps every existing `TABLE_ID` where each one covers a single row
#'    group instance (all tables without nesting, and every filing with one
#'    copy of the outer document);
#' 3. renumbers, in document order, the rows of a filing where one `TABLE_ID`
#'    covers more than one instance (`TID-000-000-001`, `-002`, ...);
#' 4. adds `PARENT_ID` when the row group has a repeating ancestor: the repeat
#'    index of that ancestor, in the `TABLE_ID` format, so a nested row can be
#'    joined to its parent row (for example the Schedule A copy in
#'    `TA-P01-T01`). It is `TID-000-000-000` when the filing has one copy of
#'    the ancestor, which matches the parent table's `TABLE_ID` for that copy.
#'
#' A field repeated inside one row (a list-valued field, such as several state
#' codes) stays in that row; the pivot then keeps one of its values, as before.
#'
#' `PARENT_ID` is the ancestor's index in the XML. It equals the parent table's
#' `TABLE_ID` unless the parent table was itself renumbered (a group nested two
#' repeating levels deep).
#'
#' @param table_name `RDB_TABLE` to select.
#' @param year Year label of the database.
#' @param con DBI connection to the DuckDB database.
#' @param db_prefix Database name prefix (default `"EFILE"`); the table is read
#'   as `<db_prefix><year>.FLATXML`.
#' @return A lazy table with `OBJECTID`, `TABLE_ID`, `PARENT_ID` (only when the
#'   row group has a repeating ancestor), `VARIABLE_NAME` and `VALUE`.
#' @seealso [build_rdb_table()]
#' @export
table_rows <- function( table_name, year, con, db_prefix = "EFILE" ) {
  fx  <- paste0( db_prefix, year, ".FLATXML" )
  tbl_lit <- DBI::dbQuoteString( con, table_name )

  # 1. repeat structure: which path positions carry an index, per XPATH2
  pat <- DBI::dbGetQuery( con, sprintf(
    "SELECT DISTINCT XPATH2, regexp_replace(XPATH, '\\[[0-9]+\\]', '[*]', 'g') AS pat
       FROM %s WHERE RDB_TABLE = %s AND TYPE = 'terminal' AND XPATH LIKE '%%[%%'", fx, tbl_lit ) )
  grp <- data.frame( XPATH2 = character(), k = integer(), nested = logical() )
  if ( nrow( pat ) ) {
    # positions (in string_split(XPATH, '/')) that carry an index, pooled over
    # the filings for each XPATH2; the field itself (the last element) is left
    # out, so a list-valued field does not start a row of its own
    parts   <- strsplit( pat$pat, "/", fixed = TRUE )
    starred <- lapply( parts, function( p ) which( endsWith( p[ -length( p ) ], "[*]" ) ) )
    pos     <- lapply( split( starred, pat$XPATH2 ), function( s ) sort( unique( unlist( s ) ) ) )
    pos     <- pos[ lengths( pos ) > 0 ]
    if ( length( pos ) ) {
      grp <- data.frame( XPATH2 = names( pos ),
                         k = vapply( pos, max, 1L ),
                         nested = vapply( pos, function( p ) length( p ) > 1, TRUE ) )
    }
  }

  plain <- sprintf( "SELECT OBJECTID, TABLE_ID, VARIABLE_NAME, VALUE FROM %s
                      WHERE RDB_TABLE = %s AND TYPE = 'terminal'", fx, tbl_lit )
  if ( ! nrow( grp ) ) return( dplyr::tbl( con, dplyr::sql( plain ) ) )

  tmp <- paste0( "ef2_row_groups_", gsub( "[^A-Za-z0-9]", "_", table_name ) )
  DBI::dbWriteTable( con, tmp, grp, temporary = TRUE, overwrite = TRUE )
  has_parent <- any( grp$nested )

  tid <- function( x ) sprintf(
    "'TID-' || substr(lpad(%1$s, 9, '0'), 1, 3) || '-' || substr(lpad(%1$s, 9, '0'), 4, 3) || '-' || substr(lpad(%1$s, 9, '0'), 7, 3)", x )
  parent_sql <- if ( has_parent ) sprintf( "%s AS PARENT_ID,", tid(
    "coalesce(nullif(regexp_extract(i.par, '\\[([0-9]+)\\][^\\[]*$', 1), ''), '0')" ) ) else ""

  q <- sprintf( "
    WITH s AS (
      SELECT f.OBJECTID, f.TABLE_ID, f.VARIABLE_NAME, f.VALUE,
             CAST(f.\"ORDER\" AS BIGINT) AS ord, string_split(f.XPATH, '/') AS parts, g.k
        FROM %1$s f LEFT JOIN %2$s g ON f.XPATH2 = g.XPATH2
       WHERE f.RDB_TABLE = %3$s AND f.TYPE = 'terminal'),
    i AS (
      SELECT *,
             CASE WHEN k IS NULL THEN '' ELSE array_to_string(parts[1:k], '/') END AS inst,
             CASE WHEN k IS NULL THEN '' ELSE array_to_string(parts[1:k - 1], '/') END AS par
        FROM s),
    bad AS (
      SELECT DISTINCT OBJECTID FROM i GROUP BY OBJECTID, TABLE_ID HAVING count(DISTINCT inst) > 1),
    r AS (
      SELECT OBJECTID, inst, min(ord) AS o FROM i WHERE OBJECTID IN (SELECT OBJECTID FROM bad) GROUP BY ALL),
    rk AS (
      SELECT OBJECTID, inst, CAST(row_number() OVER (PARTITION BY OBJECTID ORDER BY o) AS VARCHAR) AS n FROM r)
    SELECT i.OBJECTID,
           CASE WHEN rk.n IS NULL THEN i.TABLE_ID ELSE %4$s END AS TABLE_ID,
           %5$s
           i.VARIABLE_NAME, i.VALUE
      FROM i LEFT JOIN rk ON i.OBJECTID = rk.OBJECTID AND i.inst = rk.inst",
    fx, tmp, tbl_lit, tid( "rk.n" ), parent_sql )
  dplyr::tbl( con, dplyr::sql( q ) )
}
