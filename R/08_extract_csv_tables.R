
#' Flatten a logical RDB table into wide format from FLATXML
#'
#' @param table_name Character table identifier in the concordance.
#' @param year Integer year.
#' @param con DBI connection to DuckDB.
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#' @return A lazy tibble (dbplyr) that can be `collect()`ed.
#' @export
flatten_table <- function( table_name, year, con, db_prefix = "EFILE" ) {
  fn <- paste0( db_prefix, year, ".FLATXML" )
  db <- dplyr::tbl( con, fn )
  wide_00 <- db %>%
    dplyr::filter( .data$TYPE == "terminal" ) %>% 
    dplyr::filter( .data$RDB_TABLE == table_name ) %>%
    dplyr::select( .data$OBJECTID, .data$VARIABLE_NAME, .data$VALUE ) %>%
    tidyr::pivot_wider(
      names_from = .data$VARIABLE_NAME, 
      values_from = .data$VALUE,
      values_fill = ""
    )
  return( wide_00 )
}

#' Add KEYS columns to a flattened table
#'
#' @param db_tbl Lazy tibble (or data frame).
#' @param table_name Character table id.
#' @param year Integer year.
#' @param cc_file Concordance crosswalk data frame.
#' @param con DBI connection.
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#' @return A tibble with KEYS columns relocated first.
#' @export
add_keys <- function( db_tbl, table_name, year, cc_file, con, db_prefix = "EFILE" ) {
  keys   <- dplyr::tbl( con, paste0( db_prefix, year, ".KEYS" ) )
  db_tbl <- dplyr::right_join( keys, db_tbl, by = "OBJECTID" )

  new.order <- cc_file %>%
    dplyr::filter( .data$rdb_table == table_name ) %>%
    dplyr::arrange( .data$location_code_family, .data$xpath ) %>%
    dplyr::pull( .data$variable_name ) %>%
    base::unique()

  new.order <- new.order[ new.order %in% colnames( db_tbl ) ]
  key.names <- colnames( keys )
  db_tbl <- db_tbl %>% dplyr::relocate( c( key.names, new.order ) )
  return( db_tbl )
}

