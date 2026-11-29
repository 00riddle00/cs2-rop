# =============================================================================
# cs2_helpers.R — shared analysis library for the CS2 round-outcome notebooks
#
#   source("cs2_helpers.R")   # first line of Part 2 and of both Part 3 notebooks
#
# Why this file exists
#   Part 2 (PCA and clustering of round states) and Part 3 (player positions,
#   Mirage and Dust2) answer different questions, but they must define the data
#   and evaluate models in exactly the same way, or their results cannot be
#   compared. This file is that common definition. Keeping it in one place means:
#     * one definition of "the round state at time t" (same rounds, same filters,
#       same outcome coding) in every notebook;
#     * one evaluation protocol: folds made of whole matches, the same metrics,
#       tuning on log-loss, so an AUC in Part 2 and an AUC in Part 3 mean the same thing;
#     * the notebooks contain the analysis and its interpretation, not plumbing;
#     * parallel computation that works on Windows (PSOCK workers), set up once.
#
# What it provides (and where it is used)
#   1. Packages and parallel backend ............ all notebooks
#      need(), start_parallel(), stop_parallel(), par_lapply()
#   2. Data: one live snapshot per round ......... all notebooks
#      load_snapshot_data(): rounds + round states -> the latest state at or before
#      t seconds after freeze end, with the outcome, buy types and regime attached,
#      and a flag for rounds that were still being played at t.
#   3. Feature sets and transforms .............. all notebooks
#      cs2_feature_sets (primary / fine / advantage / economy / condition),
#      add_advantage_features(), transform_features(), make_matrix(), filter_report()
#   4. Model evaluation with caret ............... all notebooks
#      grouped_index() (match-grouped repeated folds), cs2_summary() (AUC, sensitivity,
#      specificity, log-loss, Brier), cs2_control(), benchmark_specs() and
#      fit_benchmarks() (glm, elastic net, PLS-DA, PCA + logistic, k-means win rate,
#      k-NN, random forest, GBM), resample_long(), tuning_curve(), paired_diff_table().
#      Two custom caret models put the unsupervised steps inside the folds:
#      cs2_pca_glm (PCA -> logistic) and cs2_kmeans_rate (PCA -> k-means -> win rate).
#   5. PCA ....................................... Part 2
#      parallel_analysis(), pa_n_keep(), align_pca_signs(), fit_pca_block()
#   6. Clustering and validation indices ......... Part 2
#      run_clustering() (k-means, PAM, Manhattan PAM, Ward, average, complete, DIANA,
#      Gaussian mixture), internal_indices() (silhouette, Davies-Bouldin, Dunn, WSS),
#      hopkins_stat() / hopkins_compare() (clustering tendency vs. a permuted null),
#      nmi(), bcubed(), rv_coef(), linkage_sensitivity()
#   7. Stability under resampling of matches ..... Part 2
#      bootstrap_stability(), consensus_matrix(), pac_score(), stability_grid()
#   8. Clustering on a dissimilarity ............. Part 3 (T setups)
#      chisq_dist(), pam_diss_stability(), pam_k_table()
#
# Conventions used throughout
#   * Outcome: `outcome` is a factor with levels c("CT_win", "T_win"); `y` is 1 for a
#     CT win. caret reports probabilities of the first level, CT_win.
#   * Leakage rules: the outcome is never used to build components or clusters;
#     everything fitted from data (scaling, PCA, PLS, k-means, tuning) is refitted
#     inside each training fold; folds never split a match.
#   * Reproducibility: every random step takes a `seed` argument (default 2026).
# =============================================================================

# ---- 1. Packages & parallel backend -----------------------------------------
# Stops with an install command when a required package is missing.
need <- function(pkgs) {
  miss <- pkgs[!vapply(pkgs, requireNamespace, logical(1), quietly = TRUE)]
  if (length(miss)) {
    stop("Install missing packages first: install.packages(c(",
         paste0('"', miss, '"', collapse = ", "), "))", call. = FALSE)
  }
  invisible(TRUE)
}

# Registers a doParallel backend with all but one core (the backend used in the labs).
# On Linux/macOS the workers are forks; on Windows they are separate R processes
# (PSOCK). caret::train() and the stability loops below run on it.
# stop_parallel() releases the workers and returns to sequential execution.
start_parallel <- function(workers = max(1L, parallel::detectCores() - 1L)) {
  if (workers > 1 && requireNamespace("doParallel", quietly = TRUE)) {
    doParallel::registerDoParallel(cores = workers)
  } else {
    foreach::registerDoSEQ()
  }
  invisible(foreach::getDoParWorkers())
}
stop_parallel <- function() {
  if (requireNamespace("doParallel", quietly = TRUE)) try(doParallel::stopImplicitCluster(), silent = TRUE)
  foreach::registerDoSEQ()
}

# Path of this file, so that workers can source it. Search every frame for source()'s
# `ofile` (inside knitr/Quarto, source() is not frame 1); fall back to the working directory.
.cs2_helpers_file <- local({
  f <- NA_character_
  for (i in rev(seq_len(sys.nframe()))) {
    of <- tryCatch(sys.frame(i)$ofile, error = function(e) NULL)
    if (is.character(of) && length(of) == 1 && file.exists(of)) { f <- normalizePath(of); break }
  }
  if (is.na(f) && file.exists("cs2_helpers.R")) f <- normalizePath("cs2_helpers.R")
  f
})

