# vim: set ft=r tw=80 nu ai et ts=2 sw=2:

# fig_effect_sizes_slides.R — the two panels of fig_effect_sizes.pdf as separate slide figures.
# Reads data/analysis/effect_sizes/effect_sizes.csv (written by R/effect_sizes.R) and draws the same
# panels with larger text for a 16:9 slide:
#   reports/figures/fig_effect_sizes_blocks.pdf   (panel a: every block, mean over 0-115 s)
#   reports/figures/fig_effect_sizes_time.pdf     (panel b: four blocks at each checkpoint)
# Run from the project root:  Rscript R/fig_effect_sizes_slides.R
suppressPackageStartupMessages({
  library(dplyr)
  library(ggplot2)
})
root <- Sys.getenv("CS2_ROOT", unset = ".")
fig_dir <- Sys.getenv("CS2_FIG_DIR", unset = file.path(root, "reports/figures"))
effects <- read.csv(
  file.path(root, "data/analysis/effect_sizes/effect_sizes.csv"),
  stringsAsFactors = FALSE
)
checkpoints <- c(0, 15, 30, 45, 60, 75, 90, 105, 115)
sesoi <- 0.005
base <- 11
small <- 9.5 # slide text sizes (pt at the saved size)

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
ll_trans <- scales::pseudo_log_trans(sigma = 0.004, base = 10)
ll_breaks <- c(-0.2, -0.1, -0.05, -0.02, 0, 0.02, 0.05)
ll_breaks_a <- c(-0.2, -0.05, -0.01, 0, 0.01)
ll_lab <- \(x) {
  ifelse(
    x == 0,
    "0",
    gsub("-", "−", format(x, trim = TRUE, drop0trailing = TRUE))
  )
}
slide_theme <- theme_minimal(base_size = base) +
  theme(
    panel.grid.minor = element_blank(),
    legend.position = "top",
    legend.justification = "left",
    axis.text = element_text(size = small, colour = "grey20"),
    legend.text = element_text(size = small),
    strip.text = element_text(size = base, face = "bold"),
    legend.margin = margin(0, 0, 0, 0),
    legend.box.spacing = unit(2, "pt"),
    panel.spacing.x = unit(14, "pt")
  )

# Panel a: every block, mean over the checkpoints at which it varies.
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
    linewidth = 0.3,
    colour = "grey75",
    linetype = 2
  ) +
  geom_vline(xintercept = 0, linewidth = 0.35, colour = "grey40") +
  geom_errorbar(
    aes(xmin = lo, xmax = hi),
    width = 0,
    linewidth = 0.8,
    orientation = "y"
  ) +
  geom_point(size = 2.2) +
  facet_wrap(~map, nrow = 1) +
  scale_colour_manual(values = vcol, name = NULL, drop = FALSE) +
  scale_y_discrete(labels = row_lab) +
  scale_x_continuous(trans = ll_trans, breaks = ll_breaks_a, labels = ll_lab) +
  labs(
    x = "Log-loss with the block minus without, mean over 0–115 s (negative = helps)",
    y = NULL
  ) +
  slide_theme +
  theme(
    panel.grid.major.y = element_blank(),
    axis.line.x = element_line(colour = "grey40", linewidth = 0.3)
  )

# Panel b: four blocks at each checkpoint.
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
# Whiskers = 95 % intervals, points dodged sideways so the whiskers do not overlap (as in the paper).
dodge_b <- position_dodge(width = 7)
pb <- ggplot(fb, aes(t, mean, colour = block)) +
  annotate(
    "rect",
    xmin = -Inf,
    xmax = Inf,
    ymin = -sesoi,
    ymax = sesoi,
    fill = "grey90"
  ) +
  geom_hline(yintercept = 0, linewidth = 0.35, colour = "grey40") +
  geom_errorbar(
    aes(ymin = lo, ymax = hi),
    width = 0,
    linewidth = 0.6,
    alpha = 0.7,
    position = dodge_b
  ) +
  geom_line(linewidth = 0.8, position = dodge_b) +
  geom_point(size = 1.5, position = dodge_b) +
  facet_wrap(~map, nrow = 1) +
  scale_colour_manual(values = kcol, name = NULL) +
  scale_x_continuous(
    breaks = checkpoints,
    labels = ifelse(checkpoints %in% c(0, 30, 60, 90, 115), checkpoints, "")
  ) +
  scale_y_continuous(trans = ll_trans, breaks = ll_breaks, labels = ll_lab) +
  labs(x = "Seconds after freeze end", y = "Log-loss with minus without") +
  slide_theme +
  theme(axis.line = element_line(colour = "grey40", linewidth = 0.3))

ggsave(
  file.path(fig_dir, "fig_effect_sizes_blocks.pdf"),
  pa,
  width = 7.5,
  height = 3.6,
  device = cairo_pdf
)
ggsave(
  file.path(fig_dir, "fig_effect_sizes_time.pdf"),
  pb,
  width = 7.5,
  height = 3.4,
  device = cairo_pdf
)
message(
  "Saved fig_effect_sizes_blocks.pdf and fig_effect_sizes_time.pdf in ",
  fig_dir
)
