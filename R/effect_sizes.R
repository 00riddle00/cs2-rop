# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# Effect sizes of the feature blocks on round-outcome probabilities (H0: the block makes no
# difference to out-of-match predictions).
#
# For each block (equipment and economy, players alive and health, bomb, win streak, position
# features, kill location) the elastic net is scored with and without it on the same Part 4
# match folds (5 folds x 5 repeats, seed 2026). The paired difference in log-loss per resample is
#   tested by the corrected resampled t-test of Nadeau and Bengio (2003), per map x time (Holm
#   across the nine times) and averaged over the times (one omnibus test per map);
#   tested for equivalence to zero within +-SESOI (two one-sided tests, same corrected variance);
#   translated into a relative change of the mean probability on the actual winner.
# Average marginal effects (percentage points of P(CT win)) of single variables come from a plain
# logistic regression per checkpoint, with a bootstrap of whole matches.
#
# Inputs: the Part 4 (win-streak) and Part 5 caches and the Part 3 win-streak feature exports.
# Only the elastic nets without the equipment block and without the players-alive block are new
# fits (cached under data/analysis/effect_sizes_cache/); everything else is read from the caches.
#   setwd("C:/Projects/cs2-rop"); source("R/effect_sizes.R")
# Outputs: effect_sizes.csv and marginal_effects.csv in data/analysis/effect_sizes/,
# fig_effect_sizes.pdf in reports/figures/.

suppressPackageStartupMessages({
  library(dplyr)
  library(tidyr)
  library(purrr)
  library(ggplot2)
  library(grid)
})
for (p in c("caret", "glmnet", "arrow")) {
  if (!requireNamespace(p, quietly = TRUE)) stop("Install ", p)
}

root <- Sys.getenv("CS2_ROOT", unset = "")
if (!nzchar(root)) {
  root <- if (file.exists("cs2-rop.Rproj")) getwd() else here::here()
}
if (!file.exists(file.path(root, "data/analysis/part4_winstreak_cache"))) {
  stop(
    "Caches not found under ",
    root,
    ": open cs2-rop.Rproj or setwd('C:/Projects/cs2-rop') first."
  )
}
feat_root <- file.path(root, "data/analysis/features_winstreak")
p4_cache <- file.path(root, "data/analysis/part4_winstreak_cache")
p5_cache <- file.path(root, "data/analysis/part5_cache")
es_cache <- file.path(root, "data/analysis/effect_sizes_cache")
out_dir <- Sys.getenv(
  "CS2_OUT",
  unset = file.path(root, "data/analysis/effect_sizes")
)
dir.create(es_cache, recursive = TRUE, showWarnings = FALSE)
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

maps <- c("de_dust2", "de_mirage")
map_label <- c(de_dust2 = "Dust2", de_mirage = "Mirage")
checkpoints <- c(0, 15, 30, 45, 60, 75, 90, 105, 115)
seed <- 2026
sesoi <- 0.005 # smallest effect of interest, log-loss (about 0.5 % of the mean probability on the winner)
B_ame <- 500 # match-bootstrap replicates for the marginal effects