# lapply that runs on the registered backend when there is one.
#
# Workers start without the notebook's objects. Two rules keep that working and cheap:
#  * FUN's own environment is copied into a fresh one whose parent is the global
#    environment, so only FUN's few captured values travel with each task, not
#    knitr's chunk environment (which holds all the data).
#  * A worker that lacks the helper functions sources this file into its global environment.
par_lapply <- function(X, FUN, packages = character()) {
  force(FUN)
  if (foreach::getDoParRegistered() && foreach::getDoParWorkers() > 1) {
    `%dopar%` <- foreach::`%dopar%`
    environment(FUN) <- list2env(as.list(environment(FUN), all.names = TRUE), parent = globalenv())
    hf <- .cs2_helpers_file
    if (is.na(hf)) stop("cs2_helpers.R not found; keep it next to the notebook (working directory).")
    foreach::foreach(item = X, .packages = packages) %dopar% {
      if (!exists("bootstrap_stability", envir = globalenv(), mode = "function")) {
        sys.source(hf, envir = globalenv())
      }
      FUN(item)
    }
  } else {
    lapply(X, FUN)
  }
}

# ---- 2. Data ---------------------------------------------------------------
# Reads rounds.parquet and round_states.parquet and returns
#   $rounds        one row per round, with the outcome coded three ways (`response`,
#                  `outcome`, `y`) and the regime (pistol / overtime / regulation);
#   $snapshot_all  one row per round: the latest state from freeze end onwards at or before
#                  `snapshot_s` seconds, joined with round-level fields (buy types,
#                  freeze-end equipment, previous-round result, round duration).
# `live_at_snapshot` is TRUE when the round lasted longer than `snapshot_s`. Rounds that
# had already ended carry their final state, which reveals the winner, so analyses keep
# only live rounds. `buy_combo` is the CT_T buy-type pair (e.g. "full_eco").
load_snapshot_data <- function(rounds_file, round_states_file, snapshot_s = 30) {
  rounds <- arrow::read_parquet(rounds_file) |>
    dplyr::as_tibble() |>
    dplyr::filter(!is.na(reason_name), !is.na(ct_win)) |>
    dplyr::mutate(
      response = factor(ct_win, levels = c(FALSE, TRUE), labels = c("T_win", "CT_win")),
      outcome  = factor(ifelse(ct_win, "CT_win", "T_win"), levels = c("CT_win", "T_win")),
      y        = as.integer(ct_win),
      regime   = dplyr::case_when(is_pistol_round %in% TRUE ~ "pistol",
                                  is_overtime %in% TRUE     ~ "overtime",
                                  TRUE                      ~ "regulation")
    )

  join_fields <- rounds |>
    dplyr::select(match_id, map, part, round_num, freeze_end_tick, response, outcome, y,
                  regime, reason_name, ct_buy_type, t_buy_type, ct_won_previous_round,
                  ct_equipment_freeze_end, t_equipment_freeze_end, round_duration_s)

  snapshot_all <- arrow::read_parquet(round_states_file) |>
    dplyr::as_tibble() |>
    dplyr::select(-dplyr::any_of(setdiff(names(join_fields), c("match_id", "map", "part", "round_num")))) |>
    dplyr::inner_join(join_fields, by = c("match_id", "map", "part", "round_num")) |>
    # tick >= freeze_end_tick: the snapshot taken exactly at freeze end (seconds = 0) is the
    # round-start state; later snapshot times always pick a later snapshot.
    dplyr::filter(!is.na(tick), tick >= freeze_end_tick, seconds <= snapshot_s) |>
    dplyr::group_by(match_id, map, part, round_num) |>
    dplyr::slice_max(order_by = seconds, n = 1, with_ties = FALSE) |>
    dplyr::ungroup() |>
    dplyr::mutate(live_at_snapshot = round_duration_s > snapshot_s,
                  buy_combo = paste(ct_buy_type, t_buy_type, sep = "_")) |>
    dplyr::arrange(map, match_id, part, round_num)

  list(rounds = rounds, snapshot_all = snapshot_all)
}

# ---- 3. Feature sets and transforms ----------------------------------------
# econ_vars: what each side brought into the round (freeze-end equipment value, money).
# cond_vars: the state at the snapshot (players alive, HP, armour, helmets, defuse kits,
#            current equipment value).
# inventory_vars: weapon and utility counts, the fine-grained alternative to the
#            equipment totals.
econ_vars <- c("ct_equipment_freeze_end", "t_equipment_freeze_end", "ct_money", "t_money")
cond_vars <- c("ct_alive", "t_alive", "ct_hp", "t_hp", "ct_armor", "t_armor",
               "ct_helmets", "t_helmets", "ct_defusers", "ct_equipment", "t_equipment")
inventory_vars <- c("ct_rifles", "t_rifles", "ct_awps", "t_awps", "ct_smgs", "t_smgs",
                    "ct_smokes", "t_smokes", "ct_flashes", "t_flashes", "ct_he", "t_he",
                    "ct_molotovs", "t_molotovs")
