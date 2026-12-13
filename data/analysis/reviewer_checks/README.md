# Checks for the reviewers' questions

Scripts that reproduce the numbers on the three backup slides answering the review
(`reviewer_qa_slides.tex`). Run them from the project root with the project's R environment (renv).

## What they need

- The model-comparison cache: `data/analysis/part4_winstreak_cache/` (cross-validated fits of
  `R/cs2_part4_boosting_ensembles_winstreak.qmd`).
- The training features: `data/analysis/features_winstreak/<map>/round_features.parquet` and
  `feature_groups.csv` (Part 3 notebooks).
- The frozen models and CV reference: `data/analysis/test_eval/frozen_models.rds` and
  `cv_reference.csv`, made by `Rscript R/test_set_eval.R freeze`.
- `R/cs2_helpers_winstreak.R` and `R/test_set_eval.R` (functions only; nothing is scored).

Every check uses the same match-grouped folds (5 x 5, seed 2026) as the model comparison.

## Q1: random split versus held-out matches

No script. The numbers on the slide (kNN AUC 0.953 random split vs 0.730 by match; logistic
regression 0.835 vs 0.849) come from the earlier comparison reported in the paper, which followed
CS2_RoundPrediction's setup: snapshots at the round start, every 10 s, 5 ticks after each kill and
at the plant; random split of snapshots; scaler fitted on all data; kNN with k = 3. Its code is not
in this repository. A split by whole rounds, asked about by the reviewers, was not run.

## Q2: correlated features and kNN

```
Rscript R/knn_correlation_check.R
```

About 1 minute. Writes `data/analysis/knn_check/`:

- `knn_variants.csv`: per map, checkpoint and variant (scaled, pca95, whitened95, en_selected,
  baseline): chosen k, dimensions, CV log-loss, the elastic net's log-loss, the gap.
- `knn_variants_summary.csv`: means over the 9 checkpoints and paired differences with
  Nadeau-Bengio corrected 95 % intervals (columns `vs_scaled*`, `vs_en*`). These are the numbers
  in the Q2 table.

Check built in: the `scaled` variant reproduces the model comparison's kNN exactly
(`ll` equals `part4_knn_ll` in every row).

## Q3: feature families and selection

```
Rscript R/family_selection_check.R
```

A few seconds. Writes `data/analysis/reviewer_checks/`:

- `family_selection.csv`: per map, checkpoint and family: `n` features, `in_objective`,
  `nonzero` (kept by the final spatial elastic net), `gain` (log-loss of target + family minus
  target; negative = helps).
- `family_selection_summary.csv`: means over the 9 checkpoints. `kept` and `gain` are the
  "Kept by EN" and "Δ log-loss" columns of the Q3 table.
