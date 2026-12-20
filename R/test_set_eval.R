# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# =============================================================================
# test_set_eval.R — held-out test set: frozen final models and one-shot scoring
#
# Phase "freeze" (this file, run once before any test data are read):
#   refits every model of the model comparison on all 60 training games, map by map and
#   checkpoint by checkpoint, with the hyperparameters Part 4 chose by cross-validation
#   (read from data/analysis/part4_winstreak_cache; nothing is re-tuned):
#     per time   elastic net on the baseline set and on the objective (spatial) set,
#                k-NN, random forest, XGBoost and LightGBM on the objective set,
#                weighted ensemble of EN / RF / XGBoost / LightGBM (weights refitted on the
#                members' training out-of-fold predictions), plain averages EN+LightGBM and
#                XGBoost+LightGBM;
#     pooled     elastic net on all seconds of all rounds (round_features_dense), objective
#                set and baseline set, with the time interactions of Part 4.
#   As a check of the pipeline it also recomputes the cross-validated log-loss of both elastic
#   nets at every checkpoint from the same folds and tuning, and compares it with Part 4's cache.
#
# Writes data/analysis/test_eval/:
#   frozen_models.rds        the fitted models, feature lists and ensemble weights
#   frozen_manifest.csv      one row per model: map, t, model, tuning, training rows, features
#   cv_reference.csv         Part 4's cross-validated metrics of every frozen model (from the cache)
#   pipeline_check.csv       recomputed vs cached CV log-loss of the elastic nets
#
#   Rscript R/test_set_eval.R freeze          (from the project root)
#
# Phase "score" (run once): scores the frozen models on the held-out test games.
# PRE-REGISTERED EVALUATION (fixed 2026-12-09, after freezing, before any test data were read):
#   Rounds   regulation, non-pistol rounds live at each checkpoint (0-115 s), 21 test games per map.
#   Models   the 11 models of the model-comparison figure: per-time EN baseline / spatial, pooled EN
#            baseline / spatial, kNN, random forest, XGBoost, LightGBM, mean of EN and LightGBM,
#            weighted ensemble, mean of XGBoost and LightGBM.
#   Metrics  per map x checkpoint x model: log-loss (primary), AUC, Brier; calibration intercept and
#            slope (logistic recalibration of the predicted log-odds).
#   Intervals 2,000 bootstrap resamples of whole test games within each map (all checkpoints of a
#            game together), seed 2026, percentile 95 %. Averages over time: plain mean of the 9
#            checkpoints.
#   Claim 1  per map: mean test log-loss and AUC of the per-time spatial EN with 95 % intervals;
#            "carries over" if its cross-validated mean lies inside the test interval.
#   Claim 2  per map: mean log-loss gap (learner - per-time spatial EN) for kNN, RF, XGBoost,
#            LightGBM; XGBoost and LightGBM also pooled over maps. Interval > 0: EN better
#            (confirmed); < 0: reversed; otherwise inconclusive.
#   Descriptive only: spatial vs baseline, pooled vs per-time, ensembles, best model per cell,
#            calibration.
#   Rscript R/test_set_eval.R score
# Writes test_predictions.csv, test_results.csv, test_claims.csv, test_descriptive.csv and
# fig_test_validation.pdf to data/analysis/test_eval/.
# =============================================================================
suppressPackageStartupMessages({
  library(dplyr)
  library(tidyr)
  library(purrr)
  library(tibble)
  library(caret)
})
root <- Sys.getenv("CS2_ROOT", unset = "")
if (!nzchar(root)) {
  root <- if (file.exists("cs2-rop.Rproj")) getwd() else here::here()
}
source(file.path(root, "R", "cs2_helpers_winstreak.R"))
need(c("arrow", "caret", "glmnet", "randomForest", "xgboost", "lightgbm"))

phase <- commandArgs(trailingOnly = TRUE)[1]
if (is.na(phase)) {
  phase <- Sys.getenv("CS2_PHASE", unset = "freeze")
}
out_dir <- Sys.getenv(
  "CS2_OUT",
  unset = file.path(root, "data/analysis/test_eval")
)
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

# ---- settings of Part 4 (cs2_part4_boosting_ensembles_winstreak.qmd) -------------------
maps <- c("de_dust2", "de_mirage")
feature_root <- file.path(root, "data/analysis/features_winstreak")
cache_dir <- file.path(root, "data/analysis/part4_winstreak_cache")
seed <- 2026
cv_folds <- 5
cv_repeats <- 5
checkpoints <- c(0, 15, 30, 45, 60, 75, 90, 105, 115)
new_families <- c(
  "streak",
  "retake",
  "race",
  "carrier",
  "isolation",
  "firepower",
  "movement",
  "mc_objective"
)
members <- c("glmnet", "rf", "xgb", "lgbm") # weighted ensemble
averages <- list(
  linear_lgbm = c("glmnet", "lgbm"),
  hybrid_boost = c("xgb", "lgbm")
)
per_time_models <- c(
  "baseline|glmnet",
  "objective|glmnet",
  "objective|knn",
  "objective|rf",
  "objective|xgb",
  "objective|lgbm"
)
id_cols <- c(
  "map",
  "match_id",
  "round_num",
  "outcome",
  "tick",
  "snapshot_s",
  "mc_snapshot_s"
)
rd_cache <- function(f) readRDS(file.path(cache_dir, f))$value # cached() stores list(key, md5, value)

