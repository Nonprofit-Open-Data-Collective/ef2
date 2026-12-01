make_990t <- function(body, header_extra = "") {
  xml2::read_xml(sprintf(
    '<Return returnVersion="2023v7.0"><ReturnHeader>
       <ReturnTs>2024-07-26T14:51:49-04:00</ReturnTs>
       <TaxPeriodEndDt>2023-12-31</TaxPeriodEndDt>
       <ReturnTypeCd>990T</ReturnTypeCd>
       <TaxPeriodBeginDt>2023-01-01</TaxPeriodBeginDt>
       <Filer><EIN>161607748</EIN><BusinessName><BusinessNameLine1Txt>TEST FOUNDATION</BusinessNameLine1Txt></BusinessName></Filer>
       <TaxYr>2023</TaxYr>%s
     </ReturnHeader><ReturnData documentCnt="3">%s</ReturnData></Return>', header_extra, body))
}
new_dir <- function() { d <- tempfile("ef2-990t-"); dir.create(d); d }
url_t <- "https://gt990datalake-rawdata.s3.amazonaws.com/EfileData/XmlFiles/202432089339301118_public.xml"

test_that("get_keys reads the 990-T amended flag", {
  amended <- get_keys(make_990t("<IRS990T><AmendedReturnInd>X</AmendedReturnInd></IRS990T>"), url_t)
  expect_true(amended$RETURN_AMENDED_X)
  expect_identical(amended$RETURN_TYPE, "990T")
  expect_false(amended$RETURN_GROUP_X)
  expect_identical(amended$ORG_EIN, "161607748")
  expect_identical(amended$TAX_YEAR, "2023")

  original <- get_keys(make_990t("<IRS990T><InitialReturnInd>X</InitialReturnInd></IRS990T>"), url_t)
  expect_false(original$RETURN_AMENDED_X)
})

test_that("prep_index_990t and split_index_990t keep only 990-T filings", {
  index <- data.frame(
    TaxYear  = c("2023", "2023", "2023", "2022", "2023"),
    FormType = c("990T", "990",  "990PF", "990T", "990T"),
    URL      = c("a.xml", "b.xml", "c.xml", "d.xml", "a.xml"))
  expect_identical(prep_index_990t(2023, index)$URL, "a.xml")
  expect_setequal(prep_index_990t(NULL, index)$URL, c("a.xml", "d.xml"))

  dir <- new_dir()
  b <- split_index_990t(2023, index, group.size = 10, path = dir)
  expect_identical(unname(unlist(b)), "a.xml")
  expect_length(list.files(file.path(dir, "2023", "batches"), pattern = "[.]R$"), 1)
})

test_that("the 990-T builders read EFILE990T<year> archives", {
  dir <- new_dir()
  old <- setwd(dir); on.exit(setwd(old), add = TRUE)
  dir.create("2099"); dir.create("CSV")

  # Two Schedule A, one per trade or business, as filed.
  doc <- make_990t(paste0(
    "<IRS990T><AmendedReturnInd>X</AmendedReturnInd></IRS990T>",
    "<IRS990TScheduleA><TradeOrBusinessDesc>RENTAL</TradeOrBusinessDesc><GrossProfitAmt>10</GrossProfitAmt></IRS990TScheduleA>",
    "<IRS990TScheduleA><TradeOrBusinessDesc>PARKING</TradeOrBusinessDesc><GrossProfitAmt>20</GrossProfitAmt></IRS990TScheduleA>"))
  cc <- data.frame(
    xpath = c("/Return/ReturnHeader/Filer/EIN",
              "/Return/ReturnData/IRS990TScheduleA/TradeOrBusinessDesc",
              "/Return/ReturnData/IRS990TScheduleA/GrossProfitAmt"),
    variable_name = c("F9_00_ORG_EIN", "T_SA_TRADE_DESC", "T_SA_GROSS_PROFIT"),
    rdb_table = c("F9-P00-T00-HEADER", "T-SA-T01-TRADE-OR-BUSINESS", "T-SA-T01-TRADE-OR-BUSINESS"),
    location_code_family = "", stringsAsFactors = FALSE)
  res <- list(list(FLATXML = flatten_xml(doc, url_t, prep_concordance(cc)),
                   ATTRIBUTES = get_attr_df(doc, url_t),
                   KEYS = as.data.frame(get_keys(doc, url_t))))
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = file.path("2099", "EFILE990T2099.duckdb"))
  utils::capture.output(send_flat_xml_to_db(res, con))
  DBI::dbDisconnect(con, shutdown = TRUE)

  expect_error(extract_tables_990t(wd = ".", years = 2099), "needs `ccf`")
  suppressMessages(extract_tables_990t(wd = ".", years = 2099, ccf = cc))

  hd <- utils::read.csv("CSV/F9-P00-T00-HEADER-2099.CSV", colClasses = "character")
  expect_identical(hd$RETURN_TYPE, "990T")
  expect_identical(hd$RETURN_AMENDED_X, "TRUE")

  sa <- utils::read.csv("CSV/T-SA-T01-TRADE-OR-BUSINESS-2099.CSV", colClasses = "character")
  expect_identical(sa$TABLE_ID, c("TID-000-000-001", "TID-000-000-002"))
  expect_identical(sa$T_SA_TRADE_DESC, c("RENTAL", "PARKING"))
  expect_identical(sa$T_SA_GROSS_PROFIT, c("10", "20"))

  rep <- suppressMessages(xpath_report_990t(2099, base_path = "."))
  expect_true("/Return/ReturnData/IRS990TScheduleA/GrossProfitAmt" %in% rep[["2099"]]$xpath)
  expect_true(file.exists(file.path("xpath_reports", "2099-XPATH-REPORT.csv")))
})
