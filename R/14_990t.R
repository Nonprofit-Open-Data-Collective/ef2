#' Build the Form 990-T archives separately from the 990 archives
#'
#' @description
#' The 990-T (exempt organization business income tax return) is built on its
#' own, as the 990-PF is, into `<path>/<year>/EFILE990T<year>.duckdb`. These
#' functions wrap the general builders with the 990-T form filter and the
#' `EFILE990T` database prefix:
#'
#' * [prep_index_990t()] keeps the 990-T rows of a filing index.
#' * [split_index_990t()] writes one year's 990-T URLs as batch files.
#' * [build_database_990t()] flattens one year of 990-T filings.
#' * [resume_build_database_990t()] finishes an interrupted 990-T build.
#' * [extract_tables_990t()] builds the 990-T tables from the archives.
#' * [xpath_report_990t()] writes the per-year xpath reports.
#'
#' @details
#' Flattening needs no 990-T concordance. [flatten_xml()] keeps every node of
#' any return, and labels only the xpaths found in `ccf`. With the 990
#' concordance, the 990-T return header fills `F9-P00-T00-HEADER` and
#' `F9-P02-T00-SIGNATURE`, because the 990-T uses the same `ReturnHeader990x`
#' schema. Every other 990-T row keeps a blank `RDB_TABLE` and a placeholder
#' variable name (the last element of its xpath) until a 990-T concordance
#' labels it. Labels are assigned by exact `XPATH2` match, so an archive can be
#' relabelled later without re-parsing the XML.
#'
#' Several forms come in with the 990-T: Schedule A (one per unrelated trade
#' or business, `IRS990TScheduleA[n]`), Form 4562, Form 8949, Form 1120
#' Schedule D and Form 1041 Schedule I. Each Schedule A gets its own
#' `TABLE_ID`, so one-row-per-schedule tables need no special handling.
#'
#' Public 990-T XML starts with tax year 2020 (schema 2020v1.0).
#'
#' `build_database_990t()` runs its workers in separate R sessions, which load
#' the ef2 installed in the R library. Run `devtools::install()` after changing
#' ef2, or the workers use the older code.
#'
#' @name form_990t
NULL

# Database name prefix of the 990-T archives: EFILE990T<year>.duckdb.
DB_PREFIX_990T <- "EFILE990T"

#' Keep the 990-T filings of an index
#'
#' @param years Tax years to keep (default all years in `index`).
#' @param index Filing index with `TaxYear`, `FormType` and `URL` columns, such
#'   as the Giving Tuesday Data Commons index or [combine_index()].
#' @return The 990-T rows of `index`, one per URL.
#' @seealso [form_990t]
#' @examples
#' \dontrun{
#' index_990t <- prep_index_990t(2020:2023, index)
#' }
#' @export
prep_index_990t <- function( years = NULL, index ){
  prep_index( years = years, index = index, form.type = "990T" )
}

#' Write one year's 990-T URLs as batch files
#'
#' The 990-T counterpart of [split_index()]. Batches go to
#' `<path>/<year>/batches/`, where [build_database_990t()] with `urls = NULL`
#' picks them up.
#'
#' @param year Tax year.
#' @param index Filing index (see [prep_index_990t()]).
#' @param group.size Filings per batch (default 25).
#' @param path Directory holding the year folders.
#' @return Invisibly, the list of URL batches.
#' @seealso [form_990t]
#' @export
split_index_990t <- function( year, index, group.size = 25, path = "." ){
  urls <- prep_index_990t( years = year, index = index )[["URL"]]
  year_path <- file.path( path, as.character( year ) )
  dir.create( year_path, showWarnings = FALSE, recursive = TRUE )
  split_urls( urls = urls, group.size = group.size, path = year_path )
}