read_features <- function(f) {
  arrow::read_parquet(f, mmap = FALSE) |>
    as_tibble() |>
    mutate(
      outcome = factor(as.character(outcome), levels = c("CT_win", "T_win"))
    )
}

# time_frame() and make_sets() exactly as in Part 4 (chunk "sets").
time_frame <- function(features, groups_tbl, m, t) {
  d <- features |> filter(snapshot_s == t)
  d <- d[, vapply(d, \(v) !anyNA(v), logical(1))]
  g <- groups_tbl |> filter(map == m, feature %in% names(d))
  fam <- split(g$feature, g$group)
  usable <- function(vars, nm) {
    if (!length(vars) || nm == "slots") {
      return(vars)
    }
    vars[vapply(d[vars], \(v) isTRUE(stats::sd(v) > 0), logical(1))]
  }
  list(df = d, fam = purrr::imap(fam, usable))
}
make_sets <- function(fam) {
  g <- \(nm) if (is.null(fam[[nm]])) character() else fam[[nm]]
  base <- c(g("numeric"), g("bomb"))
  target <- unique(c(base, g("compact"), g("target")))
  objective <- unique(c(target, unlist(lapply(new_families, g))))
  list(baseline = base, objective = objective)
}
# Pooled elastic net (Part 4, chunk "pooled-fit"): the dense rows, time interactions.
pool_specs <- function(p, vars) {
  s <- part4_specs(p, vars)
  s$glmnet$tuneGrid <- expand.grid(
    alpha = c(0, 0.5, 1),
    lambda = 10^seq(-5, -1, length.out = 15)
  )
  s
}
pooled_design <- function(d, feats) {
  X0 <- make_matrix(d, feats, drop_constant = FALSE)
  tau <- d$snapshot_s / 115
  X <- cbind(X0, sweep(X0, 1, tau, "*"), tau = tau, tau2 = tau^2)
  colnames(X)[ncol(X0) + seq_len(ncol(X0))] <- paste0(colnames(X0), "_x_t")
  X
}

# One caret fit on all rows with a fixed tuning (trainControl "none": no resampling).
fit_final <- function(x, y, spec, best) {
  spec$tuneGrid <- as.data.frame(best)
  set.seed(seed)
  args <- c(
    list(
      x = as.data.frame(x),
      y = y,
      metric = "logLoss",
      trControl = caret::trainControl(method = "none", classProbs = TRUE)
    ),
    spec
  )
  slim_train(suppressWarnings(do.call(caret::train, args)))
}
# caret keeps a copy of the training data (and, through the call, of x) that prediction does not
# use; dropping it shrinks the pooled models from ~170 MB to < 1 MB. Predictions are unchanged.
slim_train <- function(o) {
  o$trainingData <- NULL
  o$call <- NULL
  o$finalModel$call <- NULL
  o
}
# Convex ensemble weights (softmax), minimising log-loss of the members' predictions.
fit_weights <- function(P, y) {
  obj <- function(a) {
    w <- exp(a) / sum(exp(a))
    p <- pmin(pmax(P %*% w, 1e-15), 1 - 1e-15)
    -mean(y * log(p) + (1 - y) * log(1 - p))
  }
  a <- stats::optim(rep(0, ncol(P)), obj, method = "BFGS")$par
  setNames(exp(a) / sum(exp(a)), colnames(P))
}
# Calibration intercept (recalibration-in-the-large, slope fixed at 1) and slope of a logistic
# recalibration of the predicted log-odds. NA where the fit does not converge (a model that gives
# probabilities of exactly 0 or 1, e.g. k-NN with all neighbours on one side).
calib <- function(p, y) {
  lp <- qlogis(pmin(pmax(p, 1e-6), 1 - 1e-6))
  fit_ok <- \(f) {
    if (
      isTRUE(f$converged) && all(is.finite(coef(f))) && all(abs(coef(f)) < 20)
    ) {
      coef(f)
    } else {
      NA
    }
  }
  a <- tryCatch(
    suppressWarnings(fit_ok(glm(y ~ offset(lp), family = binomial)))[1],
    error = \(e) NA
  )
  b <- tryCatch(
    suppressWarnings(fit_ok(glm(y ~ lp, family = binomial)))[2],
    error = \(e) NA
  )
  c(
    calib_intercept = unname(as.numeric(a)),
    calib_slope = unname(as.numeric(b))
  )
}
log_loss <- function(p, y) {
  p <- pmin(pmax(p, 1e-15), 1 - 1e-15)
  -mean(y * log(p) + (1 - y) * log(1 - p))
}
cv_metrics <- function(pred, model) {
  pred_metrics(pred) |>
    summarise(across(c(ROC, logLoss, Brier), mean), resamples = n()) |>
    mutate(model = model, .before = 1)
}

