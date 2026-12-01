# ef2 (development version)

## Unique row keys in nested tables (EF2-13, fix 3)

* `build_rdb_table()` no longer merges rows when a group repeats inside a
  document or group that also repeats: Schedule K copies on the 990, and
  Schedule A (one per trade or business), Form 4562 and Form 8949 copies on the
  990-T. `TABLE_ID` came from the last repeat index only, so
  `ScheduleA[1]/OfficerGrp[2]` and `ScheduleA[3]/OfficerGrp[2]` shared a row and
  the pivot kept one value of each field. The rows now come from the new
  `table_rows()`. It keeps every existing `TABLE_ID` where it is already unique,
  and renumbers in document order only the rows of filings where one
  `TABLE_ID` covered more than one row. On the 990-T archives this recovers
  1,157 cells in TY2023 and 1,344 in TY2021; none are lost after.
* Nested tables gain a `PARENT_ID` column after `TABLE_ID`: the repeat index
  of the row's repeating ancestor (e.g. the Schedule A copy), in the
  `TABLE_ID` format. It joins a nested row to its parent table's `TABLE_ID`.
  Tables without nesting are unchanged.
* `TABLE_ID` values change only for the rows that were merged before. A
  list-valued field inside such a row now stays in that row instead of
  spreading over other rows' `TABLE_ID`s.

## Form 990-T

* New functions build the 990-T on its own, as the 990-PF is, into
  `<path>/<year>/EFILE990T<year>.duckdb`: `prep_index_990t()`,
  `split_index_990t()`, `build_database_990t()`,
  `resume_build_database_990t()`, `extract_tables_990t()` and
  `xpath_report_990t()`. See `?form_990t`.
* `get_keys()` reads the 990-T amended flag (`IRS990T/AmendedReturnInd`, all
  schemas from 2020v1.0). Before, an amended 990-T got `RETURN_AMENDED_X = FALSE`.
* `build_database()`, `resume_build_database()`, `extract_csv_tables()`,
  `build_table()`, `build_rdb_table()`, `flatten_table()`, `add_keys()`,
  `add_exempt_type()`, `exempt_type_sql()` and `generate_xpath_report()` gain
  `db_prefix` (default `"EFILE"`, so 990 builds are unchanged). The 990-T
  functions pass `"EFILE990T"`.

# ef2 2.0.0 (2026-10-09)

The second major release adds the 990-PF and moves the published tables onto
the **concordance990** crosswalks. It covers the work behind three data
releases: `efile_v2_3` and `efilepf_v2_3` (2026-10-06), and `efile_v3_1` /
`efilepf_v3_1` (TY2009–2025, 2026-10-09).

## Breaking changes