#' Build one year of 990-T filings into a DuckDB archive
#'
#' Calls [build_database()] with the 990-T filings of `index` (or the given
#' `urls`) and writes `<path>/<year>/EFILE990T<year>.duckdb`.
#'
#' @param year Tax year.
#' @param index Filing index; its 990-T rows for `year` are built. Ignored when
#'   `urls` is given.
#' @param urls XML URLs to build instead of `index`. With neither, the batch
#'   files already in `<path>/<year>/batches/` are built.
#' @param ccf Concordance crosswalk. With `NULL`, [build_database()] uses the
#'   990 master concordance, which labels only the shared return header.
#' @param path Directory holding the year folders.
#' @param group.size Filings per batch (default 25).
#' @param workers Number of parallel workers (see [build_database()]).
#' @return Invisibly, the path to the archive.
#' @seealso [form_990t]
#' @examples
#' \dontrun{
#' build_database_990t(2023, index = index, ccf = ccf_990t, path = "990T")
#' }
#' @export
build_database_990t <- function( year, index = NULL, urls = NULL, ccf = NULL,
                                 path = ".", group.size = 25, workers = NULL ){
  if ( is.null( urls ) && ! is.null( index ) ) {
    urls <- prep_index_990t( years = year, index = index )[["URL"]]
    if ( ! length( urls ) ) stop( "No 990-T filings for tax year ", year, " in `index`." )
  }
  build_database( year = year, urls = urls, group.size = group.size, ccf = ccf,
                  path = path, workers = workers, db_prefix = DB_PREFIX_990T )
}

#' Resume an interrupted 990-T build
#'
#' @inheritParams build_database_990t
#' @return Invisibly, the path to the archive.
#' @seealso [form_990t], [resume_build_database()]
#' @export
resume_build_database_990t <- function( year, ccf = NULL, path = "." ){
  resume_build_database( year = year, ccf = ccf, path = path, db_prefix = DB_PREFIX_990T )
}

#' Build the 990-T tables from the 990-T archives
#'
#' Calls [extract_csv_tables()] on `<wd>/<year>/EFILE990T<year>.duckdb`.
#' Tables are written to `<wd>/CSV/<TABLE>-<year>` as for the 990.
#'
#' @param wd Directory holding the year folders.
#' @param years Tax years to build.
#' @param ccf The concordance the archives were labelled with. Required: the
#'   990-T tables are the `rdb_table` values it names.
#' @param table_names Tables to build (default every `rdb_table` in `ccf`).
#' @param output One of `"csv"`, `"parquet"` or `"both"`.
#' @param ... Further arguments passed to [write_table_output()].
#' @return Invisibly, the files in `<wd>/CSV`.
#' @seealso [form_990t]
#' @export
extract_tables_990t <- function( wd, years, ccf, table_names = NULL,
                                 output = c( "csv", "parquet", "both" ), ... ){
  if ( missing( ccf ) || is.null( ccf ) ) {
    stop( "extract_tables_990t() needs `ccf`, the concordance the 990-T archives were labelled with." )
  }
  if ( is.null( table_names ) ) {
    table_names <- sort( unique( ccf[["rdb_table"]] ) )
    table_names <- table_names[ ! is.na( table_names ) & table_names != "" ]
  }
  extract_csv_tables( wd = wd, years = years, table_names = table_names, ccf = ccf,
                      output = match.arg( output ), db_prefix = DB_PREFIX_990T, ... )
}

#' Write xpath reports for the 990-T archives
#'
#' Calls [generate_xpath_report()] for each year. The reports list every xpath
#' filed, with counts and schema versions, and are the starting point for a
#' 990-T concordance.
#'
#' @param years Tax years.
#' @param base_path Directory holding the year folders.
#' @param output_dir Report folder under `base_path` (default `"xpath_reports"`).
#' @return Invisibly, a list of the report data frames, named by year.
#' @seealso [form_990t]
#' @export
xpath_report_990t <- function( years, base_path, output_dir = "xpath_reports" ){
  years <- as.character( years )
  reports <- lapply( years, generate_xpath_report, base_path = base_path,
                     output_dir = output_dir, db_prefix = DB_PREFIX_990T )
  names( reports ) <- years
  invisible( reports )
}