adv_pairs <- c("alive", "hp", "armor", "helmets", "equipment", "money", "equipment_freeze_end")

cs2_feature_sets <- list(
  primary   = c(econ_vars, cond_vars),
  fine      = c(econ_vars, setdiff(cond_vars, c("ct_equipment", "t_equipment")), inventory_vars),
  advantage = c(paste0("d_", adv_pairs), paste0("s_", adv_pairs), "ct_defusers"),
  economy   = econ_vars,
  condition = cond_vars
)

# CT - T differences (d_*) and CT + T sums (s_*): the "advantage" parametrisation.
add_advantage_features <- function(df) {
  for (v in adv_pairs) {
    df[[paste0("d_", v)]] <- df[[paste0("ct_", v)]] - df[[paste0("t_", v)]]
    df[[paste0("s_", v)]] <- df[[paste0("ct_", v)]] + df[[paste0("t_", v)]]
  }
  df
}

# Signed square root for money (stateless, so it cannot leak across folds).
transform_features <- function(df) {
  dplyr::mutate(df, dplyr::across(dplyr::contains("money"), \(x) sign(x) * sqrt(abs(x))))
}

# Numeric model matrix of the chosen columns. Stops on missing values (they must be
# handled explicitly in the notebook) and drops constant columns by default.
make_matrix <- function(df, vars, drop_constant = TRUE) {
  x <- as.matrix(dplyr::mutate(dplyr::select(df, dplyr::all_of(vars)),
                               dplyr::across(dplyr::everything(), as.numeric)))
  stopifnot(!anyNA(x))
  if (drop_constant) x <- x[, apply(x, 2, stats::sd) > 0, drop = FALSE]
  x
}

# Lab-style filters: caret::nearZeroVar and caret::findCorrelation, reported (not applied).
filter_report <- function(df, vars, cor_cutoff = 0.90) {
  x <- as.data.frame(make_matrix(df, vars, drop_constant = FALSE))
  nz <- caret::nearZeroVar(x, saveMetrics = TRUE)
  nz$variable <- rownames(nz)
  keep <- !nz$zeroVar
  hc <- caret::findCorrelation(stats::cor(x[, keep, drop = FALSE]), cutoff = cor_cutoff, names = TRUE)
  dplyr::as_tibble(nz) |>
    dplyr::relocate(variable) |>
    dplyr::mutate(high_corr_drop_candidate = variable %in% hc)
}

# ---- 4. caret infrastructure -----------------------------------------------
# Every model in every notebook is evaluated the same way: repeated k-fold CV in which a
# fold is a set of whole matches (rounds of one match are strongly correlated, so a
# round-level split would leak team and opponent information between train and test).
# Balanced folds of whole matches, repeated. Returned in caret's `index` format
# (training rows per resample). caret::groupKFold exists, but it draws fold sizes
# at random; with only ~30 matches per map, balanced folds are preferable.
grouped_index <- function(groups, k = 5, repeats = 1, seed = 2026) {
  set.seed(seed)
  ug <- unique(groups)
  out <- list()
  for (r in seq_len(repeats)) {
    f <- sample(rep_len(seq_len(k), length(ug)))[match(groups, ug)]
    for (j in seq_len(k)) out[[sprintf("Fold%d.Rep%02d", j, r)]] <- which(f != j)
  }
  out
}

# ROC AUC + sensitivity/specificity + log-loss + Brier in one summary.
cs2_summary <- function(data, lev = NULL, model = NULL) {
  p <- data[[lev[1]]]
  obs1 <- as.integer(data$obs == lev[1])
  c(caret::twoClassSummary(data, lev, model),
    caret::mnLogLoss(data, lev, model),
    Brier = mean((p - obs1)^2))
}

# trainControl with the match-grouped folds, class probabilities, the metrics above and
# out-of-fold predictions kept for calibration checks.
cs2_control <- function(index, ...) {
  caret::trainControl(method = "cv", index = index, classProbs = TRUE,
                      summaryFunction = cs2_summary, savePredictions = "final",
                      allowParallel = TRUE, ...)
}