# ---- helpers (as in R/cs2_helpers_winstreak.R) ------------------------------------------------------
make_matrix <- function(df, vars) {
  x <- as.matrix(mutate(
    select(df, all_of(vars)),
    across(everything(), as.numeric)
  ))
  stopifnot(!anyNA(x))
  x[, apply(x, 2, stats::sd) > 0, drop = FALSE]
}
make_match_folds <- function(match_ids, k = 5, repeats = 5, seed = 2026) {
  set.seed(seed)
  ug <- sort(unique(as.character(match_ids)))
  F <- vapply(
    seq_len(repeats),
    \(r) sample(rep_len(seq_len(k), length(ug))),
    integer(length(ug))
  )
  matrix(
    F,
    nrow = length(ug),
    dimnames = list(ug, sprintf("Rep%02d", seq_len(repeats)))
  )
}
index_from_folds <- function(match_id, F) {
  f <- F[as.character(match_id), , drop = FALSE]
  out <- list()
  for (r in seq_len(ncol(f))) {
    for (j in sort(unique(as.vector(F[, r])))) {
      tr <- which(f[, r] != j)
      if (length(tr) < length(match_id) && length(tr) > 0) {
        out[[sprintf("Fold%d.Rep%02d", j, r)]] <- tr
      }
    }
  }
  out
}
log_loss <- function(p, y) {
  p <- pmin(pmax(p, 1e-15), 1 - 1e-15)
  -mean(y * log(p) + (1 - y) * log(1 - p))
}
ll_by_resample <- function(pred) {
  pred |>
    group_by(Resample) |>
    summarise(value = log_loss(p, y), .groups = "drop")
}
cs2_summary <- function(data, lev = NULL, model = NULL) {
  c(
    caret::twoClassSummary(data, lev, model),
    caret::mnLogLoss(data, lev, model)
  )
}

# ---- data and folds (as in Part 4) --------------------------------------------------------------------
features <- map(setNames(maps, maps), \(m) {
  arrow::read_parquet(file.path(feat_root, m, "round_features.parquet")) |>
    as_tibble() |>
    mutate(
      outcome = factor(as.character(outcome), levels = c("CT_win", "T_win"))
    )
})
groups_tbl <- map_dfr(
  setNames(maps, maps),
  \(m) read.csv(file.path(feat_root, m, "feature_groups.csv")),
  .id = "map"
) |>
  as_tibble()
match_folds <- map(features, \(d) make_match_folds(d$match_id, 5, 5, seed))

time_frame <- function(m, t) {
  d <- features[[m]] |> filter(snapshot_s == t)
  d <- d[, vapply(d, \(v) !anyNA(v), logical(1))]
  g <- groups_tbl |> filter(map == m, feature %in% names(d))
  fam <- split(g$feature, g$group)
  usable <- function(vars, nm) {
    if (!length(vars) || nm == "slots") {
      return(vars)
    }
    vars[vapply(d[vars], \(v) isTRUE(stats::sd(v) > 0), logical(1))]
  }
  list(df = d, fam = imap(fam, usable))
}

