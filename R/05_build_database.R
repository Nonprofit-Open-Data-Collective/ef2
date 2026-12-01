

#' Build a DuckDB database from batches of XML filings (parallel safe)
#'
#' Processes XML batches in parallel, with each worker writing to its own DuckDB
#' shard. When all workers complete, the shards are merged into a unified
#' database for the specified year.
#'
#' Workers share one queue of batch files and claim the next batch when they
#' finish one (see [run_batch_queue()]), so a slow filing holds up one worker
#' rather than every batch assigned to it (EF2-20).
#'
#' @param year Integer. Year label for the database.
#' @param urls Optional character vector of XML URLs to process. If NULL,
#'   resumes from existing batch files in the year's folder.
#' @param group.size Integer batch size (default = 25).
#' @param ccf Concordance crosswalk object (optional).
#' @param path Directory in which to store year subfolder and database files.
#' @param is_update Logical; if TRUE, this is an incremental update build rather
#'   than a full-year rebuild.
#' @param workers Optional integer number of parallel worker processes. If NULL
#'   (default) uses the conservative `min(4, availableCores()/2)`. Because the
#'   work is network-bound (each worker mostly waits on XML downloads), setting
#'   this above the physical core count can substantially raise throughput for
#'   large jobs. Be considerate of the source S3 endpoint when raising it.
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#'
#' @return Invisibly returns the path to the merged DuckDB database.
#'
#' @examples
#' \dontrun{
#' build_database(2021, urls = urls, group.size = 25, path = "data")
#' build_database(2024, urls = urls, path = "data", workers = 10)
#' }
#' @export
build_database <- function(year, urls = NULL, group.size = 25,
                           ccf = NULL, path = ".", is_update=FALSE, workers = NULL,
                           db_prefix = "EFILE") {

  # Evaluate every argument now. An unevaluated argument keeps the caller's
  # environment alive, and the worker closures below reference this frame, so
  # future would serialize the caller's objects to each worker (update_db()
  # once sent a 2.1 GB index this way).
  force(year); force(urls); force(group.size); force(ccf); force(path)
  force(is_update); force(workers); force(db_prefix)

  # --- Helper: portable in-memory detection ---
  is_in_memory_duckdb <- function(con) {
    info <- tryCatch(DBI::dbGetInfo(con), error = function(e) list(dbname = NA))
    isTRUE(identical(info$dbname, ":memory:"))
  }

  # --- Setup paths and batch structure ---
  # Coerce year to character so all filename builders below are safe with a
  # character TaxYear (avoids sprintf("%d", "2021") errors).
  year <- as.character(year)
  ccf <- prep_concordance(ccf)
  year_path <- normalizePath(file.path(path, year), mustWork = FALSE)
  dir.create(year_path, showWarnings = FALSE, recursive = TRUE)

  # EF2-20: clear claims on batches an earlier run did not finish (an error, or
  # an interruption), so this run's workers can take them.
  release_claimed_batches(year_path)

  # --- Use existing or new batch files ---
  if (!is.null(urls)) {
    message("\U0001F4E6 Creating new batch files for ", year)
    # EF2-19: an index can list the same return twice; build each filing once
    urls <- dedupe_urls(urls)
    batchfile <- split_urls(urls = urls, group.size = group.size, path = year_path)
  } else {
    message("\u21A9\uFE0F  Resuming existing batches for ", year)
    batchfile <- gather_batches(year_path)
  }
  n_batches <- length(batchfile)
  if (n_batches == 0) {
    message("\u2705 No batches to process for ", year)
    return(invisible(NULL))
  }

  # --- Parallel configuration ---
  # Network-bound work: workers can exceed the physical core count. Cap at the
  # number of batches so we never spawn idle sessions.
  if (is.null(workers)) {
    max.cores <- min(4, floor(future::availableCores() / 2))
  } else {
    max.cores <- max(1L, as.integer(workers))
  }
  max.cores <- min(max.cores, n_batches)
  on.exit(future::plan(future::sequential), add = TRUE)
  future::plan(future::multisession, workers = max.cores)

  # --- Shared batch queue (EF2-20) ---
  # Workers claim batches one at a time from batches/ (run_batch_queue()), so a
  # slow batch delays only the worker holding it. Fixed per-worker lists once
  # stranded a worker's whole list behind one hour-long filing. Workers get only
  # the names and read each batch from disk, so the URL lists are not shipped.
  batchnames <- names(batchfile)
  rm(batchfile, urls)

  message("\U0001F9EE Processing ", n_batches, " batches across ",
          max.cores, " workers for ", year, "...")

  # --- Logging helper (defined outside workers for serialization safety) ---
  make_logger <- function(worker_id, year_path) {
    log_file <- file.path(year_path, sprintf("worker_%02d.log", worker_id))
    force(log_file)
    function(...) {
      msg <- paste0(format(Sys.time(), "%Y-%m-%d %H:%M:%S"), " | ",
                    paste(..., collapse = " "), "\n")
      cat(msg, file = log_file, append = TRUE)
      cat(msg)
    }
  }

  # --- Worker function ---
  worker_func <- function(worker_id, batchnames, year_path, ccf) {

    # Load package explicitly inside worker
    suppressMessages(library(ef2))

    log_msg <- make_logger(worker_id, year_path)
    log_msg("Starting worker", worker_id)

    worker_db <- normalizePath(
      file.path(year_path, sprintf("worker_%02d_%s.duckdb", worker_id, year)),
      mustWork = FALSE
    )
    log_msg("Connecting to DuckDB:", worker_db)

    # --- Create connection ---
    con <- tryCatch(
      DBI::dbConnect(duckdb::duckdb(), dbdir = worker_db),
      error = function(e) {
        log_msg("\u274C Connection error:", conditionMessage(e))
        return(NULL)
      }
    )

    if (is.null(con) || !DBI::dbIsValid(con)) {
      log_msg("\u274C Invalid connection; skipping worker", worker_id)
      return(worker_db)
    }

    if (is_in_memory_duckdb(con)) {
      stop("Worker ", worker_id, " is using an in-memory DuckDB; check file path or permissions.")
    }

    # --- Claim and process batches until the queue is empty ---
    done <- run_batch_queue(
      batchnames, year_path,
      process = function(batch) batch_flatten(batch, con = con, ccf = ccf),
      log_msg = log_msg
    )

    DBI::dbDisconnect(con, shutdown = TRUE)
    log_msg("Closed connection for worker", worker_id, "after", length(done), "batches")
    return(worker_db)
  }

  # --- Launch workers ---
  worker_dbs <- furrr::future_map_chr(
    seq_len(max.cores),
    ~ worker_func(
        worker_id   = .x,
        batchnames  = batchnames,
        year_path   = year_path,
        ccf         = ccf
      ),
    .options = furrr::furrr_options(seed = TRUE),
    .progress = FALSE
  )

  # --- Merge all worker databases ---
  future::plan(future::sequential)
  release_claimed_batches(year_path)   # failed batches stay in batches/ for a resume
  main_db <- file.path(year_path, paste0(db_prefix, year, ".duckdb"))
  if(is_update){main_db <- file.path(year_path, paste0(db_prefix, year, "_UPDATE.duckdb"))}
  # EF2-14: a resumed run hands out only the remaining batches, so workers it
  # does not start keep shards from the earlier run that were never merged
  # (TY2012 lost 7,100 filings this way). Merge every shard in the year folder,
  # and skip filings the main database already holds, so a shard merged before
  # (or merged in part) adds nothing twice. Update builds write a separate
  # _UPDATE database and keep merging only this run's shards.
  if (!is_update) worker_dbs <- collect_worker_dbs(year_path, year, worker_dbs)
  message("\n\U0001FA84 Merging ", length(worker_dbs), " worker databases into ", main_db)
  merge_duckdbs(main_db, worker_dbs, skip_existing = TRUE)
  check_unique_keys(main_db)

  left <- length(list.files(file.path(year_path, "batches"), pattern = "\\.R$"))
  if (left > 0) {
    warning(left, " batch(es) for ", year, " were not processed (see worker_*.log); ",
            "run build_database() again with urls = NULL to resume.", call. = FALSE)
  }

  message("\n\U0001F389 All batches processed and merged for ", year)
  invisible(main_db)
}