# =============================================================================
if (phase == "freeze") {
  frozen <- list(
    created = Sys.time(),
    seed = seed,
    checkpoints = checkpoints,
    versions = sapply(
      c("caret", "glmnet", "randomForest", "xgboost", "lightgbm"),
      \(p) as.character(packageVersion(p))
    ),
    per_time = list(),
    pooled = list()
  )
  manifest <- list()
  cv_ref <- list()
  check <- list()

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
      # The rows and feature sets must be Part 4's, or the cached tuning does not apply.
      stopifnot(
        nrow(df) == res$n,
        identical(sets$baseline, res$sets$baseline),
        identical(sets$objective, res$sets$objective),
        identical(as.integer(df$outcome == "CT_win"), res$y)
      )
      cell <- list(n = nrow(df), models = list(), cols = list())
      for (key in per_time_models) {
        st <- sub("\\|.*", "", key)
        lr <- sub(".*\\|", "", key)
        x <- make_matrix(df, sets[[st]], drop_constant = TRUE)
        spec <- part4_specs(ncol(x), colnames(x))[[lr]]
        best <- res$slims[[key]]$best
        cell$models[[key]] <- fit_final(x, df$outcome, spec, best)
        cell$cols[[key]] <- colnames(x)
        manifest[[length(manifest) + 1]] <- tibble(
          map = m,
          t = t,
          model = key,
          n_train = nrow(x),
          n_features = ncol(x),
          tuning = paste(
            names(best),
            signif(unlist(best), 4),
            sep = "=",
            collapse = ", "
          )
        )
        cv_ref[[length(cv_ref) + 1]] <- cv_metrics(
          res$slims[[key]]$pred,
          key
        ) |>
          mutate(map = m, t = t, .before = 1)
      }
      # Ensembles: weights from all training out-of-fold predictions of the members.
      wide <- purrr::imap(
        res$slims[paste("objective", members, sep = "|")],
        \(s, nm) {
          select(s$pred, Resample, rowIndex, y, !!sub(".*\\|", "", nm) := p)
        }
      ) |>
        purrr::reduce(inner_join, by = c("Resample", "rowIndex", "y"))
      cell$weights <- fit_weights(as.matrix(wide[members]), wide$y)
      cell$averages <- averages
      # Part 4's CV of the ensembles (weights fitted on the other folds of the repeat).
      sl <- res$slims[paste("objective", members, sep = "|")]
      names(sl) <- members
      e <- build_ensembles(sl, averages = averages, learn_from = members)
      for (nm in c(names(averages), "weighted")) {
        cv_ref[[length(cv_ref) + 1]] <- cv_metrics(
          e[[nm]]$pred,
          paste0("objective|", nm)
        ) |>
          mutate(map = m, t = t, .before = 1)
      }
      manifest[[length(manifest) + 1]] <- tibble(
        map = m,
        t = t,
        model = "objective|weighted",
        n_train = nrow(df),
        n_features = length(members),
        tuning = paste(
          names(cell$weights),
          round(cell$weights, 3),
          sep = "=",
          collapse = ", "
        )
      )
      frozen$per_time[[paste(m, t)]] <- cell

      # Pipeline check: CV of both elastic nets recomputed with Part 4's folds and tuning.
      idx <- index_from_folds(df$match_id, folds)
      for (key in c("baseline|glmnet", "objective|glmnet")) {
        st <- sub("\\|.*", "", key)
        x <- make_matrix(df, sets[[st]], drop_constant = TRUE)
        spec <- part4_specs(ncol(x), colnames(x))$glmnet
        spec$tuneGrid <- as.data.frame(res$slims[[key]]$best)
        set.seed(seed)
        fit <- suppressWarnings(do.call(
          caret::train,
          c(
            list(
              x = as.data.frame(x),
              y = df$outcome,
              trControl = cs2_control(idx),
              metric = "logLoss",
              maximize = FALSE
            ),
            spec
          )
        ))
        pr <- as_tibble(fit$pred) |>
          transmute(
            Resample,
            rowIndex,
            p = CT_win,
            y = as.integer(obs == "CT_win")
          )
        check[[length(check) + 1]] <- tibble(
          map = m,
          t = t,
          model = key,
          cached_logLoss = mean(pred_metrics(res$slims[[key]]$pred)$logLoss),
          recomputed_logLoss = mean(pred_metrics(pr)$logLoss)
        )
      }
      message(m, " ", t, " s: ", nrow(df), " rounds, frozen")
    }

    # Pooled elastic nets on the dense rows (all seconds), objective and baseline sets.
    dense <- read_features(file.path(
      feature_root,
      m,
      "round_features_dense.parquet"
    )) |>
      arrange(snapshot_s, match_id, round_num)
    feats_all <- setdiff(names(dense), id_cols)
    feats_all <- feats_all[vapply(
      dense[feats_all],
      \(v) !anyNA(v) && stats::sd(v) > 0,
      logical(1)
    )]
    for (set in c("objective", "baseline")) {
      pr <- rd_cache(sprintf(
        "%s_%s_step1.rds",
        m,
        if (set == "objective") "pooled" else "pooled_base"
      ))
      feats <- if (set == "baseline") {
        intersect(
          feats_all,
          groups_tbl |> filter(group %in% c("numeric", "bomb")) |> pull(feature)
        )
      } else {
        feats_all
      }
      stopifnot(identical(feats, pr$feats), nrow(dense) == pr$n)
      X <- pooled_design(dense, feats)
      spec <- pool_specs(ncol(X), colnames(X))$glmnet
      best <- pr$slims$glmnet$best
      key <- paste0("pooled_", if (set == "baseline") "base_" else "", "glmnet")
      frozen$pooled[[paste(m, key)]] <- list(
        model = fit_final(X, dense$outcome, spec, best),
        feats = feats,
        cols = colnames(X)
      )
      manifest[[length(manifest) + 1]] <- tibble(
        map = m,
        t = NA_real_,
        model = key,
        n_train = nrow(X),
        n_features = ncol(X),
        tuning = paste(
          names(best),
          signif(unlist(best), 4),
          sep = "=",
          collapse = ", "
        )
      )
      # Part 4's CV of the pooled model at each checkpoint second.
      cvp <- pr$slims$glmnet$pred |>
        mutate(t = pr$keys$snapshot_s[rowIndex]) |>
        filter(t %in% checkpoints)
      for (tt in checkpoints) {
        cv_ref[[length(cv_ref) + 1]] <- cv_metrics(filter(cvp, t == tt), key) |>
          mutate(map = m, t = tt, .before = 1)
      }
      message(m, " ", key, ": ", nrow(X), " rows, frozen")
    }
  }

  saveRDS(frozen, file.path(out_dir, "frozen_models.rds"))
  write.csv(
    bind_rows(manifest),
    file.path(out_dir, "frozen_manifest.csv"),
    row.names = FALSE
  )
  write.csv(
    bind_rows(cv_ref),
    file.path(out_dir, "cv_reference.csv"),
    row.names = FALSE
  )
  chk <- bind_rows(check) |>
    mutate(difference = recomputed_logLoss - cached_logLoss)
  write.csv(chk, file.path(out_dir, "pipeline_check.csv"), row.names = FALSE)
  message(
    "Frozen: ",
    length(frozen$per_time),
    " map x time cells, ",
    length(frozen$pooled),
    " pooled models. Largest |CV log-loss difference| in the pipeline check: ",
    signif(max(abs(chk$difference)), 3)
  )
}

