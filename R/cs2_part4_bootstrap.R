#!/usr/bin/env Rscript
# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# Table 2 of the report: match-bootstrap intervals for the model comparison.
#
# Knits Part 4 (R/cs2_part4_boosting_ensembles_winstreak.qmd) from its cache.
# For each map, time and model, every round gets its out-of-fold prediction
# averaged over the five CV repeats. Matches are then resampled with
# replacement (2,000 times per map, the same draws for all times and models, so
# the comparisons stay paired), and the log-loss and AUC of each model minus
# those of the per-time elastic net on the same rounds are recomputed. All
# per-time learners use the objective set; the pooled elastic net is taken at
# each time's rounds. Writes to data/analysis/part4_tables/:
#
#   boot_cells.csv    map x time x model: the difference on the full sample
#                     (diff), its 2.5% and 97.5% quantiles over the draws (lo,
#                     hi) and the share of draws in which the model beats the
#                     elastic net (share_better)
#   boot_summary.csv  map x model: the same, with the differences averaged over
#                     the times within each draw (Table 2)
#
# Run from the repository root, with the Part 4 cache in
# data/analysis/part4_winstreak_cache/ (without it, the knit refits Part 4,
# which takes several hours):
#   Rscript R/cs2_part4_bootstrap.R

suppressMessages({
  library(dplyr)
  library(tidyr)
})

n_boot <- 2000
boot_seed <- 2026
out_dir <- "data/analysis/part4_tables"
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

# Knit Part 4 from the cache to get fits, ens, pooled and the helpers.
# No Rplots.pdf or figure/ folder from the plots drawn by the knit.
pdf(NULL)
knitr::opts_chunk$set(fig.path = file.path(tempdir(), "figure/"))
invisible(knitr::knit(
  "R/cs2_part4_boosting_ensembles_winstreak.qmd",
  output = file.path(tempdir(), "p4.md"),
  envir = globalenv(),
  quiet = TRUE
))

ref <- "objective|glmnet"
eps <- 1e-15

# Out-of-fold prediction of each round, averaged over the CV repeats.
oof_mean <- function(pred) {
  pred |>
    group_by(rowIndex) |>
    summarise(p = mean(p), y = first(y), .groups = "drop") |>
    arrange(rowIndex)
}

# Per-round predictions of all compared models at one map and time, aligned by
# round.
cell_preds <- function(m, t) {
  res <- fits[[paste(m, t)]]
  keys <- time_frame(m, t)$df |>
    transmute(rowIndex = row_number(), match_id, round_num)
  pool <- c(
    res$slims[paste0("objective|", c("glmnet", "knn", "rf", "xgb", "lgbm"))],
    ens[[paste(m, t)]]$objective
  )
  pool <- pool[!vapply(pool, is.null, logical(1))]
  pool <- pool[!duplicated(names(pool))]
  out <- purrr::imap_dfr(pool, \(s, nm) {
    oof_mean(s$pred) |> mutate(model = nm)
  }) |>
    inner_join(keys, by = "rowIndex")
  # The pooled elastic net, at this time's rounds.
  pr <- pooled[[m]]
  pooled_t <- pr$slims$glmnet$pred |>
    mutate(
      t = pr$keys$snapshot_s[rowIndex],
      match_id = pr$keys$match_id[rowIndex],
      round_num = pr$keys$round_num[rowIndex]
    ) |>
    filter(t == !!t) |>
    group_by(match_id, round_num) |>
    summarise(p = mean(p), y = first(y), .groups = "drop") |>
    mutate(model = "pooled|glmnet")
  wide <- bind_rows(
    out |> select(match_id, round_num, y, model, p),
    pooled_t
  ) |>
    pivot_wider(names_from = model, values_from = p) |>
    tidyr::drop_na()
  wide
}

# Weighted log-loss and AUC of one prediction vector for many weight vectors
# (columns of W).
wlogloss <- function(p, y, W) {
  p <- pmin(pmax(p, eps), 1 - eps)
  ll <- -(y * log(p) + (1 - y) * log(1 - p))
  as.numeric(crossprod(ll, W)) / colSums(W)
}
# Rounds with equal predictions form tie groups, in increasing order of p.
# P and N are the weights of CT and T wins per group, below the T-win weight
# in the groups under each group; ties count half.
wauc <- function(p, y, W) {
  g <- match(p, sort(unique(p)))
  P <- rowsum(W * y, g, reorder = TRUE)
  N <- rowsum(W * (1 - y), g, reorder = TRUE)
  below <- apply(N, 2, cumsum) - N
  colSums(P * (below + 0.5 * N)) / (colSums(P) * colSums(N))
}

set.seed(boot_seed)
cells <- list()
for (m in maps) {
  ts <- checkpoints
  preds <- purrr::map(setNames(ts, ts), \(t) cell_preds(m, t))
  matches <- sort(unique(unlist(purrr::map(preds, "match_id"))))
  draws <- replicate(
    n_boot,
    tabulate(
      match(sample(matches, replace = TRUE), matches),
      length(matches)
    )
  )
  for (t in ts) {
    d <- preds[[as.character(t)]]
    # Column 1 of W is the full sample, the others are the bootstrap draws.
    W <- cbind(1, draws[match(d$match_id, matches), , drop = FALSE])
    models <- setdiff(names(d), c("match_id", "round_num", "y"))
    ll <- purrr::map(setNames(models, models), \(md) wlogloss(d[[md]], d$y, W))
    au <- purrr::map(setNames(models, models), \(md) wauc(d[[md]], d$y, W))
    for (md in setdiff(models, ref)) {
      cells[[length(cells) + 1]] <- tibble(
        map = map_label[[m]],
        t = t,
        model = md,
        rounds = nrow(d),
        metric = c("logLoss", "ROC"),
        draws = list(ll[[md]] - ll[[ref]], au[[md]] - au[[ref]])
      )
    }
  }
}
cells <- bind_rows(cells)

summarise_draws <- function(x, metric) {
  full <- x[1]
  b <- x[-1]
  better <- if (metric == "logLoss") mean(b < 0) else mean(b > 0)
  tibble(
    diff = full,
    lo = unname(quantile(b, 0.025)),
    hi = unname(quantile(b, 0.975)),
    share_better = better
  )
}

boot_cells <- cells |>
  mutate(s = purrr::map2(draws, metric, summarise_draws)) |>
  select(-draws) |>
  unnest(s)

boot_summary <- cells |>
  group_by(map, model, metric) |>
  summarise(
    draws = list(Reduce(`+`, draws) / n()),
    times = n(),
    .groups = "drop"
  ) |>
  mutate(s = purrr::map2(draws, metric, summarise_draws)) |>
  select(-draws) |>
  unnest(s)

write.csv(boot_cells, file.path(out_dir, "boot_cells.csv"), row.names = FALSE)
write.csv(
  boot_summary,
  file.path(out_dir, "boot_summary.csv"),
  row.names = FALSE
)

options(width = 120)
print(
  boot_summary |>
    mutate(
      across(c(diff, lo, hi), \(v) round(v, 4)),
      share_better = round(share_better, 3)
    ) |>
    arrange(metric, map, diff),
  n = Inf
)