# --- Custom caret model 1: PCA (fitted inside each fold) + logistic regression,
#     with the number of components as the tuning parameter.
#     Functions are self-contained so they also run on PSOCK workers.
cs2_pca_glm <- list(
  label = "PCA + logistic regression",
  library = NULL, type = "Classification", loop = NULL,
  parameters = data.frame(parameter = "ncomp", class = "numeric", label = "#Components"),
  grid = function(x, y, len = NULL, search = "grid") data.frame(ncomp = seq_len(min(len, ncol(x)))),
  fit = function(x, y, wts, param, lev, last, weights, classProbs, ...) {
    x <- as.matrix(x)
    mu <- colMeans(x); s <- apply(x, 2, stats::sd); s[!is.finite(s) | s == 0] <- 1
    pca <- stats::prcomp(sweep(sweep(x, 2, mu), 2, s, "/"), center = FALSE)
    k <- min(param$ncomp, ncol(pca$rotation))
    d <- data.frame(.y = as.integer(y == lev[1]), pca$x[, seq_len(k), drop = FALSE])
    g <- suppressWarnings(stats::glm(.y ~ ., family = stats::binomial, data = d))
    list(mu = mu, s = s, rot = pca$rotation[, seq_len(k), drop = FALSE], glm = g, lev = lev)
  },
  prob = function(modelFit, newdata, preProc = NULL, submodels = NULL) {
    z <- sweep(sweep(as.matrix(newdata), 2, modelFit$mu), 2, modelFit$s, "/")
    p <- as.numeric(stats::predict(modelFit$glm, newdata = as.data.frame(z %*% modelFit$rot),
                                   type = "response"))
    out <- data.frame(p, 1 - p); names(out) <- modelFit$lev; out
  },
  predict = function(modelFit, newdata, preProc = NULL, submodels = NULL) {
    z <- sweep(sweep(as.matrix(newdata), 2, modelFit$mu), 2, modelFit$s, "/")
    p <- as.numeric(stats::predict(modelFit$glm, newdata = as.data.frame(z %*% modelFit$rot),
                                   type = "response"))
    factor(ifelse(p >= 0.5, modelFit$lev[1], modelFit$lev[2]), levels = modelFit$lev)
  },
  sort = function(x) x[order(x$ncomp), , drop = FALSE],
  levels = function(x) x$lev
)

# --- Custom caret model 2: "clusters as a predictor". Inside each fold:
#     scale -> PCA (components kept by parallel analysis) -> k-means ->
#     smoothed CT win rate per cluster; a new round gets its nearest cluster's rate.
#     Tuning parameter: k. This puts the clustering on the same footing as the
#     supervised models in resamples().
cs2_kmeans_rate <- list(
  label = "k-means cluster win rate",
  library = NULL, type = "Classification", loop = NULL,
  parameters = data.frame(parameter = "k", class = "numeric", label = "#Clusters"),
  grid = function(x, y, len = NULL, search = "grid") data.frame(k = seq(2, len + 1)),
  fit = function(x, y, wts, param, lev, last, weights, classProbs, ...) {
    x <- as.matrix(x)
    mu <- colMeans(x); s <- apply(x, 2, stats::sd); s[!is.finite(s) | s == 0] <- 1
    z <- sweep(sweep(x, 2, mu), 2, s, "/")
    pca <- stats::prcomp(z, center = FALSE)
    obs <- pca$sdev^2
    sim <- replicate(50, eigen(stats::cor(apply(z, 2, sample)), symmetric = TRUE,
                               only.values = TRUE)$values)
    thr <- apply(sim, 1, stats::quantile, probs = 0.95)
    ff <- which(obs <= thr)[1]
    m <- max(2L, if (is.na(ff)) length(obs) else ff - 1L)
    sc <- pca$x[, seq_len(m), drop = FALSE]
    km <- stats::kmeans(sc, centers = param$k, nstart = 25, iter.max = 100)
    yy <- as.integer(y == lev[1])
    rate <- (tapply(yy, factor(km$cluster, levels = seq_len(param$k)), sum) + 1) /
      (tabulate(km$cluster, param$k) + 2)
    list(mu = mu, s = s, rot = pca$rotation[, seq_len(m), drop = FALSE],
         centres = km$centers, rate = as.numeric(rate), lev = lev)
  },
  prob = function(modelFit, newdata, preProc = NULL, submodels = NULL) {
    z <- sweep(sweep(as.matrix(newdata), 2, modelFit$mu), 2, modelFit$s, "/") %*% modelFit$rot
    C <- modelFit$centres
    d2 <- outer(rowSums(z^2), rowSums(C^2), "+") - 2 * z %*% t(C)
    p <- modelFit$rate[max.col(-d2, ties.method = "first")]
    out <- data.frame(p, 1 - p); names(out) <- modelFit$lev; out
  },
  predict = function(modelFit, newdata, preProc = NULL, submodels = NULL) {
    z <- sweep(sweep(as.matrix(newdata), 2, modelFit$mu), 2, modelFit$s, "/") %*% modelFit$rot
    C <- modelFit$centres
    d2 <- outer(rowSums(z^2), rowSums(C^2), "+") - 2 * z %*% t(C)
    p <- modelFit$rate[max.col(-d2, ties.method = "first")]
    factor(ifelse(p >= 0.5, modelFit$lev[1], modelFit$lev[2]), levels = modelFit$lev)
  },
  sort = function(x) x[order(x$k), , drop = FALSE],
  levels = function(x) x$lev
)

# The custom models only use base/stats functions, so their closures need no captured
# environment. Pointing them at the global environment stops caret from shipping the
# whole chunk environment to the workers with every resample.
.strip_env <- function(model) {
  lapply(model, \(el) { if (is.function(el)) environment(el) <- globalenv(); el })
}
cs2_pca_glm <- .strip_env(cs2_pca_glm)
cs2_kmeans_rate <- .strip_env(cs2_kmeans_rate)