# =============================================================================
if (phase == "score") {
  stopifnot(file.exists(file.path(out_dir, "frozen_models.rds")))
  if (
    file.exists(file.path(out_dir, "test_results.csv")) &&
      !nzchar(Sys.getenv("CS2_RESCORE"))
  ) {
    stop(
      "The test set has already been scored (",
      file.path(out_dir, "test_results.csv"),
      ").",
      call. = FALSE
    )
  }
  frozen <- readRDS(file.path(out_dir, "frozen_models.rds"))
  cv_ref <- read.csv(
    file.path(out_dir, "cv_reference.csv"),
    stringsAsFactors = FALSE
  )
  B <- 2000
  model_labels <- c(
    "baseline|glmnet" = "Per-time EN, baseline",
    "objective|glmnet" = "Per-time EN, + spatial",
    "pooled_base_glmnet" = "Pooled EN, baseline",
    "pooled_glmnet" = "Pooled EN, + spatial",
    "objective|rf" = "Random forest",
    "objective|xgb" = "XGBoost",
    "objective|lgbm" = "LightGBM",
    "objective|knn" = "k-nearest neighbours",
    "objective|linear_lgbm" = "Mean of EN, LightGBM",
    "objective|weighted" = "Weighted ensemble",
    "objective|hybrid_boost" = "Mean of XGBoost, LightGBM"
  )
  ref_model <- "objective|glmnet"
  clip <- \(p) pmin(pmax(p, 1e-15), 1 - 1e-15)
  prob <- \(fit, x) predict(fit, as.data.frame(x), type = "prob")$CT_win

  # ---- predictions ---------------------------------------------------------------------------
  preds <- list()
  for (m in maps) {
    test <- read_features(file.path(
      feature_root,
      m,
      "round_features_test.parquet"
    ))
    dense <- read_features(file.path(
      feature_root,
      m,
      "round_features_dense_test.parquet"
    ))
    for (t in checkpoints) {
      cell <- frozen$per_time[[paste(m, t)]]
      d <- test |>
        filter(snapshot_s == t) |>
        arrange(match_id, round_num)
      P <- sapply(names(cell$models), \(k) {
        prob(cell$models[[k]], as.matrix(d[cell$cols[[k]]]))
      })
      P <- matrix(P, nrow = nrow(d), dimnames = list(NULL, names(cell$models)))
      mem <- P[, paste0("objective|", members), drop = FALSE]
      colnames(mem) <- members
      ens <- cbind(
        `objective|weighted` = as.numeric(mem %*% cell$weights[members]),
        `objective|linear_lgbm` = rowMeans(mem[, averages$linear_lgbm]),
        `objective|hybrid_boost` = rowMeans(mem[, averages$hybrid_boost])
      )
      # Pooled models: the dense test rows at this second, matched round by round.
      dd <- dense |>
        filter(snapshot_s == t) |>
        select(-outcome) |>
        right_join(
          d |> select(match_id, round_num, outcome),
          by = c("match_id", "round_num")
        ) |>
        arrange(match_id, round_num)
      stopifnot(nrow(dd) == nrow(d), !anyNA(dd$snapshot_s))
      pool <- sapply(c("pooled_glmnet", "pooled_base_glmnet"), \(k) {
        pm <- frozen$pooled[[paste(m, k)]]
        prob(pm$model, pooled_design(dd, pm$feats)[, pm$cols, drop = FALSE])
      })
      pool <- matrix(
        pool,
        nrow = nrow(d),
        dimnames = list(NULL, c("pooled_glmnet", "pooled_base_glmnet"))
      )
      allp <- cbind(P, ens, pool)
      preds[[paste(m, t)]] <- as_tibble(allp) |>
        mutate(
          map = m,
          t = t,
          match_id = d$match_id,
          round_num = d$round_num,
          y = as.integer(d$outcome == "CT_win"),
          .before = 1
        ) |>
        pivot_longer(
          -c(map, t, match_id, round_num, y),
          names_to = "model",
          values_to = "p"
        )
    }
  }
  pred <- bind_rows(preds) |> filter(model %in% names(model_labels))
  write.csv(pred, file.path(out_dir, "test_predictions.csv"), row.names = FALSE)

  # ---- per map x checkpoint x model metrics, with calibration ------------------------------------
  res <- pred |>
    group_by(map, t, model) |>
    summarise(
      n = n(),
      ct_win_rate = mean(y),
      m = list(c(binary_metrics(p, y), calib(p, y))),
      .groups = "drop"
    ) |>
    unnest_wider(m) |>
    left_join(
      cv_ref |>
        select(
          map,
          t,
          model,
          cv_ROC = ROC,
          cv_logLoss = logLoss,
          cv_Brier = Brier
        ),
      by = c("map", "t", "model")
    ) |>
    mutate(label = model_labels[model])

  # ---- game bootstrap --------------------------------------------------------------------------
  # Log-loss is a mean over rows, so a resample of games only needs each game's sum and count.
  pred <- pred |> mutate(ll = -(y * log(clip(p)) + (1 - y) * log(1 - clip(p))))
  game_sums <- pred |>
    group_by(map, model, t, match_id) |>
    summarise(s = sum(ll), k = n(), .groups = "drop")
  set.seed(seed)
  boot <- list()
  for (m in maps) {
    g <- sort(unique(game_sums$match_id[game_sums$map == m]))
    W <- sapply(seq_len(B), \(b) {
      tabulate(match(sample(g, replace = TRUE), g), length(g))
    }) # games x B
    gs <- game_sums |>
      filter(map == m) |>
      mutate(gi = match(match_id, g))
    boot[[m]] <- gs |>
      group_by(model, t) |>
      summarise(
        ll = list({
          S <- numeric(length(g))
          K <- S
          S[gi] <- s
          K[gi] <- k
          colSums(W * S) / colSums(W * K)
        }),
        .groups = "drop"
      ) |>
      mutate(b = list(seq_len(B))) |>
      unnest(c(ll, b)) |>
      mutate(map = m)
    # AUC of the per-time spatial EN (not additive: recomputed with game weights).
    pe <- pred |>
      filter(map == m, model == ref_model) |>
      mutate(gi = match(match_id, g))
    auc_w <- function(p, y, w) {
      o <- order(p)
      p <- p[o]
      y <- y[o]
      w <- w[o]
      keep <- w > 0
      p <- p[keep]
      y <- y[keep]
      w <- w[keep]
      # weighted midranks; tied predictions share the weighted mean of their midranks
      cw <- cumsum(w)
      lo <- cw - w + 1
      mid <- (lo + cw) / 2
      mid <- ave(mid * w, p, FUN = sum) / ave(w, p, FUN = sum)
      n1 <- sum(w[y == 1])
      n0 <- sum(w[y == 0])
      (sum((w * mid)[y == 1]) - n1 * (n1 + 1) / 2) / (n1 * n0)
    }
    boot_auc <- sapply(seq_len(B), \(b) {
      mean(sapply(checkpoints, \(t) {
        i <- pe$t == t
        auc_w(pe$p[i], pe$y[i], W[pe$gi[i], b])
      }))
    })
    boot[[paste0(m, "_auc")]] <- tibble(map = m, b = seq_len(B), auc = boot_auc)
  }
  bll <- bind_rows(boot[maps])
  bauc <- bind_rows(boot[paste0(maps, "_auc")])
  # mean over the 9 checkpoints, per bootstrap resample
  bmean <- bll |>
    group_by(map, model, b) |>
    summarise(ll = mean(ll), .groups = "drop")
  q <- \(v) c(lo = unname(quantile(v, 0.025)), hi = unname(quantile(v, 0.975)))
  point <- res |>
    group_by(map, model) |>
    summarise(
      test_logLoss = mean(logLoss),
      test_ROC = mean(ROC),
      cv_logLoss = mean(cv_logLoss),
      cv_ROC = mean(cv_ROC),
      .groups = "drop"
    )

  # Claim 1: performance carries over (per-time spatial EN).
  claim1 <- point |>
    filter(model == ref_model) |>
    rowwise() |>
    mutate(
      ll_lo = q(bmean$ll[bmean$map == map & bmean$model == model])[["lo"]],
      ll_hi = q(bmean$ll[bmean$map == map & bmean$model == model])[["hi"]],
      auc_lo = q(bauc$auc[bauc$map == map])[["lo"]],
      auc_hi = q(bauc$auc[bauc$map == map])[["hi"]]
    ) |>
    ungroup() |>
    mutate(
      claim = "1: performance carries over",
      comparison = "per-time EN, + spatial",
      verdict_logLoss = ifelse(
        cv_logLoss >= ll_lo & cv_logLoss <= ll_hi,
        "carries over",
        "differs"
      ),
      verdict_ROC = ifelse(
        cv_ROC >= auc_lo & cv_ROC <= auc_hi,
        "carries over",
        "differs"
      )
    )

  # Claim 2: learner gaps to the per-time spatial EN (positive = EN better).
  gap_b <- bmean |>
    left_join(
      bmean |> filter(model == ref_model) |> select(map, b, ref = ll),
      by = c("map", "b")
    ) |>
    mutate(gap = ll - ref)
  gap_point <- point |>
    left_join(
      point |>
        filter(model == ref_model) |>
        select(map, ref_test = test_logLoss, ref_cv = cv_logLoss),
      by = "map"
    ) |>
    mutate(test_gap = test_logLoss - ref_test, cv_gap = cv_logLoss - ref_cv)
  verdict <- \(lo, hi) {
    ifelse(
      lo > 0,
      "confirmed (EN better)",
      ifelse(hi < 0, "reversed", "inconclusive")
    )
  }
  learners <- c(
    "objective|knn",
    "objective|rf",
    "objective|xgb",
    "objective|lgbm"
  )
  claim2 <- gap_point |>
    filter(model %in% learners) |>
    rowwise() |>
    mutate(
      lo = q(gap_b$gap[gap_b$map == map & gap_b$model == model])[["lo"]],
      hi = q(gap_b$gap[gap_b$map == map & gap_b$model == model])[["hi"]]
    ) |>
    ungroup()
  both <- gap_b |>
    filter(model %in% c("objective|xgb", "objective|lgbm")) |>
    group_by(model, b) |>
    summarise(gap = mean(gap), .groups = "drop")
  claim2_both <- gap_point |>
    filter(model %in% c("objective|xgb", "objective|lgbm")) |>
    group_by(model) |>
    summarise(
      test_gap = mean(test_gap),
      cv_gap = mean(cv_gap),
      .groups = "drop"
    ) |>
    rowwise() |>
    mutate(
      map = "both",
      lo = q(both$gap[both$model == model])[["lo"]],
      hi = q(both$gap[both$model == model])[["hi"]]
    ) |>
    ungroup()
  claim2 <- bind_rows(
    claim2 |> select(map, model, test_gap, cv_gap, lo, hi),
    claim2_both
  ) |>
    mutate(
      claim = "2: learner ranking",
      comparison = paste(model_labels[model], "minus per-time EN, + spatial"),
      verdict = verdict(lo, hi)
    )
  claims <- bind_rows(
    claim1 |>
      transmute(
        claim,
        map,
        comparison,
        test = test_logLoss,
        cv = cv_logLoss,
        lo = ll_lo,
        hi = ll_hi,
        verdict = verdict_logLoss,
        metric = "logLoss"
      ),
    claim1 |>
      transmute(
        claim,
        map,
        comparison,
        test = test_ROC,
        cv = cv_ROC,
        lo = auc_lo,
        hi = auc_hi,
        verdict = verdict_ROC,
        metric = "ROC"
      ),
    claim2 |>
      transmute(
        claim,
        map,
        comparison,
        test = test_gap,
        cv = cv_gap,
        lo,
        hi,
        verdict,
        metric = "logLoss gap"
      )
  )
  write.csv(claims, file.path(out_dir, "test_claims.csv"), row.names = FALSE)

  # Descriptive: every model's mean log-loss and gap to the per-time spatial EN, with intervals.
  desc <- gap_point |>
    rowwise() |>
    mutate(
      ll_lo = q(bmean$ll[bmean$map == map & bmean$model == model])[["lo"]],
      ll_hi = q(bmean$ll[bmean$map == map & bmean$model == model])[["hi"]],
      gap_lo = q(gap_b$gap[gap_b$map == map & gap_b$model == model])[["lo"]],
      gap_hi = q(gap_b$gap[gap_b$map == map & gap_b$model == model])[["hi"]]
    ) |>
    ungroup() |>
    mutate(label = model_labels[model]) |>
    left_join(
      res |>
        group_by(map, model) |>
        summarise(
          calib_intercept = mean(calib_intercept, na.rm = TRUE),
          calib_slope = mean(calib_slope, na.rm = TRUE),
          .groups = "drop"
        ),
      by = c("map", "model")
    ) |>
    select(
      map,
      model,
      label,
      test_logLoss,
      ll_lo,
      ll_hi,
      cv_logLoss,
      test_gap,
      gap_lo,
      gap_hi,
      cv_gap,
      test_ROC,
      cv_ROC,
      calib_intercept,
      calib_slope
    )
  write.csv(desc, file.path(out_dir, "test_descriptive.csv"), row.names = FALSE)
  # Per-checkpoint intervals of every model's log-loss.
  res <- res |>
    left_join(
      bll |>
        group_by(map, model, t) |>
        summarise(
          ll_lo = quantile(ll, 0.025),
          ll_hi = quantile(ll, 0.975),
          .groups = "drop"
        ),
      by = c("map", "model", "t")
    )
  write.csv(res, file.path(out_dir, "test_results.csv"), row.names = FALSE)
  message(
    "Scored ",
    n_distinct(pred$match_id),
    " test games; results in ",
    out_dir
  )
}