* **`TABLE_ID` is fixed width.** `get_table_id()` now writes nine digits in
  groups of three, e.g. `TID-000-000-001` (1:1 fields are `TID-000-000-000`),
  so text order equals repeat order. The old format padded to *at least* five
  digits, so `TID-100000` sorted before `TID-20000`. An index above
  999,999,999 raises an error. Consumers that parse `TABLE_ID` must strip the
  dashes (EF2-17, #12).
* **Defined row order.** `write_table_output()` sorts both CSV and Parquet by
  `ORG_EIN, OBJECTID, TABLE_ID`. Before, only the Parquet was sorted, and only
  by `ORG_EIN` (EF2-17, #12).
* **S3 functions default to `version = "efile_v2_3"`.** This applies to
  `find_missing_urls()`, `update_db()`, `merge_databases()` and
  `download_s3_database()` (#22).
* **Table labels follow concordance990 v2.** From `efile_v2_3` on, variable
  names and table assignments come from
  `concordance990::concordance("v2", form = ...)`. Some columns are renamed
  or moved between tables (e.g. `SB_01_CONTRIBUTOR_TYPE` →
  `SB_01_CONTRIBUTOR_NUM`), so code written against `efile_v2_2` needs a pass.

## Concordance990 integration

* The `efile_v2_3` archives were relabelled from concordance990 v2 (1.99.1,
  `3af11bb`) rather than re-parsed. That is valid because `flatten_xml()`
  assigns labels purely by exact `XPATH2` match. All 137 tables a year were
  rebuilt, including the 16 `-T99-` tables that v2_2 never built. Each archive
  gains a `RELABEL_LOG` table recording the concordance used (#8, #9, #11).
* New `release_concordance()` returns the concordance a release was labelled
  with, from a pinned copy in `inst/extdata/concordance-<release>.csv.gz`.
  Copies are pinned for `efile_v2_3`, `efile_v3_1` and `efilepf_v3_1`. They
  are pinned rather than read live because later concordance990 releases
  return different rows (#22, #27).
* New `db_release()` reads the release name from an archive's `RELABEL_LOG`.
* `update_db()` with `ccf = NULL` now labels new filings with the archive's own
  release concordance. Before, it always used the v1 master concordance, which
  would have mixed two label sets in one `FLATXML`. It stops when no pinned
  concordance exists for the release (#22).
* `merge_databases()` copies `RELABEL_LOG` and `REPAIR_LOG` from the source
  archive (#22).
* New `compare_releases()` and `write_release_notes()` compare two releases
  of the published tables, from local folders or S3 prefixes. They report
  tables added or dropped, row and column changes, filings by tax year, and
  xpaths newly mapped, dropped or moved between two concordances. New helper
  `condense_years()` (#25).

## 990-PF support

* `get_keys()` reads the amended-return flag on 990-PF returns (#6).
* `get_table_headers()` adds header xpaths for 52 990-PF repeating-group
  tables (102 header paths), for both schema eras (#20).
* `flatten_xml()` strips repeat indices of any width from `XPATH2`. The old
  regex stopped at five digits, so from the 100,000th repeat of a group the
  rows matched no concordance xpath and reached no table. One 990-PF filing a
  year in TY2020–2023 hit this (EF2-16, #10).
* The `efilepf_v2_3` and `efilepf_v3_1` releases publish 84 (later 83) 990-PF
  tables a year as CSV and Parquet: `PF-P00` … `PF-P17`, the `PF-P99-Txx`
  attachment tables, the shared header and signature tables, and the public
  990-PF Schedule B. `multi_value` fields are joined with `;` in filing order
  instead of keeping one value (EF2-13, #13).

## Parsing and build robustness

* **Large returns parse in linear time.** `get_flat_xml()` took about 20
  minutes on a 31.5 MB 990-PF return; it now takes about 1 minute, with
  identical output. New `xml_ns_strip_fast()` and `get_xml_paths()` replace
  `xml2::xml_ns_strip()` and `xml2::xml_path()`, and `find_parent_nodes()`,
  `find_terminal_nodes()` and `get_table_id()` are vectorized (#7).
* **`irs:`-prefixed returns.** New `xml_prefix_strip()` re-parses the few
  returns that prefix every element, which previously got all-NA `KEYS` and
  prefixed xpaths (EF2-11, #7).
* **Download timeout.** `get_flat_xml()` takes `timeout = 120`. A stalled
  request used to block a worker, and so the whole year, indefinitely
  (EF2-15, #7).
* **Merges.** New `collect_worker_dbs()` and `merge_duckdbs(skip_existing =
  TRUE)` merge every worker shard and never a filing twice (EF2-14, #7).
* **Duplicate filings.** New `dedupe_urls()` drops repeated filings from a
  build list by ObjectId, and `build_database()` applies it before batching.
  New `check_unique_keys()` stops after a merge if `KEYS` holds any `OBJECTID`
  twice. Filings the GTDC index listed twice had been built twice: about 5%
  of TY2020 rows (EF2-19, #17).
* **Shared batch queue.** `build_database()` workers claim batches from a
  shared queue (`run_batch_queue()`) instead of fixed per-worker lists, so
  one slow filing no longer idles the other workers. New
  `release_claimed_batches()` clears stale claims. `merge_duckdbs()` no
  longer crashes on an empty shard (EF2-20, #28).
* `build_database()` evaluates its arguments up front, so `update_db()` no
  longer ships the full index to every worker (#24).
* `update_db()` can update a local archive in place with `source_db =`
  (#16).

## Indices and the patch archive

* New `list_gt_indices()` lists the GTDC bucket directly.
  `find_current_index_full()` and `find_current_index_batch()` now find the
  newest index however old it is, and fall back to probing dates if the
  listing fails (#14).
* New patch-index workflow (`R/12_patch_index.R`) for IRS filings the GTDC
  index never listed (EF2-18, #16):
  `get_irs_index()`, `get_irs_zip_urls()`, `match_batch_zips()`,
  `diff_irs_gt()`, `fetch_irs_xml()`, `read_return_headers()`,
  `build_patch_index()`, `upload_patch()` and `combine_index()`.
  `stream_unzip()` and `info_unzip()` handle zips that `utils::unzip()`
  cannot open. The `v2_3` patch re-hosts 184,165 filings, which `efile_v3_1`
  includes.

## Tables

* `F9-P00-T00-HEADER` gains `F9_00_ORG_EXEMPT_TYPE` (`"501c3"`, `"4947a1"`,
  `"527"`, …). The subsection number is an XML attribute, so until now the
  tables said only *that* an organization was a 501(c) other than (3).
  It is derived by `exempt_type_sql()` / `add_exempt_type()` (EF2-12, #19).

## Documentation

* `dev/UPSTREAM-ISSUES.md` records EF2-11 through EF2-20, and a build record
  for each data release (#8, #9, #13, #15, #18, #23, #26).


# ef2 1.0.0 (2026-09-24)

## Origins: a second generation of irs990efile

ef2 is a ground-up rewrite of
[irs990efile](https://github.com/Nonprofit-Open-Data-Collective/irs990efile),
the package that first turned IRS 990 e-file XML into the NCCS efile tables.

irs990efile built the tables directly from the XML. For every filing it ran
some 140 table builders (`BUILD_F9_P01_T00_SUMMARY()` and so on), each querying
the document for its own xpaths, and held the results in memory. A tax year
took about three days. Nothing between the raw XML and the finished tables was
kept, so fixing one table, adding one, or recovering from a failed run meant
downloading and parsing every filing again.

ef2 splits the work into two stages and **flattens each XML file once**:

1. **Flatten.** `flatten_xml()` / `get_flat_xml()` turn each filing into a long
   table, one row per node, with its xpath, its concordance variable name and
   table, and its value. The rows go into one DuckDB archive per tax year
   (`KEYS`, `FLATXML`, `ATTRIBUTES`). Filings are processed in batches by
   parallel workers, each writing its own shard, so a bad document affects
   only its batch, and finished batches survive an interruption.
2. **Extract.** Tables are SQL selections and pivots over the flattened
   archive (`extract_csv_tables()`, `build_table()`, `build_rdb_table()`). No
   XML is read at this stage, so a table can be rebuilt, added or corrected
   in minutes without re-parsing anything.

A tax year now takes about 15 minutes to build, against about three days, and
the flattened archives are themselves published. They can be queried remotely
with DuckDB, and they can be updated by appending new filings rather than
rebuilt.

## Path to 1.0.0

* **2025-03 – 2025-10.** Initial package. The first stable version was
  published 2025-10-28: concordance mapping, batch files, XML flattening,
  DuckDB assembly, updates, table extraction and xpath reports.
* **2026-07-10. First stable release.** The irs990efile helpers ef2 depended
  on were ported in, so ef2 runs as a free-standing package. Adds vignettes and
  a pkgdown site.

## Updating archives (2026-08)

* `build_database()` and `merge_databases()` accept character years. They
  used to fail inside `update_db()` with a `sprintf()` format error.
* `merge_databases()` takes `source_db` to merge into a local archive.
* New `download_s3_database()` and `append_to_database()` download an archive
  once and append new filings in place. Streaming a 25 GB archive through
  httpfs was impractically slow; the TY2022 update appended 1,685 filings in
  about 3 seconds.
* `build_database(workers =)` overrides the worker cap. Flattening is
  network-bound, so workers may exceed the core count.
* `dev/update-databases.R` and `dev/update-chunked.R` script chunked,
  resumable updates for large years.

## Table extraction

* **Header collisions fixed (EF2-6).** `build_rdb_table()` selected rows with
  an unanchored regex against the table headers, so a header that was a
  substring of another captured the wrong table's rows. It now selects on
  `RDB_TABLE` by default (`selection = "rdb_table"`); the header path is kept
  as `selection = "header"` for diffing. New `audit_table_headers()` checks the
  headers without any data. A TY2010 rebuild changed 23 of 112 tables and
  validated all of them against `FLATXML`.
* **Parquet output.** `build_table()`, `build_rdb_table()` and
  `extract_csv_tables()` take `output = c("csv", "parquet", "both")`; `"csv"`
  is the default and unchanged. New `write_table_output()` writes both formats
  from the same materialised table, so the Parquet is never a re-parse of the
  CSV. `normalize_empty = TRUE` folds `''` to NULL so the two agree. New
  `verify_table_output()` checks a CSV/Parquet pair by row hashes (#3).
* The packaged concordance is synced with master (one missing 990-EZ xpath)
  (#4).

## Xpath reports

* `generate_xpath_report()` opens databases read-only, adds `count_filings`
  (distinct filings per xpath), and no longer double counts on a rerun.
  `get_type()` is called once on all xpaths. Reports for TY2009–2024 are in
  `xpath_reports/` (#5).

## Documentation

* New `dev/UPSTREAM-ISSUES.md`, the register of known defects in the
  published tables (EF2-1 to EF2-11), and `CLAUDE.md`.
* Build scripts for a full TY2009–2024 rebuild in `dev/` (#4).