# ---- new fits: baseline without the equipment block / without players alive ----------------------
en_grid <- expand.grid(
  alpha = c(0, 0.5, 1),
  lambda = 10^seq(-4, -0.5, length.out = 20)
)
fit_en <- function(df, vars, idx) {
  # Part 4's caret elastic net
  set.seed(seed)
  fit <- suppressWarnings(caret::train(
    x = as.data.frame(make_matrix(df, vars)),
    y = df$outcome,
    method = "glmnet",
    preProcess = c("zv", "center", "scale"),
    tuneGrid = en_grid,
    metric = "logLoss",
    maximize = FALSE,
    trControl = caret::trainControl(
      method = "cv",
      index = idx,
      classProbs = TRUE,
      summaryFunction = cs2_summary,
      savePredictions = "final"
    )
  ))
  as_tibble(fit$pred) |>
    transmute(Resample, rowIndex, p = CT_win, y = as.integer(obs == "CT_win"))
}
fit_small <- function(df, vars, idx) {
  # < 2 usable columns: intercept or plain logistic
  y <- as.integer(df$outcome == "CT_win")
  x <- if (length(vars)) make_matrix(df, vars) else NULL
  map_dfr(names(idx), \(rs) {
    tr <- idx[[rs]]
    te <- setdiff(seq_len(nrow(df)), tr)
    p <- if (is.null(x) || ncol(x) == 0) {
      rep(mean(y[tr]), length(te))
    } else {
      predict(
        suppressWarnings(glm(
          y ~ .,
          binomial,
          data.frame(y = y[tr], x[tr, , drop = FALSE])
        )),
        data.frame(x[te, , drop = FALSE]),
        type = "response"
      )
    }
    tibble(Resample = rs, rowIndex = te, p = p, y = y[te])
  })
}
equip_vars <- c(
  "ct_equipment",
  "t_equipment",
  "ct_equipment_freeze_end",
  "t_equipment_freeze_end",
  "ct_money",
  "t_money",
  "ct_armor",
  "t_armor",
  "ct_helmets",
  "t_helmets",
  "ct_defusers",
  "t_defusers"
)
alive_vars <- c("ct_alive", "t_alive", "ct_hp", "t_hp")
refit_file <- file.path(es_cache, "refits.rds")
if (
  file.exists(refit_file) &&
    all(c("no_equipment", "no_alive", "bomb_only") %in% readRDS(refit_file)$set)
) {
  refits <- readRDS(refit_file)
} else {
  refits <- list()
  for (m in maps) {
    for (t in checkpoints) {
      tf <- time_frame(m, t)
      base <- c(tf$fam$numeric, tf$fam$bomb)
      idx <- index_from_folds(tf$df$match_id, match_folds[[m]])
      for (nm in c("no_equipment", "no_alive", "bomb_only")) {
        vars <- switch(nm,
          no_equipment = setdiff(base, equip_vars),
          no_alive = setdiff(base, alive_vars),
          bomb_only = setdiff(base, c(equip_vars, alive_vars))
        )
        k <- if (length(vars)) ncol(make_matrix(tf$df, vars)) else 0
        pr <- if (k >= 2) {
          fit_en(tf$df, vars, idx)
        } else {
          fit_small(tf$df, vars, idx)
        }
        refits[[length(refits) + 1]] <- ll_by_resample(pr) |>
          mutate(map = map_label[[m]], t = t, set = nm)
      }
      message("refit ", m, " ", t, " s")
    }
  }
  refits <- bind_rows(refits)
  saveRDS(refits, refit_file)
}

# ---- cached Part 4 elastic nets ------------------------------------------------------------------------
p4 <- map_dfr(maps, \(m) {
  map_dfr(checkpoints, \(t) {
    res <- readRDS(file.path(
      p4_cache,
      sprintf("%s_t%03d_full.rds", m, t)
    ))$value
    imap_dfr(res$slims[grepl("\\|glmnet$", names(res$slims))], \(s, nm) {
      ll_by_resample(s$pred) |> mutate(set = sub("\\|glmnet$", "", nm))
    }) |>
      mutate(map = map_label[[m]], t = t)
  })
})
ll <- bind_rows(p4, refits)

# ---- block contrasts: log-loss with the block minus without (negative = the block helps) ---------------
families <- c(
  retake = "Retake feasibility",
  race = "Race to the target",
  carrier = "Bomb carrier",
  isolation = "Isolation",
  firepower = "Firepower near the site",
  movement = "Movement",
  mc_objective = "Site-weighted map control"
)
contrasts <- bind_rows(
  tibble(
    block = "Equipment and economy",
    with = "baseline",
    without = "no_equipment",
    tier = "primary"
  ),
  tibble(
    block = "Players alive and health",
    with = "baseline",
    without = "no_alive",
    tier = "primary"
  ),
  tibble(
    block = "Bomb",
    with = "baseline",
    without = "numeric",
    tier = "primary"
  ),
  tibble(
    block = "Team state (equipment and alive jointly)",
    with = "baseline",
    without = "bomb_only",
    tier = "primary"
  ),
  tibble(
    block = "Win streak",
    with = "baseline+streak",
    without = "baseline",
    tier = "primary"
  ),
  tibble(
    block = "All position features",
    with = "objective",
    without = "baseline+streak",
    tier = "primary"
  ),
  tibble(
    block = "Raw positions (slots)",
    with = "slots",
    without = "baseline",
    tier = "primary"
  ),
  tibble(
    block = "Placebo (permuted positions)",
    with = "placebo",
    without = "baseline",
    tier = "reference"
  ),
  tibble(
    block = "Positions vs their permuted copy",
    with = "objective",
    without = "placebo",
    tier = "reference"
  ),
  tibble(
    block = "Compact position summary",
    with = "compact",
    without = "baseline",
    tier = "family"
  ),
  tibble(
    block = "Target-site features",
    with = "target",
    without = "compact",
    tier = "family"
  ),
  tibble(
    block = unname(families),
    with = paste0("target+", names(families)),
    without = "target",
    tier = "family"
  )
)