# Model zoo, lab-style. All models share the same `index`, so resamples()/diff()
# compare them on identical match-grouped folds. Tuning is by log-loss.
benchmark_specs <- function(p) {
  list(
    glm         = list(method = "glm", preProcess = c("center", "scale")),
    glmnet      = list(method = "glmnet", preProcess = c("center", "scale"),
                       tuneGrid = expand.grid(alpha = c(0, 0.5, 1),
                                              lambda = 10^seq(-4, -0.5, length.out = 20))),
    pls         = list(method = "pls", preProcess = c("center", "scale"),
                       tuneGrid = data.frame(ncomp = seq_len(min(8, p)))),
    pca_glm     = list(method = cs2_pca_glm, tuneGrid = data.frame(ncomp = seq_len(min(8, p)))),
    kmeans_rate = list(method = cs2_kmeans_rate, tuneGrid = data.frame(k = 2:8)),
    # k-nearest neighbours (class::knn via caret): predicts from the k most similar rounds.
    # Scaling inside the resampling loop matters, because knn is distance-based.
    knn         = list(method = "knn", preProcess = c("center", "scale"),
                       tuneGrid = data.frame(k = seq(5, 75, by = 10))),
    rf          = list(method = "rf", ntree = 500,
                       tuneGrid = data.frame(mtry = unique(pmax(1, round(c(2, sqrt(p), p / 3)))))),
    gbm         = list(method = "gbm", verbose = FALSE,
                       tuneGrid = expand.grid(n.trees = c(50, 100, 200, 400),
                                              interaction.depth = 1:3,
                                              shrinkage = c(0.01, 0.05),
                                              n.minobsinnode = 20))
  )
}

# Trains the requested models (names from benchmark_specs) on the same folds and returns
# a named list of caret train objects, ready for resamples() / diff().
fit_benchmarks <- function(x, y, index, models, seed = 2026) {
  x <- as.data.frame(x)
  specs <- benchmark_specs(ncol(x))
  # k-NN cannot use more neighbours than a training fold has rounds (small late-round
  # samples): keep k values up to half of the smallest training fold.
  n_train <- min(lengths(index))
  specs$knn$tuneGrid <- subset(specs$knn$tuneGrid, k <= max(5, floor(n_train / 2)))
  ctrl <- cs2_control(index)
  purrr::map(stats::setNames(models, models), \(m) {
    set.seed(seed)
    args <- c(list(x = x, y = y, trControl = ctrl, metric = "logLoss", maximize = FALSE), specs[[m]])
    suppressWarnings(do.call(caret::train, args))
  })
}

# Long table of per-resample metrics for a named list of train objects.
resample_long <- function(fits) {
  rs <- caret::resamples(fits)
  tidyr::pivot_longer(rs$values, -Resample, names_to = c("model", "metric"),
                      names_sep = "~", values_to = "value")
}

# Paired model comparison as a tidy table. caret's diff() compares models resample by
# resample on the same folds; summary() gives the mean difference and a Bonferroni-
# adjusted paired t-test. Repeated CV makes the resamples overlap, so the p-values are
# optimistic and the size of the difference is the more useful number.
paired_diff_table <- function(fits, metric = "ROC") {
  sm <- summary(diff(caret::resamples(fits), metric = metric))
  tab <- sm$table[[metric]]
  mods <- rownames(tab)
  out <- list()
  for (i in seq_along(mods)) for (j in seq_along(mods)) if (i < j) {
    out[[length(out) + 1]] <- dplyr::tibble(
      model_a = mods[i], model_b = mods[j], metric = metric,
      mean_difference = suppressWarnings(as.numeric(tab[i, j])),   # model_a - model_b
      p_bonferroni = suppressWarnings(as.numeric(tab[j, i])))
  }
  dplyr::bind_rows(out)
}

# CV curve over the tuning parameter (for pls / pca_glm / kmeans_rate).
tuning_curve <- function(fit) {
  res <- fit$results
  par <- intersect(c("ncomp", "k"), names(res))
  if (!length(par)) return(NULL)
  dplyr::tibble(param = par, value = res[[par]], ROC = res$ROC, logLoss = res$logLoss)
}

# ---- 5. PCA utilities ------------------------------------------------------
# Horn's parallel analysis (eigenvalues of the correlation matrix; faster than prcomp).
parallel_analysis <- function(x, B = 200, q = 0.95, seed = 2026) {
  set.seed(seed)
  z <- scale(x)
  obs <- eigen(stats::cor(z), symmetric = TRUE, only.values = TRUE)$values
  sim <- replicate(B, eigen(stats::cor(apply(z, 2, sample)), symmetric = TRUE,
                            only.values = TRUE)$values)
  dplyr::tibble(component = seq_along(obs), observed = obs,
                pa_threshold = apply(sim, 1, stats::quantile, probs = q))
}
# Number of components whose eigenvalue exceeds the permutation threshold.
pa_n_keep <- function(pa) {
  first_fail <- which(pa$observed <= pa$pa_threshold)[1]
  if (is.na(first_fail)) nrow(pa) else first_fail - 1L
}

# PCA signs are arbitrary; flip each component so its largest |loading| is positive,
# which makes loadings comparable between maps and feature sets.
align_pca_signs <- function(pca) {
  s <- apply(pca$rotation, 2, \(v) sign(v[which.max(abs(v))]))
  pca$rotation <- sweep(pca$rotation, 2, s, `*`)
  pca$x <- sweep(pca$x, 2, s, `*`)
  pca
}