#' SQL deriving each filing's tax-exempt status as one string
#'
#' One row per 990 / 990-EZ filing that declares a status, with
#' `F9_00_ORG_EXEMPT_TYPE` set to `"501c2"` … `"501c29"`, `"4947a1"` or `"527"`.
#' Reads only `FLATXML` and `ATTRIBUTES`, so it works on any built
#' archive without re-parsing XML. See EF2-12.
#'
#' Three encodings are reconciled:
#' * 501(c) other than (3): the subsection number is an XML *attribute*
#'   (`typeOf501cOrganization` TY2009-2012, `organization501cTypeTxt` TY2013+),
#'   held in `ATTRIBUTES` and in no published table.
#' * 501(c)(3): a checkbox element from TY2010. TY2009 has no such checkbox and
#'   (c)(3) filers write `"3"` into the subsection attribute instead, so the
#'   attribute branch yields `"501c3"` there too.
#' * 4947(a)(1) and 527: checkbox elements. 527 has never been selected in
#'   TY2009-2024 and is carried in case a schema ever produces one.
#'
#' A string rather than an integer, because 4947 and 527 are IRC sections, not
#' 501(c) subsections. The values match the `TaxStatus` naming in Giving
#' Tuesday's index.
#'
#' The `CASE` branches are ordered but never compete: across TY2009-2024 no
#' filing selects more than one status. A checkbox counts as ticked when it is
#' present and not an explicit negative (`"0"`, `"false"`, `"n"`, `"no"`); every
#' observed value is `"X"`. Every path step accepts an optional `irs:` prefix
#' (EF2-11).
#'
#' A filing carrying more than one distinct subsection value keeps all of them,
#' sorted and joined with `";"` (e.g. `"501c4;501c6"`), rather than having one
#' picked silently (cf. EF2-3). None has been observed in TY2009-2024.
#'
#' @param year Integer tax year; tables are read as `<db_prefix><year>.FLATXML` and
#'   `<db_prefix><year>.ATTRIBUTES`.
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#' @return A character string of SQL.
#' @keywords internal
exempt_type_sql <- function( year, db_prefix = "EFILE" ) {
  db <- paste0( db_prefix, year )
  N  <- "(irs:)?"
  form <- sprintf( "^/%sReturn/%sReturnData/%sIRS990(EZ)?/", N, N, N )
  part <- sprintf( "(%sForm990PartI/)?", N )
  re_sub  <- sprintf( "%s%sOrganization501c(Ind)?$", form, N )
  re_c3   <- sprintf( "%s%sOrganization501c3(Ind)?$", form, N )
  re_a1   <- sprintf( "%s%s%sOrganization4947a1(NotPFInd)?$", form, part, N )
  re_527  <- sprintf( "%s%s%sOrganization527(Ind)?$", form, part, N )
  re_any  <- sprintf( "%s%s%sOrganization(501c3(Ind)?|4947a1(NotPFInd)?|527(Ind)?)$",
                      form, part, N )

  sprintf( "
WITH sub AS (
  SELECT OBJECTID,
    array_to_string(list_sort(list_distinct(list('501c' || trim(attr_value)))), ';') AS subsection
  FROM %s.ATTRIBUTES
  WHERE attr_name IN ('organization501cTypeTxt', 'typeOf501cOrganization')
    AND regexp_matches(xpath, '%s')
    AND trim(attr_value) <> ''
  GROUP BY OBJECTID ),
ind AS (
  SELECT OBJECTID,
    bool_or(regexp_matches(XPATH2, '%s')) AS c3,
    bool_or(regexp_matches(XPATH2, '%s')) AS a1,
    bool_or(regexp_matches(XPATH2, '%s')) AS s527
  FROM %s.FLATXML
  WHERE TYPE = 'terminal'
    AND regexp_matches(XPATH2, '%s')
    AND trim(VALUE) <> ''
    AND lower(trim(VALUE)) NOT IN ('0', 'false', 'n', 'no')
  GROUP BY OBJECTID )
SELECT coalesce(sub.OBJECTID, ind.OBJECTID) AS OBJECTID,
  CASE WHEN sub.subsection IS NOT NULL THEN sub.subsection
       WHEN ind.c3   THEN '501c3'
       WHEN ind.a1   THEN '4947a1'
       WHEN ind.s527 THEN '527'
  END AS F9_00_ORG_EXEMPT_TYPE
FROM sub FULL JOIN ind ON sub.OBJECTID = ind.OBJECTID",
    db, re_sub, re_c3, re_a1, re_527, db, re_any )
}

#' Add `F9_00_ORG_EXEMPT_TYPE` to the 990 header table
#'
#' Joins the status derived by [exempt_type_sql()] onto the header table and
#' places it after the `F9_00_EXEMPT_STAT_*` checkboxes it summarises. It lives
#' here rather than in `KEYS` so that only `F9-P00-T00-HEADER` changes, and so
#' that existing archives gain it on a table rebuild, with no re-parse.
#'
#' @param db_tbl Lazy tibble of the header table, with `OBJECTID`.
#' @param year Integer tax year.
#' @param con DBI connection.
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#' @return `db_tbl` with `F9_00_ORG_EXEMPT_TYPE` added.
#' @export
add_exempt_type <- function( db_tbl, year, con, db_prefix = "EFILE" ) {
  et <- dplyr::tbl( con, dplyr::sql( exempt_type_sql( year, db_prefix ) ) )
  db_tbl <- dplyr::left_join( db_tbl, et, by = "OBJECTID" )

  stat <- grep( "^F9_00_EXEMPT_STAT_", colnames( db_tbl ), value = TRUE )
  if ( length( stat ) > 0 ) {
    db_tbl <- dplyr::relocate( db_tbl, "F9_00_ORG_EXEMPT_TYPE",
                               .after = dplyr::all_of( utils::tail( stat, 1 ) ) )
  }
  return( db_tbl )
}