diffs <- pmap_dfr(contrasts, \(block, with, without, tier) {
  a <- ll |>
    filter(set == with) |>
    select(map, t, Resample, a = value)
  b <- ll |>
    filter(set == without) |>
    select(map, t, Resample, b = value)
  inner_join(a, b, by = c("map", "t", "Resample")) |>
    transmute(block, tier, map, t, Resample, d = a - b)
})

# Part 5: kill location, one model per map over all kills (no time checkpoints)
p5 <- map_dfr(maps, \(m) {
  res <- readRDS(file.path(p5_cache, paste0("ml_", m, ".rds")))$value
  g <- \(st) ll_by_resample(res$slims[[paste(st, "glmnet", sep = "|")]]$pred)
  bind_rows(
    inner_join(g("state+kill+location"), g("state+kill"), by = "Resample") |>
      transmute(
        block = "Kill location (Part 5)",
        tier = "primary",
        map = map_label[[m]],
        t = NA_real_,
        Resample,
        d = value.x - value.y
      ),
    inner_join(g("placebo"), g("state+kill"), by = "Resample") |>
      transmute(
        block = "Kill-location placebo (Part 5)",
        tier = "reference",
        map = map_label[[m]],
        t = NA_real_,
        Resample,
        d = value.x - value.y
      ),
    inner_join(g("state+kill+location"), g("placebo"), by = "Resample") |>
      transmute(
        block = "Kill location vs its permuted copy (Part 5)",
        tier = "reference",
        map = map_label[[m]],
        t = NA_real_,
        Resample,
        d = value.x - value.y
      )
  )
})
diffs <- bind_rows(diffs, p5)

# ---- corrected resampled t-test (Nadeau and Bengio 2003) and equivalence (TOST) ---------------------
# Variance of the mean of J resample differences, inflated for the overlap of training sets:
# (1/J + n_test/n_train) * s^2, with n_test/n_train = 1/4 for 5-fold cross-validation.
nb_test <- function(d, ratio = 1 / 4, bound = sesoi) {
  J <- length(d)
  m <- mean(d)
  se <- sqrt((1 / J + ratio) * stats::var(d))
  df <- J - 1
  if (!is.finite(se) || se == 0) {
    se <- .Machine$double.eps
  }
  tq <- stats::qt(0.975, df)
  tibble(
    J = J,
    mean = m,
    se = se,
    lo = m - tq * se,
    hi = m + tq * se,
    p = 2 * stats::pt(-abs(m / se), df),
    p_tost = max(
      stats::pt((m + bound) / se, df, lower.tail = FALSE),
      stats::pt((m - bound) / se, df)
    )
  )
}
verdict <- function(p, p_tost, m) {
  case_when(
    p < 0.05 & m < 0 ~ "helps",
    p < 0.05 & m > 0 ~ "hurts",
    p_tost < 0.05 ~ "no meaningful effect",
    TRUE ~ "inconclusive"
  )
}

# A block that is absent or constant at a checkpoint (the bomb before any plant, players alive at
# 0 s) gives identical models: difference exactly 0, not testable, left out of the omnibus.
diffs <- diffs |>
  group_by(block, map, t) |>
  mutate(testable = any(abs(d) > 1e-12)) |>
  ungroup()
per_cell <- diffs |>
  filter(!is.na(t), testable) |>
  group_by(block, tier, map, t) |>
  reframe(nb_test(d)) |>
  group_by(block, map) |>
  mutate(
    p_holm = p.adjust(p, "holm"),
    p_tost_holm = p.adjust(p_tost, "holm")
  ) |>
  ungroup() |>
  mutate(scope = "time", verdict = verdict(p_holm, p_tost_holm, mean)) |>
  bind_rows(
    diffs |>
      filter(!is.na(t), !testable) |>
      distinct(block, tier, map, t) |>
      mutate(scope = "time", verdict = "not testable (block constant)")
  )