#' Drop repeated filings from a build list
#'
#' An efiler index can list the same return more than once. The Giving Tuesday
#' index re-indexed TY2019-2022 returns in 2025 and kept the original listings,
#' so 26,448 ObjectIds appear twice with the same URL (EF2-19). Built from such a
#' list, each copy is downloaded and parsed, and the filing is stored twice in
#' KEYS, FLATXML and ATTRIBUTES, which duplicates its rows in every table.
#'
#' Filings are identified by ObjectId (the file name without `_public.xml`),
#' which also catches one return listed under two URL forms (e.g. the GT data
#' lake and the nccs-efile mirror). The first URL of each ObjectId is kept.
#'
#' @param urls Character vector of XML URLs.
#' @return `urls` without repeated filings, in the original order.
#' @export
dedupe_urls <- function(urls) {
  urls <- urls[!is.na(urls) & nzchar(urls)]
  oid  <- sub("_public\\.xml$", "", basename(urls))
  keep <- !duplicated(oid)
  n <- sum(!keep)
  if (n > 0) {
    message(sprintf("⚠️  Dropped %d repeated filing(s) from the build list (same ObjectId listed more than once); %d filings remain.",
                    n, sum(keep)))
  }
  urls[keep]
}


#' Check that a built database holds each filing once
#'
#' Stops if `KEYS` has more rows than distinct `OBJECTID`s: a filing stored
#' twice is repeated in every table built from the database (EF2-19).
#' [build_database()] calls it after the merge.
#'
#' @param db Path to a DuckDB database with a `KEYS` table.
#' @return Invisibly, the number of filings (0 if there is no `KEYS` table).
#' @export
check_unique_keys <- function(db) {
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = db, read_only = TRUE)
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  if (!"KEYS" %in% DBI::dbListTables(con)) return(invisible(0L))
  k <- DBI::dbGetQuery(con, "SELECT count(*) AS n_rows, count(DISTINCT OBJECTID) AS n_filings FROM KEYS")
  if (k$n_rows > k$n_filings) {
    stop(sprintf(paste0("%s: KEYS has %s rows for %s filings; %s filing(s) are stored more than once, ",
                        "so their rows would repeat in every table (EF2-19). Remove the extra copies before building tables."),
                 basename(db), k$n_rows, k$n_filings, k$n_rows - k$n_filings), call. = FALSE)
  }
  invisible(k$n_filings)
}


