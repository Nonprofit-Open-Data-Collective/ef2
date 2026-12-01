tr_doc <- function(schedules) {
  xml2::read_xml(sprintf(
    '<Return returnVersion="2023v7.0"><ReturnHeader><ReturnTypeCd>990T</ReturnTypeCd>
       <Filer><EIN>111111111</EIN></Filer><TaxYr>2023</TaxYr></ReturnHeader>
     <ReturnData>%s</ReturnData></Return>', paste(schedules, collapse = "")))
}
sched <- function(desc, officers, states = character()) {
  paste0("<IRS990TScheduleA><TradeOrBusinessDesc>", desc, "</TradeOrBusinessDesc>",
         paste0("<OfficerGrp><PersonNm>", officers, "</PersonNm>",
                if (length(states)) paste0("<StateCd>", states, "</StateCd>", collapse = "") else "",
                "</OfficerGrp>", collapse = ""),
         "</IRS990TScheduleA>")
}
tr_cc <- data.frame(
  xpath = c("/Return/ReturnData/IRS990TScheduleA/TradeOrBusinessDesc",
            "/Return/ReturnData/IRS990TScheduleA/OfficerGrp/PersonNm",
            "/Return/ReturnData/IRS990TScheduleA/OfficerGrp/StateCd"),
  variable_name = c("TA_01_DESC", "TA_10_NAME", "TA_10_STATE"),
  rdb_table = c("TA-P01-T01-BUSINESS", "TA-P10-T02-OFFICERS", "TA-P10-T02-OFFICERS"),
  location_code_family = "", stringsAsFactors = FALSE)

tr_db <- function(docs) {
  dir <- tempfile("ef2-rows-"); dir.create(dir)
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = file.path(dir, "EFILE990T2099.duckdb"))
  res <- lapply(seq_along(docs), function(i) {
    url <- sprintf("https://x/2024000000000000%02d_public.xml", i)
    list(FLATXML = flatten_xml(docs[[i]], url, prep_concordance(tr_cc)),
         KEYS = as.data.frame(get_keys(docs[[i]], url)))
  })
  utils::capture.output(send_flat_xml_to_db(res, con))
  con
}
rows_of <- function(con, table) {
  r <- dplyr::collect(table_rows(table, 2099, con, db_prefix = "EFILE990T"))
  r[order(r$OBJECTID, r$TABLE_ID, r$VARIABLE_NAME), ]
}

test_that("nested groups in repeated schedules get unique TABLE_IDs and a PARENT_ID", {
  con <- tr_db(list(tr_doc(c(sched("CAFE", c("ANN", "BOB")), sched("FILMS", c("CAL", "DEE")),
                             sched("PARKING", "EVE")))))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  r <- rows_of(con, "TA-P10-T02-OFFICERS")
  expect_identical(r$VALUE, c("ANN", "BOB", "CAL", "DEE", "EVE"))
  expect_identical(r$TABLE_ID, sprintf("TID-000-000-%03d", 1:5))
  expect_identical(r$PARENT_ID, sprintf("TID-000-000-%03d", c(1, 1, 2, 2, 3)))

  # the parent table keeps one row per schedule, keyed by its index, which PARENT_ID matches
  p <- rows_of(con, "TA-P01-T01-BUSINESS")
  expect_identical(p$TABLE_ID, sprintf("TID-000-000-%03d", 1:3))
  expect_false("PARENT_ID" %in% names(p))
})

test_that("filings with one copy of the outer document keep their TABLE_IDs", {
  con <- tr_db(list(tr_doc(sched("CAFE", c("ANN", "BOB"))),
                    tr_doc(c(sched("CAFE", "ANN"), sched("FILMS", "BOB")))))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  r <- rows_of(con, "TA-P10-T02-OFFICERS")
  one <- r[r$OBJECTID == "OID-202400000000000001", ]
  expect_identical(one$TABLE_ID, c("TID-000-000-001", "TID-000-000-002"))   # as flattened
  expect_identical(one$PARENT_ID, c("TID-000-000-000", "TID-000-000-000"))  # single Schedule A
  two <- r[r$OBJECTID == "OID-202400000000000002", ]
  expect_identical(two$TABLE_ID, c("TID-000-000-001", "TID-000-000-002"))   # schedule index, no collision
  expect_identical(two$PARENT_ID, c("TID-000-000-001", "TID-000-000-002"))
})

test_that("a list-valued field stays in its row", {
  con <- tr_db(list(tr_doc(c(sched("CAFE", c("ANN", "BOB"), c("VA", "MD")), sched("FILMS", "CAL")))))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  r <- rows_of(con, "TA-P10-T02-OFFICERS")
  ann <- r$TABLE_ID[r$VALUE == "ANN"]
  expect_setequal(r$VALUE[r$TABLE_ID == ann], c("ANN", "VA", "MD"))
  expect_length(unique(r$TABLE_ID), 3)
})

test_that("build_rdb_table writes PARENT_ID after TABLE_ID and loses no officer", {
  con <- tr_db(list(tr_doc(c(sched("CAFE", c("ANN", "BOB")), sched("FILMS", c("CAL", "DEE"))))))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  old <- setwd(tempdir()); on.exit(setwd(old), add = TRUE)
  dir.create("CSV", showWarnings = FALSE)
  suppressWarnings(suppressMessages(build_rdb_table("TA-P10-T02-OFFICERS", 2099, list(), con, tr_cc,
                                                    db_prefix = "EFILE990T")))
  out <- utils::read.csv("CSV/TA-P10-T02-OFFICERS-2099.CSV", colClasses = "character")
  expect_identical(sort(out$TA_10_NAME), c("ANN", "BOB", "CAL", "DEE"))
  i <- match("TABLE_ID", names(out))
  expect_identical(names(out)[i + 1], "PARENT_ID")
})