# Omnibus per map: each resample's difference averaged over the checkpoints (resamples are shared
# across times because the fold assignment is), then one corrected test. Part 5 has one value per resample.
# Family blocks (secondary): Holm across the families of a map. Primary blocks and references:
# one pre-specified test each.
omni <- diffs |>
  filter(testable) |>
  group_by(block, tier, map, Resample) |>
  summarise(d = mean(d), .groups = "drop") |>
  group_by(block, tier, map) |>
  reframe(nb_test(d)) |>
  group_by(tier, map) |>
  mutate(
    p_holm = if (first(tier) == "family") p.adjust(p, "holm") else p,
    p_tost_holm = if (first(tier) == "family") {
      p.adjust(p_tost, "holm")
    } else {
      p_tost
    }
  ) |>
  ungroup() |>
  mutate(
    scope = "all times",
    t = NA_real_,
    verdict = verdict(p_holm, p_tost_holm, mean)
  )

effects <- bind_rows(omni, per_cell) |>
  mutate(
    prob_change_pct = 100 * (exp(-mean) - 1),
    prob_lo_pct = 100 * (exp(-hi) - 1),
    prob_hi_pct = 100 * (exp(-lo) - 1)
  ) |>
  select(
    scope,
    block,
    tier,
    map,
    t,
    J,
    mean,
    se,
    lo,
    hi,
    p,
    p_holm,
    p_tost,
    p_tost_holm,
    verdict,
    prob_change_pct,
    prob_lo_pct,
    prob_hi_pct
  ) |>
  arrange(
    factor(scope, c("all times", "time")),
    factor(tier, c("primary", "family", "reference")),
    block,
    map,
    t
  )
write.csv(effects, file.path(out_dir, "effect_sizes.csv"), row.names = FALSE)

# ---- average marginal effects (percentage points of P(CT win)) ------------------------------------------
# Plain logistic regression per map and checkpoint on four interpretable differences; AME = mean
# change in the predicted probability over the rounds; 95 % CI from a bootstrap of whole matches.
ame_vars <- c(
  alive_diff = "+1 player alive (CT minus T)",
  equip_diff_k = "+$1,000 equipment (CT minus T)",
  bomb_planted = "Bomb planted",
  mc_net10 = "+10 pp net map control (CT)"
)
ame_frame <- function(m, t) {
  features[[m]] |>
    filter(snapshot_s == t) |>
    transmute(
      match_id,
      y = as.integer(outcome == "CT_win"),
      alive_diff = ct_alive - t_alive,
      equip_diff_k = (ct_equipment - t_equipment) / 1000,
      bomb_planted = as.numeric(bomb_planted),
      mc_net10 = mc_reachability_net / 0.1
    ) |>
    structure(t = t)
}
ame_once <- function(d) {
  vars <- names(ame_vars)[vapply(
    names(ame_vars),
    \(v) {
      stats::sd(d[[v]]) > 0 &&
        (v != "bomb_planted" || (sum(d[[v]]) >= 20 && sum(1 - d[[v]]) >= 20)) &&
        (v != "mc_net10" || attr(d, "t") > 0)
    },
    logical(1)
  )] # at 0 s every player is in spawn
  fit <- suppressWarnings(glm(reformulate(vars, "y"), binomial, d))
  p0 <- predict(fit, d, type = "response")
  out <- setNames(rep(NA_real_, length(ame_vars)), names(ame_vars))
  for (v in vars) {
    d1 <- d
    if (v == "bomb_planted") {
      d0 <- d
      d0[[v]] <- 0
      d1[[v]] <- 1
      out[[v]] <- mean(
        predict(fit, d1, type = "response") -
          predict(fit, d0, type = "response")
      )
    } else {
      d1[[v]] <- d1[[v]] + 1
      out[[v]] <- mean(predict(fit, d1, type = "response") - p0)
    }
  }
  100 * out
}
set.seed(seed)
ame <- map_dfr(maps, \(m) {
  map_dfr(checkpoints, \(t) {
    d <- ame_frame(m, t)
    est <- ame_once(d)
    by_match <- split(d, d$match_id)
    boot <- replicate(
      B_ame,
      ame_once(structure(
        bind_rows(by_match[sample(names(by_match), replace = TRUE)]),
        t = t
      ))
    )
    tibble(
      map = map_label[[m]],
      t = t,
      variable = unname(ame_vars),
      ame_pp = est,
      lo = apply(boot, 1, quantile, 0.025, na.rm = TRUE),
      hi = apply(boot, 1, quantile, 0.975, na.rm = TRUE),
      rounds = nrow(d)
    )
  })
})
write.csv(ame, file.path(out_dir, "marginal_effects.csv"), row.names = FALSE)