#' Worker databases to merge for a year
#'
#' This run's worker databases plus every other `worker_NN_<year>.duckdb` in
#' the year folder, so shards left by an interrupted run are merged too
#' (EF2-14).
#'
#' @param year_path Year folder.
#' @param year Year label used in the shard file names.
#' @param worker_dbs Worker databases returned by this run.
#' @return Character vector of paths, this run's first, without duplicates.
#' @keywords internal
collect_worker_dbs <- function(year_path, year, worker_dbs = character()) {
  shards <- list.files(year_path, full.names = TRUE,
                       pattern = sprintf("^worker_[0-9]+_%s[.]duckdb$", year))
  norm <- function(x) normalizePath(x, winslash = "/", mustWork = FALSE)
  unique(c(norm(worker_dbs), norm(sort(shards))))
}



#' Resume a partial DuckDB build
#'
#' Resumes an interrupted build by gathering remaining batch files in the
#' year's \code{batches/} folder and calling \code{build_database()} to
#' process only those batches. Existing worker databases are reused and
#' appended to if present.
#'
#' @param year Integer. Data year (subdirectory name).
#' @param ccf Concordance crosswalk, prepared via \code{prep_concordance()}.
#' @param path Project directory containing the year subfolder.
#' @param db_prefix Database name prefix (default `"EFILE"`). The database
#'   is `<db_prefix><year>.duckdb`, and its tables are read as
#'   `<db_prefix><year>.<TABLE>`. Use `"EFILE990T"` for the 990-T archives
#'   (see [build_database_990t()]).
#'
#' @return Invisibly returns the path to the merged DuckDB database.
#' @examples
#' \dontrun{
#' resume_build_database(2021, path = "data")
#' }
#' @export
resume_build_database <- function(year, ccf = NULL, path = ".", db_prefix = "EFILE") {
  year_path <- file.path(path, year)
  ccf  <- prep_concordance(ccf)
  release_claimed_batches(year_path)
  batchfile <- gather_batches(year_path)
  n_batches <- length(batchfile)

  if (n_batches == 0) {
    message("\u2705 No remaining batches to process for ", year)
    return(invisible(NULL))
  }

  build_database(year = year, urls = NULL, ccf = ccf, path = path, db_prefix = db_prefix)
}


