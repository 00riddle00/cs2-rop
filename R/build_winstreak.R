# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# =============================================================================
# build_winstreak.R — win-streak variables for every round
#
# Replaces winstreaks.R. Same streak logic, but vectorised (no loops, no row offsets, so it
# does not depend on the row order of rounds.parquet), and it adds the variables that can be
# used as predictors: the streak *before* the round, seen from the two sides of that round.
#
# Writes (the original files are not touched):
#   data/analysis/rounds_winstreak.parquet / .csv                 rounds + streak columns
#   data/analysis/round_states_enriched_winstreak.parquet / .csv  round states + streak columns
#   data/analysis/winstreaks_winstreak.csv                        the old winstreaks.csv columns
#                                                                 + the new ones
#
# Run from anywhere in the repository:   Rscript R/build_winstreak.R
# Held-out test games (data/analysis_test/rounds_test.parquet -> rounds_winstreak_test.*):
#                                        Rscript R/build_winstreak.R --suffix=_test
# The _winstreak notebooks run it automatically when its outputs are missing.
#
# Columns
#   ct_streak, t_streak            rounds in a row won by the team that is CT (T) in this round,
#                                  counted up to the previous round. 0 if that team lost the
#                                  previous round and 0 in round 1. At most one of the two is > 0.
#   ct_streak_half, t_streak_half  the same, counted only within the current half (0 in the first
#                                  round of every half, i.e. after each side switch; halves are
#                                  detected from the side switch, so overtime halves work too).
#   streak_diff                    ct_streak - t_streak: > 0 the CT team is on a run, < 0 the T team.
#   t_start_streak, ct_start_streak  the columns of the old winstreaks.csv: the streak of the team
#                                  that *started* the match as T (CT) *including* this round's result.
#                                  Kept only to reproduce the old file. They contain the round's own
#                                  outcome, so they must never be used to predict that round.
# =============================================================================
suppressPackageStartupMessages({
  library(arrow)
  library(dplyr)
})

# Repository root: the notebooks pass project_dir; otherwise here::here() (finds cs2-rop.Rproj
# from any folder of the repository), else the working directory or its parent.
ws_root <- if (
  exists("project_dir") && dir.exists(file.path(project_dir, "data/analysis"))
) {
  project_dir
} else if (
  requireNamespace("here", quietly = TRUE) &&
    dir.exists(file.path(here::here(), "data/analysis"))
) {
  here::here()
} else if (dir.exists("data/analysis")) {
  "."
} else if (dir.exists("../data/analysis")) {
  ".."
} else {
  stop(
    "Run build_winstreak.R from inside the repository (data/analysis/ not found).",
    call. = FALSE
  )
}
# Optional suffix for a separate data set, e.g. the held-out test games ("_test"): reads
# data/analysis<suffix>/rounds<suffix>.parquet and writes data/analysis<suffix>/rounds_winstreak<suffix>.*
# (and the other outputs with the same suffix), leaving the training files untouched.
# Set it with   Rscript R/build_winstreak.R --suffix=_test   (or the environment variable
# CS2_SUFFIX=_test, or a variable ws_suffix in the calling environment).
ws_suffix <- local({
  arg <- grep("^--suffix=", commandArgs(trailingOnly = TRUE), value = TRUE)
  if (length(arg)) {
    sub("^--suffix=", "", arg[1])
  } else if (exists("ws_suffix", inherits = TRUE)) {
    get("ws_suffix", inherits = TRUE)
  } else {
    Sys.getenv("CS2_SUFFIX", "")
  }
})
ws_dir <- file.path(ws_root, paste0("data/analysis", ws_suffix))
if (!dir.exists(ws_dir)) {
  stop(ws_dir, " not found (suffix '", ws_suffix, "').", call. = FALSE)
}
# ws_path("rounds", ".parquet") -> data/analysis<suffix>/rounds<suffix>.parquet
ws_path <- function(stem, ext) file.path(ws_dir, paste0(stem, ws_suffix, ext))