#' Build a structured wide table and optionally export to CSV/S3
#'
#' `F9-P00-T00-HEADER` also gains the derived `F9_00_ORG_EXEMPT_TYPE`; see
#' [add_exempt_type()].
#'
#' @param table_name Character table id.
#' @param year Integer year.
#' @param con DBI connection.
#' @param cc_file Concordance crosswalk.
#' @param post_to_s3 Logical, if TRUE write to S3 using DuckDB COPY.
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#' @param output One of `"csv"` (default, unchanged behaviour), `"parquet"`, or
#'   `"both"`. Both formats are written from one materialised temp table, so the
#'   Parquet file is never a re-parse of the CSV. See [write_table_output()].
#' @param ... Further arguments passed to [write_table_output()], e.g.
#'   `normalize_empty`, `sort_key`, `row_group_size`.
#' @return Invisibly the lazy tibble.
#' @export
build_table <- function( table_name, year, con, cc_file, post_to_s3 = FALSE, db_prefix = "EFILE",
                         output = c( "csv", "parquet", "both" ), ... ) {

  output  <- match.arg( output )
  wide_00 <- flatten_table( table_name = table_name, year = year, con = con, db_prefix = db_prefix )
  wide_00 <- add_keys( db_tbl = wide_00, table_name = table_name, year = year, cc_file = cc_file, con = con,
                       db_prefix = db_prefix )
  if ( table_name == "F9-P00-T00-HEADER" ) {
    wide_00 <- add_exempt_type( db_tbl = wide_00, year = year, con = con, db_prefix = db_prefix )
  }

  dest <- if ( post_to_s3 ) s3_public_base() else "CSV/"
  write_table_output( db_tbl = wide_00, table_name = table_name, year = year,
                      con = con, output = output, dest = dest, ... )

  return( invisible( wide_00 ) )
}

