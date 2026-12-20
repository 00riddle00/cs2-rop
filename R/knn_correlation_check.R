# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# =============================================================================
# knn_correlation_check.R — does correlation between features explain kNN's gap?
#
# Reviewer question 2: equipment, armour, health and players alive are strongly correlated;
# how does that affect kNN, and would weighting or dimensionality reduction help?
#
# Same data, folds (5 x 5 match-grouped, seed 2026), feature set (spatial / "objective") and
# tuning grid (k = 5, 15, ..., 75; k chosen by mean CV log-loss) as Part 4's kNN. Every
# transformation is fitted on the training folds only. Variants:
#   scaled      centred and scaled features (Part 4's kNN; a check of this script)
#   pca95       principal components explaining 95 % of the variance (rotation + truncation)
#   whitened95  the same components scaled to unit variance: each independent direction counts
#               once (Mahalanobis distance on the retained components)
#   en_selected only the features with a non-zero coefficient in an elastic net fitted on the
#               training folds (Part 4's tuned alpha and lambda), centred and scaled
#   baseline    the team-state set only (players alive, health, armour, equipment, money, bomb)
#
# Writes data/analysis/knn_check/knn_variants.csv (per map, checkpoint, variant: chosen k,
# CV log-loss, gap to the elastic net) and knn_variants_summary.csv (mean over checkpoints,
# paired differences with Nadeau-Bengio corrected 95 % intervals).
#   Rscript R/knn_correlation_check.R          (from the project root)
# =============================================================================
suppressPackageStartupMessages({
  library(dplyr)
  library(tidyr)
  library(caret)
  library(glmnet)
})
root <- Sys.getenv("CS2_ROOT", unset = ".")
Sys.setenv(CS2_PHASE = "none") # functions of test_set_eval.R only
source(file.path(root, "R", "test_set_eval.R")) # time_frame(), make_sets(), helpers
out_dir <- Sys.getenv(
  "CS2_KNN_OUT",
  unset = file.path(root, "data/analysis/knn_check")
)
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
cv_ref_file <- Sys.getenv(
  "CS2_CVREF",
  unset = file.path(root, "data/analysis/test_eval/cv_reference.csv")
)

k_grid <- seq(5, 75, by = 10)
variants <- c("scaled", "pca95", "whitened95", "en_selected", "baseline")
clip_ll <- \(p, y) {
  p <- pmin(pmax(p, 1e-15), 1 - 1e-15)
  -(y * log(p) + (1 - y) * log(1 - p))
}

# Training-fold transformation of one variant: returns train and test matrices.
transform_fold <- function(v, Xtr, Xte, ytr, best_en) {
  keep <- apply(Xtr, 2, \(c) stats::sd(c) > 0) # caret's "zv"
  Xtr <- Xtr[, keep, drop = FALSE]
  Xte <- Xte[, keep, drop = FALSE]
  mu <- colMeans(Xtr)
  s <- apply(Xtr, 2, stats::sd)
  Ztr <- sweep(sweep(Xtr, 2, mu), 2, s, "/")
  Zte <- sweep(sweep(Xte, 2, mu), 2, s, "/")
  if (v %in% c("scaled", "baseline")) {
    return(list(tr = Ztr, te = Zte))
  }
  if (v %in% c("pca95", "whitened95")) {
    pc <- stats::prcomp(Ztr, center = FALSE, scale. = FALSE)
    m <- which(cumsum(pc$sdev^2) / sum(pc$sdev^2) >= 0.95)[1]
    Str <- Ztr %*% pc$rotation[, seq_len(m), drop = FALSE]
    Ste <- Zte %*% pc$rotation[, seq_len(m), drop = FALSE]
    if (v == "whitened95") {
      Str <- sweep(Str, 2, pc$sdev[seq_len(m)], "/")
      Ste <- sweep(Ste, 2, pc$sdev[seq_len(m)], "/")
    }
    return(list(tr = Str, te = Ste, m = m))
  }
  if (v == "en_selected") {
    fit <- glmnet::glmnet(Ztr, ytr, family = "binomial", alpha = best_en$alpha)
    b <- as.matrix(coef(fit, s = best_en$lambda))[-1, 1]
    sel <- names(b)[b != 0]
    if (!length(sel)) {
      return(list(tr = NULL, te = NULL, m = 0))
    }
    return(list(
      tr = Ztr[, sel, drop = FALSE],
      te = Zte[, sel, drop = FALSE],
      m = length(sel)
    ))
  }
}