#' Merge multiple worker DuckDB databases into a main database
#'
#' This function combines tables (ATTRIBUTES, FLATXML, KEYS) from multiple
#' worker databases into a single main DuckDB database. It aligns schemas,
#' handles transactions, and logs merge details.
#'
#' @param main_db Path to the output DuckDB database (will be created if missing).
#' @param worker_dbs Character vector of worker database file paths.
#' @param overwrite Logical; if TRUE, deletes existing main database before merging.
#' @param cleanup Logical; if TRUE, deletes worker databases after merging.
#' @param skip_existing Logical; if TRUE, rows of filings (by `OBJECTID`)
#'   already in the main database's `KEYS` are not copied again, so merging a
#'   shard twice, or one that was merged in part, adds no duplicates (EF2-14).
#'   Default FALSE keeps the original append-everything behaviour.
#' @return Invisibly returns the path to the merged database.
#' @export
merge_duckdbs <- function(main_db, worker_dbs, overwrite = FALSE, cleanup = FALSE,
                          skip_existing = FALSE) {
  stopifnot(length(worker_dbs) > 0)

  message("\U0001F527 Merging ", length(worker_dbs), " worker databases...")

  if (overwrite && file.exists(main_db)) {
    message("\U0001F9F9 Removing existing main database: ", basename(main_db))
    unlink(main_db, force = TRUE)
  }

  log_path <- file.path(dirname(main_db), "merge_log.txt")
  log_conn <- file(log_path, open = "a")

  start_time <- Sys.time()
  writeLines(sprintf(
    "\n=== Merge Log for %s ===\nStart Time: %s\nWorker DBs: %d\n",
    basename(main_db),
    format(start_time, "%Y-%m-%d %H:%M:%S"),
    length(worker_dbs)
  ), log_conn)

  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = main_db)
  on.exit({
    DBI::dbDisconnect(con, shutdown = TRUE)
    close(log_conn)
  }, add = TRUE)

  merge_tables <- c("KEYS", "FLATXML", "ATTRIBUTES")

  for (dbs in worker_dbs) {
    if (!file.exists(dbs)) {
      warning("Skipping missing DB: ", dbs)
      next
    }

    alias <- paste0("src_", gsub("\\W", "_", basename(dbs)))
    message("\U0001F517 Attaching worker DB: ", basename(dbs))
    DBI::dbExecute(con, sprintf("ATTACH '%s' AS %s (READ_ONLY);", dbs, alias))

    # Tables of this shard only: dbListTables() ignores the alias and lists the
    # main database too, so an empty shard (a worker that claimed no batch,
    # EF2-20) looked as if it had KEYS.
    tbls_src <- DBI::dbGetQuery(con, sprintf(
      "SELECT table_name FROM duckdb_tables() WHERE database_name = '%s';", alias
    ))$table_name

    # Filings already in main, taken once per shard before any of its tables
    # are copied (copying KEYS first must not hide the shard's own FLATXML).
    have_ids <- skip_existing && DBI::dbExistsTable(con, "KEYS")
    if (have_ids) {
      DBI::dbExecute(con, "CREATE OR REPLACE TEMP TABLE merged_ids AS SELECT DISTINCT OBJECTID FROM main.KEYS WHERE OBJECTID IS NOT NULL;")
    }

    for (tbl in merge_tables) {
      tbl_start <- Sys.time()

      if (!(tbl %in% tbls_src)) {
        message("\u26A0\uFE0F  Skipping ", tbl, " \u2014 not found in ", basename(dbs))
        next
      }

      # Create target table if not present
      if (!DBI::dbExistsTable(con, tbl)) {
        DBI::dbExecute(con, sprintf(
          "CREATE TABLE main.%s AS SELECT * FROM %s.%s LIMIT 0;", tbl, alias, tbl
        ))
        message("\U0001F195 Created table ", tbl)
      }

      # Schema alignment
      cols_src <- DBI::dbGetQuery(con, sprintf("PRAGMA table_info(%s.%s);", alias, tbl))$name
      cols_main <- DBI::dbGetQuery(con, sprintf("PRAGMA table_info(main.%s);", tbl))$name
      all_cols <- union(cols_src, cols_main)

      select_src <- paste(
        "SELECT",
        paste(sapply(all_cols, function(c)
          if (c %in% cols_src) sprintf('"%s"', c)
          else sprintf("NULL AS \"%s\"", c)
        ), collapse = ", "),
        sprintf("FROM %s.%s", alias, tbl)
      )
      if (have_ids && "OBJECTID" %in% cols_src) {
        select_src <- paste(select_src, "WHERE OBJECTID IS NULL OR OBJECTID NOT IN (SELECT OBJECTID FROM merged_ids)")
      }

      # Copy rows in a transaction
      before_count <- DBI::dbGetQuery(con, sprintf("SELECT COUNT(*) AS n FROM main.%s;", tbl))$n
      DBI::dbExecute(con, "BEGIN TRANSACTION;")
      DBI::dbExecute(con, sprintf(
        "INSERT INTO main.%s (%s) %s",
        tbl,
        paste(sprintf('"%s"', all_cols), collapse = ", "),
        select_src
      ))
      DBI::dbExecute(con, "COMMIT;")
      after_count <- DBI::dbGetQuery(con, sprintf("SELECT COUNT(*) AS n FROM main.%s;", tbl))$n

      duration <- round(as.numeric(Sys.time() - tbl_start, units = "secs"), 2)
      message(sprintf("\u2705 Appended %d rows to %s (%.2f sec)", after_count - before_count, tbl, duration))
      writeLines(sprintf(
        "%s | %s | %d \u2192 %d rows | Duration: %.2f sec | %s",
        tbl,
        format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
        before_count,
        after_count,
        duration,
        basename(dbs)
      ), log_conn)
    }

    DBI::dbExecute(con, sprintf("DETACH %s;", alias))
  }

  if (cleanup) {
    message("\U0001F9FD Removing worker databases...")
    unlink(worker_dbs, force = TRUE)
  }

  total_time <- round(as.numeric(Sys.time() - start_time, units = "secs"), 2)
  writeLines(sprintf("Total Duration: %.2f sec\nMerge complete.\n", total_time), log_conn)
  message("\u2705 Merge complete: ", basename(main_db))
  message("\U0001F4DC Log saved to: ", log_path)

  invisible(main_db)
}