#' Build an RDB table from multiple header variants
#'
#' @param table_name Character table id.
#' @param year Integer year.
#' @param TABLE.HEADERS Named list of header xpaths per table. Used only when
#'   `selection = "header"`; the default path ignores it.
#' @param selection Row-selection strategy. `"rdb_table"` (default) filters on
#'   the `RDB_TABLE` column assigned during flattening -- exact, and immune to
#'   the header-prefix collisions described in EF2-6. `"header"` reproduces the
#'   legacy unanchored regex, for diffing old against new output only.
#' @param con DBI connection.
#' @param cc_file Concordance crosswalk.
#' @param post_to_s3 Logical export flag.
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#' @param output One of `"csv"` (default, unchanged behaviour), `"parquet"`, or
#'   `"both"`. Both formats are written from one materialised temp table, so the
#'   Parquet file is never a re-parse of the CSV. See [write_table_output()].
#' @param ... Further arguments passed to [write_table_output()], e.g.
#'   `normalize_empty`, `sort_key`, `row_group_size`.
#' @return Invisibly the lazy tibble.
#' @export
build_rdb_table <- function( table_name, year, TABLE.HEADERS, con, cc_file,
                             post_to_s3 = FALSE, db_prefix = "EFILE",
                             selection = c( "rdb_table", "header" ),
                             output = c( "csv", "parquet", "both" ), ... ) {

  output <- match.arg( output )

  selection <- match.arg( selection )
  db <- dplyr::tbl( con, paste0( db_prefix, year, ".FLATXML" ) )

  if ( selection == "rdb_table" ) {
    # RDB_TABLE is assigned during flattening from the concordance, so every
    # xpath resolves to exactly one table and selection cannot collide.
    #
    # This replaces an unanchored grepl() over TABLE.HEADERS. Because IRS part
    # names are Roman-numeral based, headers were routinely substrings of one
    # another -- Form990ScheduleRPartI matches PartII, PartIII and PartIV -- so
    # a table silently absorbed other tables rows. Measured on SR-P01 terminal
    # cells: TY2012 7,477,128 by header regex against 156,696 by RDB_TABLE;
    # TY2024 identical either way. 31 collisions across 17 tables in total.
    # See dev/UPSTREAM-ISSUES.md EF2-6 and dev/PLAN-fix-build-rdb-table.md.
    #
    # table_rows() also makes TABLE_ID unique where a group repeats inside a
    # repeating document (EF2-13, Schedule K copies; 990-T Schedule A) and adds
    # PARENT_ID for such nested tables.
    rows <- table_rows( table_name = table_name, year = year, con = con, db_prefix = db_prefix )
  } else {
    # LEGACY, retained only to reproduce pre-fix output for diffing.
    # The regex MUST be built outside the filter: dbplyr cannot translate
    # paste0(collapse=) to SQL, so an inline paste0 fails at execution.
    hd <- gsub( "//", "/", TABLE.HEADERS[[ table_name ]] )
    xpath_versions <- paste0( hd, collapse = "|" )
    rows <- db %>%
      dplyr::filter( grepl( xpath_versions, .data$XPATH2 ) ) %>%
      dplyr::filter( .data$TYPE == "terminal" ) %>%
      dplyr::select( .data$OBJECTID, .data$TABLE_ID, .data$VARIABLE_NAME, .data$VALUE )
  }

  wide_xx <- rows %>%
    tidyr::pivot_wider(
      names_from = .data$VARIABLE_NAME, 
      values_from = .data$VALUE,
      values_fill = "" )  

  keys <- dplyr::tbl( con, paste0( db_prefix, year, ".KEYS" ) )
  key.names <- colnames( keys )
  wide_xx <- dplyr::right_join( keys, wide_xx, by = "OBJECTID" )

  new.order <- cc_file %>%
    dplyr::filter( .data$rdb_table == table_name ) %>%
    dplyr::arrange( .data$location_code_family, .data$xpath ) %>%
    dplyr::pull( .data$variable_name ) %>%
    unique()

  new.order <- new.order[ new.order %in% colnames( wide_xx ) ]

  # Under selection = "rdb_table" every surviving column must be a key, TABLE_ID
  # or a concordance variable. That was NOT true of the header regex: xpaths
  # absent from the concordance fell back to the raw XML element name and rode
  # in as stray columns -- AddressOfContractor is column 30 of the published
  # F9-P07-T02-CONTRACTORS-2012.CSV. Warn rather than stop; a surprise here is
  # worth surfacing but not worth aborting a multi-year rebuild over.
  row.keys <- intersect( c( "TABLE_ID", "PARENT_ID" ), colnames( wide_xx ) )
  stray <- setdiff( colnames( wide_xx ), c( key.names, row.keys, new.order ) )
  if ( length( stray ) ) {
    warning( sprintf( "%s-%s: %d column(s) not in the concordance: %s",
                      table_name, year, length( stray ),
                      paste( stray, collapse = ", " ) ), call. = FALSE )
  }

  wide_xx <- wide_xx %>% dplyr::relocate( dplyr::all_of( c( key.names, row.keys, new.order ) ) )

  dest <- if ( post_to_s3 ) s3_public_base() else "CSV/"
  write_table_output( db_tbl = wide_xx, table_name = table_name, year = year,
                      con = con, output = output, dest = dest, ... )

  return( invisible( wide_xx ) )
}