# Standardised PCA of one feature set, with parallel analysis. Keeps at least two
# components (m) for clustering and plotting; returns scores, the fit and the data.
fit_pca_block <- function(df, vars, B = 200, seed = 2026) {
  x <- make_matrix(df, vars)
  pca <- align_pca_signs(stats::prcomp(x, center = TRUE, scale. = TRUE))
  pa <- parallel_analysis(x, B = B, seed = seed)
  n_keep <- pa_n_keep(pa)
  m <- max(2L, n_keep)
  list(x = x, pca = pca, pa = pa, n_keep = n_keep, m = m,
       scores = pca$x[, seq_len(m), drop = FALSE], data = df)
}

# ---- 6. Clustering utilities -----------------------------------------------
# Squared Euclidean distances between the rows of a and b; nearest_centre() assigns
# rows to the closest centre, cluster_centres() returns the mean of each cluster.
sq_dist <- function(a, b) {
  d2 <- outer(rowSums(a^2), rowSums(b^2), "+") - 2 * a %*% t(b)
  d2[d2 < 0] <- 0
  d2
}
nearest_centre <- function(x, centres) max.col(-sq_dist(x, centres), ties.method = "first")
cluster_centres <- function(x, labels) {
  ks <- sort(unique(labels))
  do.call(rbind, lapply(ks, \(k) colMeans(x[labels == k, , drop = FALSE])))
}

# One interface to all partitioning methods used in Part 2; returns integer labels.
run_clustering <- function(x, k, method, d = NULL) {
  if (is.null(d) && method %in% c("ward", "average", "complete")) d <- stats::dist(x)
  out <- switch(
    method,
    kmeans  = stats::kmeans(x, centers = k, nstart = 25, iter.max = 100)$cluster,
    pam     = cluster::pam(x, k = k, cluster.only = TRUE, pamonce = 5),
    # L1 distance: less dominated by one large coordinate difference (clustering lab)
    pam_manhattan = cluster::pam(x, k = k, metric = "manhattan", cluster.only = TRUE, pamonce = 5),
    ward    = stats::cutree(stats::hclust(d, method = "ward.D2"), k = k),
    average = stats::cutree(stats::hclust(d, method = "average"), k = k),
    complete = stats::cutree(stats::hclust(d, method = "complete"), k = k),
    diana   = stats::cutree(stats::as.hclust(cluster::diana(x)), k = k),   # divisive
    gmm     = {
      fit <- tryCatch(mclust::Mclust(x, G = k, verbose = FALSE), error = \(e) NULL)
      if (is.null(fit)) rep(NA_integer_, nrow(x)) else fit$classification
    },
    stop("unknown method: ", method)
  )
  as.integer(out)
}

# Internal validity of a partition: average silhouette (higher is better), Davies-Bouldin
# (lower), Dunn (higher) and within-cluster sum of squares (for the elbow plot).
internal_indices <- function(x, labels, d = stats::dist(x)) {
  ks <- sort(unique(labels))
  centres <- cluster_centres(x, labels)
  sil <- cluster::silhouette(labels, d)
  S <- vapply(seq_along(ks), \(i) {
    xi <- x[labels == ks[i], , drop = FALSE]
    mean(sqrt(rowSums(sweep(xi, 2, centres[i, ])^2)))
  }, numeric(1))
  M <- as.matrix(stats::dist(centres))
  R <- outer(S, S, "+") / M
  diag(R) <- -Inf
  dm <- as.matrix(d)
  same <- outer(labels, labels, "==")
  dplyr::tibble(
    avg_silhouette = mean(sil[, "sil_width"]),
    davies_bouldin = mean(apply(R, 1, max)),
    dunn = min(dm[!same]) / max(dm[same]),
    wss = sum((x - centres[match(labels, ks), , drop = FALSE])^2)
  )
}

# Hopkins statistic (L3): H = sum(u) / (sum(u) + sum(w)).
hopkins_stat <- function(x, frac = 0.10, reps = 50, seed = 2026) {
  set.seed(seed)
  x <- as.matrix(x); n <- nrow(x); p <- ncol(x)
  m <- max(10L, floor(frac * n))
  lo <- apply(x, 2, min); hi <- apply(x, 2, max)
  h <- replicate(reps, {
    idx <- sample.int(n, m)
    d_real <- sq_dist(x[idx, , drop = FALSE], x)
    d_real[cbind(seq_len(m), idx)] <- Inf
    w <- sqrt(apply(d_real, 1, min))
    u_pts <- matrix(stats::runif(m * p, rep(lo, each = m), rep(hi, each = m)), nrow = m)
    u <- sqrt(apply(sq_dist(u_pts, x), 1, min))
    sum(u) / (sum(u) + sum(w))
  })
  c(hopkins = mean(h), hopkins_sd = stats::sd(h))
}

# Normalised mutual information between two labelings (0 = independent, 1 = identical).
nmi <- function(a, b) {
  p <- table(a, b) / length(a)
  pa <- rowSums(p); pb <- colSums(p)
  nz <- p > 0
  mi <- sum(p[nz] * log(p[nz] / outer(pa, pb)[nz]))
  ent <- \(q) -sum(q[q > 0] * log(q[q > 0]))
  den <- ent(pa) + ent(pb)
  if (den == 0) NA_real_ else 2 * mi / den
}