# =============================================================================
# Phase "describe": descriptive summaries from the saved test predictions (no model is run and
# no claim is changed): calibration per cell, the descriptive contrasts with game-bootstrap
# intervals, the best model per cell, and the figure.
#   Rscript R/test_set_eval.R describe
if (phase == "describe") {
  pred <- read.csv(
    file.path(out_dir, "test_predictions.csv"),
    stringsAsFactors = FALSE
  )
  res <- read.csv(
    file.path(out_dir, "test_results.csv"),
    stringsAsFactors = FALSE
  )
  desc <- read.csv(
    file.path(out_dir, "test_descriptive.csv"),
    stringsAsFactors = FALSE
  )
  cv_ref <- read.csv(
    file.path(out_dir, "cv_reference.csv"),
    stringsAsFactors = FALSE
  )
  B <- 2000
  clip <- \(p) pmin(pmax(p, 1e-15), 1 - 1e-15)

  # Calibration, recomputed with the robust fit (non-converged cells NA).
  cal <- pred |>
    group_by(map, t, model) |>
    summarise(m = list(calib(p, y)), .groups = "drop") |>
    unnest_wider(m)
  res <- res |>
    select(-any_of(c("calib_intercept", "calib_slope"))) |>
    left_join(cal, by = c("map", "t", "model"))
  write.csv(res, file.path(out_dir, "test_results.csv"), row.names = FALSE)
  cal_mean <- cal |>
    group_by(map, model) |>
    summarise(
      calib_cells = sum(!is.na(calib_intercept) & !is.na(calib_slope)),
      calib_intercept = mean(calib_intercept, na.rm = TRUE),
      calib_slope = mean(calib_slope, na.rm = TRUE),
      .groups = "drop"
    )
  desc <- desc |>
    select(-any_of(c("calib_intercept", "calib_slope", "calib_cells"))) |>
    left_join(cal_mean, by = c("map", "model"))
  write.csv(desc, file.path(out_dir, "test_descriptive.csv"), row.names = FALSE)

  # Descriptive contrasts (mean over the 9 checkpoints, game bootstrap as in the scoring).
  contrasts <- tribble(
    ~contrast, ~a, ~b,
    "Per-time EN: + spatial minus baseline", "objective|glmnet", "baseline|glmnet",
    "Pooled EN: + spatial minus baseline", "pooled_glmnet", "pooled_base_glmnet",
    "Spatial EN: pooled minus per-time", "pooled_glmnet", "objective|glmnet",
    "Baseline EN: pooled minus per-time", "pooled_base_glmnet", "baseline|glmnet",
    "Weighted ensemble minus per-time EN", "objective|weighted", "objective|glmnet"
  )
  pred <- pred |> mutate(ll = -(y * log(clip(p)) + (1 - y) * log(1 - clip(p))))
  gs <- pred |>
    group_by(map, model, t, match_id) |>
    summarise(s = sum(ll), k = n(), .groups = "drop")
  set.seed(seed)
  out <- list()
  for (m in maps) {
    g <- sort(unique(gs$match_id[gs$map == m]))
    W <- sapply(seq_len(B), \(b) {
      tabulate(match(sample(g, replace = TRUE), g), length(g))
    })
    mean_ll <- function(mod) {
      # B-vector: mean over checkpoints
      rowMeans(sapply(checkpoints, \(t) {
        x <- gs |> filter(map == m, model == mod, t == !!t)
        S <- K <- numeric(length(g))
        i <- match(x$match_id, g)
        S[i] <- x$s
        K[i] <- x$k
        colSums(W * S) / colSums(W * K)
      }))
    }
    pt <- \(mod) {
      mean(sapply(checkpoints, \(t) {
        x <- pred |> filter(map == m, model == mod, t == !!t)
        mean(x$ll)
      }))
    }
    cvm <- \(mod) mean(cv_ref$logLoss[cv_ref$map == m & cv_ref$model == mod])
    for (i in seq_len(nrow(contrasts))) {
      d <- mean_ll(contrasts$a[i]) - mean_ll(contrasts$b[i])
      out[[length(out) + 1]] <- tibble(
        map = m,
        contrast = contrasts$contrast[i],
        test = pt(contrasts$a[i]) - pt(contrasts$b[i]),
        lo = unname(quantile(d, 0.025)),
        hi = unname(quantile(d, 0.975)),
        cv = cvm(contrasts$a[i]) - cvm(contrasts$b[i])
      )
    }
  }
  write.csv(
    bind_rows(out),
    file.path(out_dir, "test_contrasts.csv"),
    row.names = FALSE
  )

  # Best model per map x checkpoint on the test games and in cross-validation.
  best <- res |>
    group_by(map, t) |>
    slice_min(logLoss, n = 1, with_ties = FALSE) |>
    select(map, t, test_best = label, test_logLoss = logLoss) |>
    left_join(
      res |>
        group_by(map, t) |>
        slice_min(cv_logLoss, n = 1, with_ties = FALSE) |>
        select(map, t, cv_best = label, cv_logLoss),
      by = c("map", "t")
    )
  write.csv(best, file.path(out_dir, "test_best_model.csv"), row.names = FALSE)
  message("Descriptive summaries written to ", out_dir)
}