#' Validate a merged DuckDB database against its worker sources
#'
#' Compares table structures and row counts between a main merged DuckDB
#' and the worker databases it was built from.  Each table's row counts
#' from all workers are summed and compared with the main database total.
#'
#' @param main_db Path to the main DuckDB database (e.g. `"EFILE2021.duckdb"`).
#' @param worker_dbs Character vector of worker database file paths
#'   (e.g. all `worker_XX_YYYY.duckdb` files).
#' @return A tibble summarizing row counts for each table:
#'   \itemize{
#'     \item `table_name` - table name
#'     \item `main_rows` - number of rows in the merged database
#'     \item `worker_sum` - total rows across all workers
#'     \item `n_workers` - number of workers containing that table
#'     \item `match` - TRUE/FALSE indicating if totals match
#'   }
#' @examples
#' \dontrun{
#' validate_merge("EFILE2021.duckdb",
#'                list.files("2021", pattern = "worker_.*\\.duckdb$", full.names = TRUE))
#' }
#' @export
validate_merge <- function(main_db, worker_dbs) {
  stopifnot(file.exists(main_db))
  stopifnot(length(worker_dbs) > 0)

  message("\U0001F50D Validating merged database against ", length(worker_dbs), " workers...")

  # --- Helper: count rows in one DuckDB ---
  count_tables <- function(db_path) {
    con <- DBI::dbConnect(duckdb::duckdb(), dbdir = db_path, read_only = TRUE)
    on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)

    tbls <- DBI::dbListTables(con)
    if (length(tbls) == 0)
      return(data.frame(table_name = character(), n_rows = numeric(), stringsAsFactors = FALSE))

    res <- lapply(tbls, function(t) {
      n <- tryCatch(
        DBI::dbGetQuery(con, sprintf("SELECT COUNT(*) AS n FROM \"%s\";", t))$n,
        error = function(e) NA_integer_
      )
      data.frame(table_name = t, n_rows = n, stringsAsFactors = FALSE)
    })
    do.call(rbind, res)
  }

  # --- Count rows in main and workers ---
  main_counts <- count_tables(main_db)
  main_counts$db <- "main"

  worker_counts <- lapply(worker_dbs, count_tables)
  for (i in seq_along(worker_counts))
    worker_counts[[i]]$db <- basename(worker_dbs[i])
  worker_counts <- dplyr::bind_rows(worker_counts)

  # --- Aggregate worker totals per table ---
  worker_summary <- worker_counts |>
    dplyr::group_by(table_name) |>
    dplyr::summarise(
      worker_sum = sum(n_rows, na.rm = TRUE),
      n_workers = dplyr::n_distinct(db),
      .groups = "drop"
    )

  # --- Combine with main counts ---
  comparison <- dplyr::full_join(main_counts, worker_summary, by = "table_name") |>
    dplyr::mutate(
      match = dplyr::if_else(is.na(main_rows <- n_rows), FALSE, main_rows == worker_sum)
    ) |>
    dplyr::select(table_name, main_rows = n_rows, worker_sum, n_workers, match) |>
    dplyr::arrange(dplyr::desc(main_rows))

  # --- Print summary nicely ---
  message("\n\U0001F4CA Row count comparison:")
  print(comparison, n = nrow(comparison))

  mismatches <- comparison |> dplyr::filter(!match | is.na(match))
  if (nrow(mismatches) == 0) {
    message("\n\u2705 All tables validated successfully! Totals match across main and workers.")
  } else {
    message("\n\u26A0\uFE0F  Mismatched row counts detected in: ",
            paste(mismatches$table_name, collapse = ", "))
  }

  invisible(comparison)
}