# RV coefficient: similarity of two configurations of the same rows (1 = identical up to
# rotation and scale). Used to compare PC score matrices of two feature sets.
rv_coef <- function(X, Y) {
  X <- scale(X, scale = FALSE); Y <- scale(Y, scale = FALSE)
  sum(crossprod(X, Y)^2) / sqrt(sum(crossprod(X)^2) * sum(crossprod(Y)^2))
}

# BCubed precision / recall / F (L3 and clustering lab): external validation per item.
bcubed <- function(labels, clusters, alpha = 0.5) {
  same_lab <- outer(labels, labels, "==")
  same_clu <- outer(clusters, clusters, "==")
  num <- rowSums(same_lab & same_clu)
  P <- mean(num / rowSums(same_clu)); R <- mean(num / rowSums(same_lab))
  c(bcubed_P = P, bcubed_R = R, bcubed_F1 = 2 * P * R / (P + R),
    bcubed_Falpha = 1 / (alpha / P + (1 - alpha) / R))
}

# Hopkins in two versions, each against a column-permuted null (same marginals,
# no joint structure):
#  * L3 formula (hopkins_stat above)
#  * hopkins::hopkins() as used in the clustering lab (Wright 2022, d-th power).
# On lattice/count data both are inflated, so only the observed-vs-null gap is informative.
hopkins_compare <- function(x, m, seed = 2026) {
  z <- scale(x)
  obs <- stats::prcomp(z)$x[, seq_len(m), drop = FALSE]
  set.seed(seed)
  null <- stats::prcomp(apply(z, 2, sample))$x[, seq_len(m), drop = FALSE]
  out <- c(hopkins_L3 = hopkins_stat(obs, seed = seed)[["hopkins"]],
           hopkins_L3_null = hopkins_stat(null, seed = seed)[["hopkins"]])
  if (requireNamespace("hopkins", quietly = TRUE)) {
    m_s <- max(10L, floor(nrow(obs) / 10))
    set.seed(seed); h_obs <- hopkins::hopkins(obs, m = m_s)
    set.seed(seed); h_null <- hopkins::hopkins(null, m = m_s)
    out <- c(out, hopkins_pkg = h_obs, hopkins_pkg_null = h_null)
  }
  out
}

# Sensitivity to linkage (clustering lab: dendrograms / tanglegram / entanglement).
# Cophenetic correlation of each tree with the input distances, and between trees.
linkage_sensitivity <- function(x) {
  d <- stats::dist(x)
  trees <- list(ward = stats::hclust(d, "ward.D2"), average = stats::hclust(d, "average"),
                complete = stats::hclust(d, "complete"), single = stats::hclust(d, "single"),
                diana = stats::as.hclust(cluster::diana(d)))
  coph <- lapply(trees, stats::cophenetic)
  fit <- dplyr::tibble(tree = names(trees),
                       cophenetic_vs_distance = vapply(coph, \(cd) stats::cor(cd, d), numeric(1)))
  pairs <- utils::combn(names(trees), 2, simplify = FALSE)
  between <- dplyr::tibble(
    tree_a = vapply(pairs, `[`, "", 1), tree_b = vapply(pairs, `[`, "", 2),
    cophenetic_cor = vapply(pairs, \(pr) stats::cor(coph[[pr[1]]], coph[[pr[2]]]), numeric(1)))
  list(trees = trees, fit = fit, between = between)
}

# ---- 7. Stability ----------------------------------------------------------
# Match-bootstrap stability: refit on a bootstrap sample of whole matches, assign every
# round to the nearest bootstrap centre and compare with the full-data partition (ARI).
# A reproducible clustering scores close to 1.
bootstrap_stability <- function(x, groups, k, method, B = 100, seed = 2026) {
  set.seed(seed)
  ref <- run_clustering(x, k, method)
  idx_by_group <- split(seq_len(nrow(x)), groups)
  ug <- names(idx_by_group)
  ari <- vapply(seq_len(B), \(b) {
    set.seed(seed + b)
    idx <- unlist(idx_by_group[sample(ug, length(ug), replace = TRUE)], use.names = FALSE)
    lab_b <- run_clustering(x[idx, , drop = FALSE], k, method)
    if (anyNA(lab_b)) return(NA_real_)
    pred <- nearest_centre(x, cluster_centres(x[idx, , drop = FALSE], lab_b))
    mclust::adjustedRandIndex(ref, pred)
  }, numeric(1))
  dplyr::tibble(k = k, method = method, mean_ari = mean(ari, na.rm = TRUE),
                q10_ari = unname(stats::quantile(ari, 0.10, na.rm = TRUE)))
}