# ---- figure ------------------------------------------------------------------------------------------
minus <- \(x) gsub("-", "\u2212", format(x, trim = TRUE, drop0trailing = TRUE))
vcol <- c(
  helps = "#2166ac",
  hurts = "#b2182b",
  `no meaningful effect` = "grey50",
  inconclusive = "#e08214"
)
row_order <- c(
  "Team state (equipment and alive jointly)",
  "Equipment and economy",
  "Players alive and health",
  "Bomb",
  "Win streak",
  "All position features",
  "Raw positions (slots)",
  "Kill location (Part 5)",
  "Positions vs their permuted copy",
  "Kill location vs its permuted copy (Part 5)",
  "Placebo (permuted positions)"
)
row_lab <- c(
  `Team state (equipment and alive jointly)` = "Team state (equipment + alive)",
  `Equipment and economy` = "Equipment and economy",
  `Players alive and health` = "Players alive and health",
  Bomb = "Bomb",
  `Win streak` = "Win streak",
  `All position features` = "All position features",
  `Raw positions (slots)` = "Raw positions (slots)",
  `Kill location (Part 5)` = "Kill location",
  `Positions vs their permuted copy` = "Positions vs permuted copy",
  `Kill location vs its permuted copy (Part 5)` = "Kill location vs permuted copy",
  `Placebo (permuted positions)` = "Permuted positions (placebo)"
)
# Symmetric pseudo-log scale: linear within about +-0.005, logarithmic beyond, so the large state
# effects and the small position effects are both readable.
ll_trans <- scales::pseudo_log_trans(sigma = 0.004, base = 10)
ll_breaks <- c(-0.2, -0.1, -0.05, -0.02, 0, 0.02, 0.05) # panel b
ll_breaks_a <- c(-0.2, -0.05, -0.01, 0, 0.01) # panel a (narrower range)
ll_lab <- \(x) {
  ifelse(
    x == 0,
    "0",
    gsub("-", "\u2212", format(x, trim = TRUE, drop0trailing = TRUE))
  )
}
fa <- effects |>
  filter(scope == "all times", block %in% row_order) |>
  mutate(
    block = factor(block, rev(row_order)),
    verdict = factor(verdict, names(vcol))
  )