rows <- list()
per_resample <- list()
for (m in maps) {
  features <- read_features(file.path(
    feature_root,
    m,
    "round_features.parquet"
  ))
  groups_tbl <- read.csv(
    file.path(feature_root, m, "feature_groups.csv"),
    stringsAsFactors = FALSE
  ) |>
    mutate(map = m)
  folds <- make_match_folds(features$match_id, cv_folds, cv_repeats, seed)
  for (t in checkpoints) {
    res <- rd_cache(sprintf("%s_t%03d_full.rds", m, t))
    tf <- time_frame(features, groups_tbl, m, t)
    sets <- make_sets(tf$fam)
    df <- tf$df
    stopifnot(identical(sets$objective, res$sets$objective))
    y <- as.integer(df$outcome == "CT_win")
    X_obj <- make_matrix(df, sets$objective, drop_constant = TRUE)
    X_base <- make_matrix(df, sets$baseline, drop_constant = TRUE)
    idx <- index_from_folds(df$match_id, folds)
    kg <- k_grid[k_grid <= max(5, floor(min(lengths(idx)) / 2))]
    best_en <- res$slims[["objective|glmnet"]]$best
    for (rs in names(idx)) {
      tr <- idx[[rs]]
      te <- setdiff(seq_len(nrow(df)), tr)
      for (v in variants) {
        X <- if (v == "baseline") X_base else X_obj
        z <- transform_fold(
          v,
          X[tr, , drop = FALSE],
          X[te, , drop = FALSE],
          y[tr],
          best_en
        )
        for (k in kg) {
          p <- if (is.null(z$tr)) {
            rep(mean(y[tr]), length(te))
          } else {
            fit <- caret::knn3(z$tr, factor(y[tr], levels = c(0, 1)), k = k)
            predict(fit, z$te, type = "prob")[, "1"]
          }
          per_resample[[length(per_resample) + 1]] <- data.frame(
            map = m,
            t = t,
            variant = v,
            k = k,
            Resample = rs,
            ll = mean(clip_ll(p, y[te])),
            dims = if (is.null(z$m)) ncol(z$tr) else z$m
          )
        }
      }
    }
    # elastic-net reference per resample (Part 4's cached out-of-fold predictions)
    en <- res$slims[["objective|glmnet"]]$pred |>
      group_by(Resample) |>
      summarise(ll = mean(clip_ll(p, y)), .groups = "drop")
    per_resample[[length(per_resample) + 1]] <- data.frame(
      map = m,
      t = t,
      variant = "elastic_net",
      k = NA,
      Resample = en$Resample,
      ll = en$ll,
      dims = NA
    )
    message(m, " ", t, " s done")
  }
}
pr <- bind_rows(per_resample)

# k chosen per map, checkpoint and variant by mean CV log-loss (as caret does in Part 4)
chosen <- pr |>
  filter(variant != "elastic_net") |>
  group_by(map, t, variant, k) |>
  summarise(ll = mean(ll), dims = mean(dims), .groups = "drop") |>
  group_by(map, t, variant) |>
  slice_min(ll, n = 1, with_ties = FALSE) |>
  ungroup()
best_pr <- pr |>
  semi_join(
    chosen |> select(map, t, variant, k),
    by = c("map", "t", "variant", "k")
  ) |>
  bind_rows(pr |> filter(variant == "elastic_net"))
cv_ref <- read.csv(cv_ref_file, stringsAsFactors = FALSE)
tab <- chosen |>
  left_join(
    best_pr |>
      filter(variant == "elastic_net") |>
      group_by(map, t) |>
      summarise(en_ll = mean(ll), .groups = "drop"),
    by = c("map", "t")
  ) |>
  left_join(
    cv_ref |>
      filter(model == "objective|knn") |>
      select(map, t, part4_knn_ll = logLoss),
    by = c("map", "t")
  ) |>
  mutate(gap_to_en = ll - en_ll)
write.csv(tab, file.path(out_dir, "knn_variants.csv"), row.names = FALSE)

# Mean over checkpoints; paired differences per resample with the corrected resampled t-test.
J <- 25
nb_ci <- function(d) {
  s <- stats::sd(d)
  se <- sqrt((1 / length(d) + 1 / 4)) * s
  c(
    mean = mean(d),
    lo = mean(d) - qt(0.975, length(d) - 1) * se,
    hi = mean(d) + qt(0.975, length(d) - 1) * se
  )
}
wide <- best_pr |>
  select(map, t, variant, Resample, ll) |>
  pivot_wider(names_from = variant, values_from = ll)
summ <- list()
for (m in maps) {
  for (v in variants) {
    w <- wide |>
      filter(map == m) |>
      group_by(Resample) |>
      summarise(
        d_scaled = mean(.data[[v]] - scaled),
        d_en = mean(.data[[v]] - elastic_net),
        n = n(),
        .groups = "drop"
      ) |>
      filter(n == max(n)) # resamples present at every checkpoint
    a <- nb_ci(w$d_scaled)
    b <- nb_ci(w$d_en)
    summ[[length(summ) + 1]] <- tibble(
      map = m,
      variant = v,
      mean_ll = mean(tab$ll[tab$map == m & tab$variant == v]),
      dims = paste(
        range(round(tab$dims[tab$map == m & tab$variant == v])),
        collapse = "-"
      ),
      vs_scaled = a[["mean"]],
      vs_scaled_lo = a[["lo"]],
      vs_scaled_hi = a[["hi"]],
      vs_en = b[["mean"]],
      vs_en_lo = b[["lo"]],
      vs_en_hi = b[["hi"]],
      cells_better_than_scaled = sum(
        tab$ll[tab$map == m & tab$variant == v] <
          tab$ll[tab$map == m & tab$variant == "scaled"]
      )
    )
  }
}
summ <- bind_rows(summ)
write.csv(
  summ,
  file.path(out_dir, "knn_variants_summary.csv"),
  row.names = FALSE
)
message("Saved knn_variants.csv and knn_variants_summary.csv in ", out_dir)
