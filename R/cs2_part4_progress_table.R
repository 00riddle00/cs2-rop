#!/usr/bin/env Rscript
# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# Table 1 of the report: how much of the outcome uncertainty each model
# removes.
#
# Knits Part 4 (R/cs2_part4_boosting_ensembles_winstreak.qmd) from its cache,
# fits an economy-only elastic net (the equipment each side bought) on Part 4's
# folds, adds a base-rate model (the training folds' CT win rate) and takes the
# state ("numeric"), state + bomb ("baseline") and pooled elastic net from Part
# 4. Writes, per resample and averaged over the 25 resamples (5-fold
# match-grouped CV repeated five times), to data/analysis/part4_tables/:
#
#   progress_long.csv     map, time, set, resample, metric, value
#   progress_summary.csv  map, time, set, metric, mean over the resamples
#
# Table 1 shows, per map and time, the share of the base rate's log-loss
# removed by each set: 100 * (base_rate - set) / base_rate.
#
# Run from the repository root, with the Part 4 cache in
# data/analysis/part4_winstreak_cache/ (without it, the knit refits Part 4,
# which takes several hours):
#   Rscript R/cs2_part4_progress_table.R

# No Rplots.pdf or figure/ folder from the plots drawn by the knit.
pdf(NULL)
knitr::opts_chunk$set(fig.path = file.path(tempdir(), "figure/"))
invisible(knitr::knit(
  "R/cs2_part4_boosting_ensembles_winstreak.qmd",
  output = file.path(tempdir(), "p4.md"),
  quiet = TRUE,
  envir = globalenv()
))

out_dir <- "data/analysis/part4_tables"
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

econ_vars <- c("ct_equipment_freeze_end", "t_equipment_freeze_end")
econ <- list()
base_rate <- list()
for (m in maps) {
  for (tt in checkpoints) {
    df <- time_frame(m, tt)$df
    idx <- index_from_folds(df$match_id, match_folds[[m]])
    x <- make_matrix(df, econ_vars)
    s <- fit_slim(
      x,
      df$outcome,
      idx,
      "glmnet",
      part4_specs(ncol(x), colnames(x)),
      seed = seed
    )
    econ[[paste(m, tt)]] <- metrics_of(
      list(map = m, t = tt),
      list(`economy|glmnet` = s)
    )
    y <- as.integer(df$outcome == "CT_win")
    base_rate[[paste(m, tt)]] <- purrr::imap_dfr(idx, \(tr, r) {
      te <- setdiff(seq_along(y), tr)
      mt <- binary_metrics(rep(mean(y[tr]), length(te)), y[te])
      tibble(Resample = r, metric = names(mt), value = unname(mt))
    }) |>
      mutate(map = map_label[[m]], t = tt)
  }
}

lvl <- bind_rows(
  bind_rows(base_rate) |>
    transmute(map, t, set = "base_rate", Resample, metric, value),
  bind_rows(econ) |>
    transmute(map, t, set = "economy", Resample, metric, value),
  en |>
    filter(set %in% c("numeric", "baseline")) |>
    transmute(map, t, set, Resample, metric, value),
  pooled_met |>
    filter(learner == "pooled_glmnet", t %in% checkpoints) |>
    transmute(map, t, set = "pooled_glmnet", Resample, metric, value)
)
summ <- lvl |>
  group_by(map, t, set, metric) |>
  summarise(mean = mean(value, na.rm = TRUE), .groups = "drop")
write.csv(lvl, file.path(out_dir, "progress_long.csv"), row.names = FALSE)
write.csv(summ, file.path(out_dir, "progress_summary.csv"), row.names = FALSE)
