# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# =============================================================================
# family_selection_check.R — feature families: size, use by the elastic net, value when added
#
# Reviewer question 3: how many features does each position family contain, and could a small
# set of the most informative features, selected across families, improve the prediction?
#
# For every map and checkpoint, per feature family (feature_groups.csv):
#   n             features in the family
#   in_objective  of those, features in the spatial ("objective") set at that checkpoint
#   nonzero       of those, non-zero coefficients in the final spatial elastic net
#                 (frozen model refitted on all 60 training games, data/analysis/test_eval/)
#   gain          cross-validated log-loss of "target + family" minus "target" (model-comparison
#                 cache; negative = the family helps)
# Nothing is refitted: the numbers come from the cached cross-validation predictions and the
# frozen models. Writes data/analysis/reviewer_checks/family_selection.csv and
# family_selection_summary.csv (means over the 9 checkpoints).
#   Rscript R/family_selection_check.R          (from the project root)
# =============================================================================
suppressPackageStartupMessages({
  library(dplyr)
  library(tidyr)
  library(glmnet)
})
root <- Sys.getenv("CS2_ROOT", unset = ".")
frozen_file <- Sys.getenv(
  "CS2_FROZEN",
  unset = file.path(root, "data/analysis/test_eval/frozen_models.rds")
)
out_dir <- Sys.getenv(
  "CS2_CHECK_OUT",
  unset = file.path(root, "data/analysis/reviewer_checks")
)
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
cache <- file.path(root, "data/analysis/part4_winstreak_cache")
maps <- c("de_dust2", "de_mirage")
checkpoints <- c(0, 15, 30, 45, 60, 75, 90, 105, 115)

fz <- readRDS(frozen_file)
# Mean over resamples of each resample's out-of-fold log-loss (as in the model comparison).
mean_ll <- function(pred) {
  p <- pmin(pmax(pred$p, 1e-15), 1 - 1e-15)
  mean(tapply(
    -(pred$y * log(p) + (1 - pred$y) * log(1 - p)),
    pred$Resample,
    mean
  ))
}
rows <- list()
for (m in maps) {
  g <- read.csv(
    file.path(
      root,
      "data/analysis/features_winstreak",
      m,
      "feature_groups.csv"
    ),
    stringsAsFactors = FALSE
  )
  for (t in checkpoints) {
    r <- readRDS(file.path(cache, sprintf("%s_t%03d_full.rds", m, t)))$value
    base <- mean_ll(r$slims[["target|glmnet"]]$pred)
    fit <- fz$per_time[[paste(m, t)]]$models[["objective|glmnet"]]
    b <- as.matrix(coef(fit$finalModel, s = fit$finalModel$lambdaOpt))[-1, 1]
    nz <- names(b)[b != 0]
    for (fam in unique(g$group)) {
      key <- paste0("target+", fam, "|glmnet")
      rows[[length(rows) + 1]] <- data.frame(
        map = m,
        t = t,
        family = fam,
        n = sum(g$group == fam),
        in_objective = sum(names(b) %in% g$feature[g$group == fam]),
        nonzero = sum(nz %in% g$feature[g$group == fam]),
        gain = if (key %in% names(r$slims)) {
          mean_ll(r$slims[[key]]$pred) - base
        } else {
          NA
        }
      )
    }
  }
}
fam <- bind_rows(rows)
write.csv(fam, file.path(out_dir, "family_selection.csv"), row.names = FALSE)
summ <- fam |>
  group_by(map, family) |>
  summarise(
    n = first(n),
    in_objective = mean(in_objective),
    kept = mean(nonzero),
    gain = mean(gain, na.rm = TRUE),
    .groups = "drop"
  ) |>
  mutate(gain = ifelse(is.nan(gain), NA, gain))
write.csv(
  summ,
  file.path(out_dir, "family_selection_summary.csv"),
  row.names = FALSE
)
message(
  "Saved family_selection.csv and family_selection_summary.csv in ",
  out_dir
)
