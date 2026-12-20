#!/usr/bin/env Rscript
# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# Noise bands of Part 4's paired comparisons, used in the Results of the
# report.
#
# Knits Part 4 (R/cs2_part4_boosting_ensembles_winstreak.qmd) from its cache
# and, for every comparison against a reference model on the same 25 resamples
# (5-fold match-grouped CV repeated five times), computes the mean paired
# difference and a 95% band. The variance is corrected for overlapping training
# sets (Nadeau and Bengio, 2003): se = sd * sqrt(1/n + 1/4), where 1/4 is the
# test-to-training ratio of 5-fold CV. A difference is clear when |mean| >
# hw95. Writes to data/analysis/part4_tables/:
#
#   nb_en.csv    elastic-net feature sets vs the baseline (state + bomb)
#   nb_fam.csv   single position families vs the target set
#   nb_lr.csv    learners vs the elastic net, objective set
#   nb_ens.csv   ensembles vs the elastic net
#   nb_grid.csv  feature sets vs the baseline on the 5-second time grid
#   nb_pool.csv  pooled models vs the per-time elastic net
#
# Columns: n, mean, sd, se_corr, hw95 (half-width of the band), t_corr (mean /
# se_corr).
#
# Run from the repository root, with the Part 4 cache in
# data/analysis/part4_winstreak_cache/ (without it, the knit refits Part 4,
# which takes several hours):
#   Rscript R/cs2_part4_noise_bands.R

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

nb <- function(d, ref, by) {
  r <- d |>
    filter(model == ref) |>
    select(all_of(by), metric, Resample, ref_v = value)
  d |>
    filter(model != ref) |>
    inner_join(r, by = c(by, "metric", "Resample")) |>
    mutate(diff = value - ref_v) |>
    group_by(across(all_of(c(by, "model", "metric")))) |>
    summarise(n = n(), mean = mean(diff), sd = sd(diff), .groups = "drop") |>
    mutate(
      se_corr = sd * sqrt(1 / n + 1 / 4),
      hw95 = 1.96 * se_corr,
      t_corr = mean / se_corr
    )
}

res <- list(
  nb_en = nb(en, "baseline", c("map", "t")),
  nb_fam = nb(
    en |> filter(set == "target" | startsWith(set, "target+")),
    "target",
    c("map", "t")
  ),
  nb_lr = nb(
    lr |> filter(set == "objective") |> mutate(model = as.character(learner)),
    "glmnet",
    c("map", "t")
  ),
  nb_ens = nb(
    ens_met |> mutate(model = as.character(learner)),
    "glmnet",
    c("map", "t", "set")
  ),
  nb_grid = nb(
    grid_met |> select(-n, -planted) |> mutate(model = set),
    "baseline",
    c("map", "t", "learner")
  ),
  nb_pool = nb(cmp |> mutate(model = learner), "per_time_glmnet", c("map", "t"))
)
for (nm in names(res)) {
  write.csv(
    res[[nm]],
    file.path(out_dir, paste0(nm, ".csv")),
    row.names = FALSE
  )
}