# Consensus clustering: share of subsamples (80 % of matches) in which each pair of
# rounds lands in the same k-means cluster. pac_score() is the proportion of pairs with
# an ambiguous consensus (between 0.1 and 0.9); low PAC means a stable k.
consensus_matrix <- function(x, groups, k, B = 100, frac = 0.8, seed = 2026) {
  set.seed(seed)
  n <- nrow(x)
  idx_by_group <- split(seq_len(n), groups)
  ug <- names(idx_by_group)
  together <- matrix(0, n, n); sampled <- matrix(0, n, n)
  for (b in seq_len(B)) {
    idx <- unlist(idx_by_group[sample(ug, ceiling(frac * length(ug)))], use.names = FALSE)
    cl <- stats::kmeans(x[idx, , drop = FALSE], centers = k, nstart = 10, iter.max = 100)$cluster
    together[idx, idx] <- together[idx, idx] + outer(cl, cl, "==")
    sampled[idx, idx] <- sampled[idx, idx] + 1
  }
  cons <- together / pmax(sampled, 1)
  cons[sampled == 0] <- NA
  cons
}
pac_score <- function(cons, lower = 0.1, upper = 0.9) {
  v <- cons[lower.tri(cons)]
  mean(v > lower & v < upper, na.rm = TRUE)
}

# All (set, map, method, k) stability runs as independent parallel tasks.
# The worker function is built by a small factory whose environment holds only the
# evaluated values of B, B_cons and seed. This keeps each task small (the large PCA
# objects are not shipped with it) and makes the arguments available on PSOCK workers,
# which do not share the notebook's memory.
.stability_task_fun <- function(B, B_cons, seed) {
  force(B); force(B_cons); force(seed)
  function(t) {
    out <- bootstrap_stability(t$x, t$groups, t$k, t$method, B = B, seed = seed)
    out$pac <- if (t$method == "kmeans") {
      pac_score(consensus_matrix(t$x, t$groups, t$k, B = B_cons, seed = seed))
    } else NA_real_
    out$set <- t$set; out$map <- t$map
    out
  }
}

# Runs the stability tasks for every feature set, map, method and k; one row per task.
stability_grid <- function(pca_fits, sets, methods, k_grid, B = 100, B_cons = 100, seed = 2026) {
  tasks <- list()
  for (set in sets) for (mp in names(pca_fits[[set]])) {
    fit <- pca_fits[[set]][[mp]]
    for (meth in methods) for (k in k_grid) {
      tasks[[length(tasks) + 1]] <- list(set = set, map = mp, method = meth, k = k,
                                         x = fit$scores, groups = fit$data$match_id)
    }
  }
  res <- par_lapply(tasks, .stability_task_fun(B, B_cons, seed),
                    packages = c("cluster", "mclust", "dplyr"))
  dplyr::relocate(dplyr::bind_rows(res), set, map)
}

# ---- 8. Dissimilarity-based clustering (Part 3 setups) ---------------------
# Chi-square distance between histograms (L3): d(p, q) = 1/2 * sum((p - q)^2 / (p + q)).
chisq_dist <- function(P) {
  n <- nrow(P); D <- matrix(0, n, n)
  for (i in seq_len(n - 1)) {
    J <- (i + 1):n
    Q <- P[J, , drop = FALSE]
    num <- sweep(Q, 2, P[i, ])^2
    den <- sweep(Q, 2, P[i, ], "+")
    v <- 0.5 * rowSums(ifelse(den > 0, num / den, 0))
    D[J, i] <- v; D[i, J] <- v
  }
  stats::as.dist(D)
}

# Match-bootstrap stability of PAM on a dissimilarity: refit on resampled matches,
# assign every round to its nearest bootstrap medoid, ARI with the full-data partition.
pam_diss_stability <- function(D, groups, k, B = 100, seed = 2026) {
  Dm <- as.matrix(D)
  ref <- cluster::pam(D, k, diss = TRUE, cluster.only = TRUE)
  idx_by_group <- split(seq_len(nrow(Dm)), groups)
  ari <- vapply(seq_len(B), \(b) {
    set.seed(seed + b)
    idx <- unlist(idx_by_group[sample(names(idx_by_group), replace = TRUE)], use.names = FALSE)
    fit <- cluster::pam(stats::as.dist(Dm[idx, idx]), k, diss = TRUE)
    pred <- max.col(-Dm[, idx[fit$id.med], drop = FALSE], ties.method = "first")
    mclust::adjustedRandIndex(ref, pred)
  }, numeric(1))
  mean(ari)
}

# Silhouette + stability for every (dissimilarity, k), in parallel.
# Each task carries its own dissimilarity and groups; the worker function only holds B and seed.
.pam_k_task_fun <- function(B, seed) {
  force(B); force(seed)
  function(t) {
    fit <- cluster::pam(t$D, t$k, diss = TRUE)
    dplyr::tibble(dissimilarity = t$nm, k = t$k, avg_silhouette = fit$silinfo$avg.width,
                  bootstrap_ari = pam_diss_stability(t$D, t$groups, t$k, B = B, seed = seed))
  }
}

# Silhouette and match-bootstrap stability of PAM for each dissimilarity and k.
pam_k_table <- function(dissims, groups, k_grid, B = 100, seed = 2026) {
  tasks <- list()
  for (nm in names(dissims)) for (k in k_grid) {
    tasks[[length(tasks) + 1]] <- list(nm = nm, k = k, D = dissims[[nm]], groups = groups)
  }
  dplyr::bind_rows(par_lapply(tasks, .pam_k_task_fun(B, seed),
                              packages = c("cluster", "mclust", "dplyr")))
}