# Streak variables for a rounds table (one row per round; needs match_id, round_num, ct_team,
# t_team, winner_team). Returns match_id, round_num and the streak columns.
add_winstreaks <- function(rounds) {
  rounds |>
    select(match_id, round_num, ct_team, t_team, winner_team) |>
    arrange(match_id, round_num) |>
    group_by(match_id) |>
    mutate(
      # a "run" is a maximal block of consecutive rounds won by the same team
      new_run = row_number() == 1 |
        coalesce(winner_team != lag(winner_team), TRUE),
      run = cumsum(new_run),
      # a "half" starts whenever the teams switch sides
      half = cumsum(
        row_number() == 1 | coalesce(ct_team != lag(ct_team), TRUE)
      ),
      new_run_half = new_run | half != lag(half, default = 0L),
      run_half = cumsum(new_run_half)
    ) |>
    group_by(match_id, run) |>
    mutate(streak_after = row_number()) |> # streak of this round's winner, incl. this round
    group_by(match_id, run_half) |>
    mutate(streak_after_half = row_number()) |>
    group_by(match_id) |>
    mutate(
      prev_winner = lag(winner_team),
      prev_streak = lag(streak_after, default = 0L),
      ct_streak = ifelse(
        coalesce(prev_winner == ct_team, FALSE),
        prev_streak,
        0L
      ),
      t_streak = ifelse(
        coalesce(prev_winner == t_team, FALSE),
        prev_streak,
        0L
      ),
      streak_diff = ct_streak - t_streak,
      start_t_team = first(t_team),
      t_start_streak = ifelse(winner_team == start_t_team, streak_after, 0L),
      ct_start_streak = ifelse(winner_team != start_t_team, streak_after, 0L)
    ) |>
    group_by(match_id, half) |>
    mutate(
      prev_winner_h = lag(winner_team),
      prev_streak_h = lag(streak_after_half, default = 0L),
      ct_streak_half = ifelse(
        coalesce(prev_winner_h == ct_team, FALSE),
        prev_streak_h,
        0L
      ),
      t_streak_half = ifelse(
        coalesce(prev_winner_h == t_team, FALSE),
        prev_streak_h,
        0L
      )
    ) |>
    ungroup() |>
    transmute(
      match_id,
      round_num,
      ct_streak,
      t_streak,
      streak_diff,
      ct_streak_half,
      t_streak_half,
      t_start_streak,
      ct_start_streak
    ) |>
    mutate(across(-c(match_id, round_num), as.integer))
}

write_csv_fast <- function(df, file) {
  if (requireNamespace("readr", quietly = TRUE)) {
    readr::write_csv(df, file)
  } else {
    utils::write.csv(df, file, row.names = FALSE)
  }
}

rounds <- read_parquet(ws_path("rounds", ".parquet"), mmap = FALSE) |>
  as_tibble()
streaks <- add_winstreaks(rounds)
predictor_cols <- c(
  "ct_streak",
  "t_streak",
  "streak_diff",
  "ct_streak_half",
  "t_streak_half"
)

# rounds + streaks (the predictor columns only)
rounds_ws <- rounds |>
  select(-any_of(predictor_cols)) |>
  left_join(
    streaks |> select(match_id, round_num, all_of(predictor_cols)),
    by = c("match_id", "round_num")
  )
stopifnot(nrow(rounds_ws) == nrow(rounds), !anyNA(rounds_ws$ct_streak))
write_parquet(rounds_ws, ws_path("rounds_winstreak", ".parquet"))
write_csv_fast(rounds_ws, ws_path("rounds_winstreak", ".csv"))

# round states (enriched) + streaks: every snapshot of a round gets that round's values
rse_file <- ws_path("round_states_enriched", ".parquet")
if (file.exists(rse_file)) {
  rse <- read_parquet(rse_file, mmap = FALSE) |> as_tibble()
  rse_ws <- rse |>
    select(-any_of(predictor_cols)) |>
    left_join(
      streaks |> select(match_id, round_num, all_of(predictor_cols)),
      by = c("match_id", "round_num")
    )
  stopifnot(nrow(rse_ws) == nrow(rse))
  write_parquet(rse_ws, ws_path("round_states_enriched_winstreak", ".parquet"))
  write_csv_fast(rse_ws, ws_path("round_states_enriched_winstreak", ".csv"))
}

# The old winstreaks.csv layout, with the new columns added.
write_csv_fast(
  rounds |>
    select(match_id, round_num, ct_team, t_team) |>
    left_join(streaks, by = c("match_id", "round_num")),
  ws_path("winstreaks_winstreak", ".csv")
)

message(
  "Win streaks written for ",
  nrow(rounds),
  " rounds in ",
  n_distinct(rounds$match_id),
  " matches (",
  basename(ws_dir),
  "/*_winstreak",
  ws_suffix,
  ".*)"
)