# ---- figure: test versus cross-validation -------------------------------------------------------
if (phase == "describe") {
  suppressPackageStartupMessages(library(ggplot2))
  map_label <- c(de_dust2 = "Dust2", de_mirage = "Mirage")
  lab <- c(
    "objective|glmnet" = "Per-time EN, + spatial",
    "pooled_glmnet" = "Pooled EN, + spatial"
  )
  # a: log-loss per checkpoint, test (point, 95 % game-bootstrap interval) and CV (dashed line)
  a_dat <- res |>
    filter(model %in% names(lab)) |>
    mutate(Map = map_label[map], Model = factor(lab[model], levels = lab))
  dodge <- position_dodge(width = 5)
  pa <- ggplot(a_dat, aes(t, colour = Model)) +
    geom_line(
      aes(y = cv_logLoss, linetype = "Cross-validation (training games)"),
      linewidth = 0.4
    ) +
    geom_linerange(
      aes(ymin = ll_lo, ymax = ll_hi),
      position = dodge,
      linewidth = 0.35
    ) +
    geom_point(
      aes(y = logLoss, shape = "Test games (95 % interval)"),
      position = dodge,
      size = 1.3
    ) +
    facet_wrap(~Map, nrow = 1) +
    scale_colour_manual(values = c("grey15", "#6a3d9a"), name = NULL) +
    scale_linetype_manual(values = "dashed", name = NULL) +
    scale_shape_manual(values = 16, name = NULL) +
    scale_x_continuous(breaks = seq(0, 115, by = 30)) +
    labs(
      x = "Seconds after freeze end",
      y = "Log-loss (lower = better)",
      title = "a  Elastic nets: test log-loss per checkpoint against cross-validation"
    ) +
    theme_minimal(base_size = 8) +
    guides(
      colour = guide_legend(order = 1),
      shape = guide_legend(order = 2),
      linetype = guide_legend(order = 3)
    ) +
    theme(
      legend.position = "bottom",
      legend.box = "horizontal",
      legend.margin = margin(0, 0, 0, 0),
      legend.box.spacing = unit(2, "pt"),
      legend.spacing.x = unit(2, "pt"),
      plot.title = element_text(size = 8, face = "bold"),
      panel.grid.minor = element_blank()
    )
  # b: mean gap to the per-time spatial EN over the 9 checkpoints, test and CV
  order_lab <- c(
    "Per-time EN, baseline",
    "Pooled EN, baseline",
    "Pooled EN, + spatial",
    "Weighted ensemble",
    "Mean of EN, LightGBM",
    "Mean of XGBoost, LightGBM",
    "XGBoost",
    "LightGBM",
    "Random forest",
    "k-nearest neighbours"
  )
  b_dat <- desc |>
    filter(model != "objective|glmnet") |>
    mutate(Map = map_label[map], label = factor(label, levels = rev(order_lab)))
  pb <- ggplot(b_dat, aes(y = label)) +
    geom_vline(xintercept = 0, colour = "grey60", linewidth = 0.3) +
    geom_linerange(aes(xmin = gap_lo, xmax = gap_hi), linewidth = 0.35) +
    geom_point(
      aes(x = test_gap, shape = "Test games (95 % interval)"),
      size = 1.3
    ) +
    geom_point(aes(x = cv_gap, shape = "Cross-validation"), size = 1.3) +
    facet_wrap(~Map, nrow = 1) +
    scale_shape_manual(
      values = c("Test games (95 % interval)" = 16, "Cross-validation" = 1),
      name = NULL
    ) +
    labs(
      x = "Log-loss minus per-time EN, + spatial (mean of 9 checkpoints; > 0: EN better)",
      y = NULL,
      title = "b  Every model against the per-time elastic net"
    ) +
    theme_minimal(base_size = 8) +
    theme(
      legend.position = "bottom",
      plot.title = element_text(size = 8, face = "bold"),
      panel.grid.minor = element_blank()
    )
  # Two panels stacked with grid viewports (no extra package).
  fig_file <- file.path(
    Sys.getenv("CS2_FIG_DIR", unset = out_dir),
    "fig_test_validation.pdf"
  )
  grDevices::cairo_pdf(fig_file, width = 6, height = 5.8)
  grid::grid.newpage()
  grid::pushViewport(grid::viewport(
    layout = grid::grid.layout(2, 1, heights = grid::unit(c(0.95, 1.1), "null"))
  ))
  print(pa, vp = grid::viewport(layout.pos.row = 1, layout.pos.col = 1))
  print(pb, vp = grid::viewport(layout.pos.row = 2, layout.pos.col = 1))
  grDevices::dev.off()
  message("Figure: ", fig_file)
}