pa <- ggplot(fa, aes(mean, block, colour = verdict)) +
  annotate(
    "rect",
    xmin = -sesoi,
    xmax = sesoi,
    ymin = -Inf,
    ymax = Inf,
    fill = "grey90"
  ) +
  geom_hline(
    yintercept = 3.5,
    linewidth = 0.25,
    colour = "grey75",
    linetype = 2
  ) +
  geom_vline(xintercept = 0, linewidth = 0.3, colour = "grey40") +
  geom_errorbar(
    aes(xmin = lo, xmax = hi),
    width = 0,
    linewidth = 0.6,
    orientation = "y"
  ) +
  geom_point(size = 1.6) +
  facet_wrap(~map, nrow = 1) +
  scale_colour_manual(values = vcol, name = NULL, drop = FALSE) +
  scale_y_discrete(labels = row_lab) +
  scale_x_continuous(trans = ll_trans, breaks = ll_breaks_a, labels = ll_lab) +
  labs(
    x = "Log-loss with the block minus without, mean over 0\u2013115 s (negative = the block helps)",
    y = NULL
  ) +
  theme_minimal(base_size = 8) +
  theme(
    panel.grid.minor = element_blank(),
    panel.grid.major.y = element_blank(),
    legend.position = "top",
    legend.justification = "left",
    axis.text = element_text(size = 7, colour = "grey20"),
    axis.line.x = element_line(colour = "grey40", linewidth = 0.3),
    panel.spacing.x = unit(12, "pt"),
    legend.margin = margin(0, 0, 0, 0),
    legend.box.spacing = unit(2, "pt")
  )

key <- c(
  "Equipment and economy",
  "Players alive and health",
  "Bomb",
  "All position features"
)
kcol <- setNames(c("#542788", "#1b9aaa", "grey45", "#e08214"), key)
fb <- effects |>
  filter(scope == "time", block %in% key, !is.na(mean)) |>
  mutate(block = factor(block, key))
pb <- ggplot(fb, aes(t, mean, colour = block, fill = block)) +
  annotate(
    "rect",
    xmin = -Inf,
    xmax = Inf,
    ymin = -sesoi,
    ymax = sesoi,
    fill = "grey90"
  ) +
  geom_hline(yintercept = 0, linewidth = 0.3, colour = "grey40") +
  geom_ribbon(aes(ymin = lo, ymax = hi), alpha = 0.07, colour = NA) +
  geom_line(linewidth = 0.55) +
  geom_point(size = 1) +
  facet_wrap(~map, nrow = 1) +
  scale_colour_manual(values = kcol, name = NULL) +
  scale_fill_manual(values = kcol, name = NULL) +
  scale_x_continuous(
    breaks = checkpoints,
    labels = ifelse(checkpoints %in% c(0, 30, 60, 90, 115), checkpoints, "")
  ) +
  scale_y_continuous(trans = ll_trans, breaks = ll_breaks, labels = ll_lab) +
  labs(x = "Seconds after freeze end", y = "Log-loss with minus without") +
  theme_minimal(base_size = 8) +
  theme(
    panel.grid.minor = element_blank(),
    legend.position = "top",
    legend.justification = "left",
    axis.text = element_text(size = 7, colour = "grey20"),
    legend.margin = margin(0, 0, 0, 0),
    legend.box.spacing = unit(2, "pt"),
    axis.line = element_line(colour = "grey40", linewidth = 0.3),
    panel.spacing.x = unit(12, "pt"),
    plot.margin = margin(2, 4, 8, 2)
  )

draw <- function() {
  grid.newpage()
  pushViewport(viewport(
    layout = grid.layout(2, 1, heights = unit(c(0.52, 0.48), "null"))
  ))
  print(pa, vp = viewport(layout.pos.row = 1, layout.pos.col = 1))
  print(pb, vp = viewport(layout.pos.row = 2, layout.pos.col = 1))
  popViewport()
  grid.text(
    "a",
    x = unit(3, "pt"),
    y = unit(1, "npc") - unit(8, "pt"),
    gp = gpar(fontface = "bold", fontsize = 9)
  )
  grid.text(
    "b",
    x = unit(3, "pt"),
    y = unit(0.48, "npc") - unit(8, "pt"),
    gp = gpar(fontface = "bold", fontsize = 9)
  )
}
cairo_pdf(
  file.path(root, "reports/figures", "fig_effect_sizes.pdf"),
  width = 6,
  height = 5.4
)
draw()
invisible(dev.off())
message(
  "Saved effect_sizes.csv and marginal_effects.csv in ",
  out_dir,
  ", fig_effect_sizes.pdf in reports/figures/"
)