#' Extract All IRS 990 Tables from DuckDB Databases
#'
#' @description
#' Iterates over a set of DuckDB database files, one per tax year, and extracts
#' all tables defined in the IRS 990 efile schema. The function builds both
#' header tables T00 and data tables T01 to T99 for each year, saving
#' them into the database as flat relational tables.
#'
#' @details
#' The working directory (`wd`) should contain subdirectories named for each tax year,
#' and each of those subdirectories must include a DuckDB file such as
#' "EFILE2024.duckdb". The function calls helper functions like
#' `build_table()` and `build_rdb_table()` to populate these databases.
#'
#' @param wd Character. Base working directory containing yearly subfolders with
#'   DuckDB databases.
#' @param years Integer vector. Tax years to process (e.g., 2009:2024).
#' @param table_names Character vector of IRS 990 table names (defaults to
#'   [get_table_names()] if not supplied).
#' @param ccf Data frame. Concordance crosswalk used for variable alignment.
#' @param table_headers Data frame. Output of `get_table_headers()`, providing
#'   schema details for relational table construction.
#' @param output One of `"csv"` (default, unchanged behaviour), `"parquet"`, or
#'   `"both"`. Passed through to [build_table()] and [build_rdb_table()], which
#'   write both formats from one materialised temp table.
#' @param ... Further arguments passed to [write_table_output()].
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#'
#' @return Invisibly, a character vector of the files written into `wd/CSV`.
#'
#' @examples
#' \dontrun{
#' extract_csv_tables(
#'   wd = "C:/Users/jdlec/DATA/DUCKDB_2025",
#'   years = 2009:2024
#' )
#'
#' # publish both formats in one pass over the databases
#' extract_csv_tables(
#'   wd     = "C:/Users/jdlec/DATA/DUCKDB_2025",
#'   years  = 2009:2024,
#'   output = "both"
#' )
#' }
#'
#' @export
extract_csv_tables <- function(wd,
                               years,
                               table_names = NULL,
                               ccf = NULL,
                               table_headers = NULL,
                               output = c( "csv", "parquet", "both" ),
                               db_prefix = "EFILE",
                               ...) {

  output <- match.arg( output )

  # ---- Input validation ----
  dir.create(file.path(wd,"CSV"),showWarnings=FALSE)
  if (!dir.exists(wd)) stop("Directory not found: ", wd)
  if (missing(years) || length(years) == 0) stop("Please supply one or more years.")
  if (is.null(table_names)) {
    table_names <- get_table_names()
    message("Using default table names from get_table_names()")
  }
  if (is.null(ccf)) { 
    ccf <- get_concordance()
    message("Using get_concordance() to generate ccf.") 
  }
  if (is.null(table_headers)) {
    table_headers <- get_table_headers()
    message("Using default table headers from get_table_headers()")
  }

  # ---- Split tables by type ----
  tk  <- split_table_names(table_names)
  t00 <- tk$t00
  t01 <- tk$t01

  # ---- Main loop ----
  for (year in years) {
    db_file <- file.path(wd, year, paste0(db_prefix, year, ".duckdb"))

    if (!file.exists(db_file)) {
      warning("Database not found for year ", year, ": ", db_file)
      next
    }

    message("Processing tax year ", year, " ...")

    con <- DBI::dbConnect(duckdb::duckdb(), dbdir = db_file)

    # Build header tables
    message("  Building header tables (T00)")
    purrr::walk(t00, build_table, year, con, ccf, output = output, db_prefix = db_prefix, ...)

    # Build relational data tables
    message("  Building data tables")
    purrr::walk(t01, build_rdb_table, year, table_headers, con, ccf,
                output = output, db_prefix = db_prefix, ...)

    DBI::dbDisconnect(con)
    gc()

    message("Completed: ", year)
  }

  message("Process complete for ", length(years), " years.")
  
  csv_files <- list.files(file.path(wd,"CSV"))
  invisible(csv_files)
}


#' Split table names into one-row-per-filing and repeating tables
#'
#' `-T00-` tables are built with [build_table()], one row per filing; every
#' other table number (`-T01-` to `-T99-`) with [build_rdb_table()]. The
#' earlier pattern, `-T[0-9][1-9]-`, skipped the numbers ending in 0 (`T10`,
#' `T20`, ...), which the 990-PF and 990-T concordances use.
#'
#' @param table_names Character vector of table names.
#' @return A list with `t00` and `t01`.
#' @keywords internal
split_table_names <- function( table_names ) {
  list( t00 = grep( "-T00-", table_names, value = TRUE ),
        t01 = grep( "-T(0[1-9]|[1-9][0-9])-", table_names, value = TRUE ) )
}
