test_that("table numbers ending in 0 are built as repeating tables", {
  tk <- split_table_names(c("F9-P00-T00-HEADER", "PF-P99-T10-COMP-KONTR", "TX-P05-T50-F3800",
                            "SK-P01-T01-BONDS", "F9-P01-T99-OTHER", "PF-P99-T40-NOTE-LOAN"))
  expect_identical(tk$t00, "F9-P00-T00-HEADER")
  expect_identical(tk$t01, c("PF-P99-T10-COMP-KONTR", "TX-P05-T50-F3800", "SK-P01-T01-BONDS",
                             "F9-P01-T99-OTHER", "PF-P99-T40-NOTE-LOAN"))
})
