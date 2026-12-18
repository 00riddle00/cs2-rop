# vim: set ft=make tw=99 nu noet ts=8 sw=8:
# =============================================================================
# CS2-ROP -- Makefile
#
# Prerequisites:
#   All platforms: uv
#   Linux/macOS:   GNU Make and standard Unix utilities (including find and unzip)
#   Windows:       GNU Make and Unix utilities via MSYS2, Git Bash, or WSL
#
# Optional development tools:
#   Python:      ruff and black (installed via uv)
#   Shell:       shellcheck and shfmt
#   R:           lintr and styler (installed via renv)
#   LaTeX:       latexmk and a LaTeX distribution (including pdflatex, BibTeX and Biber)
#   Analysis:    R 4.6.1 or 4.6.2 (packages via renv); EDA also needs Quarto and pdflatex
# =============================================================================

# --- Configuration ------------------------------------------------------------
# Demo paths are relative to the repository root.
RAW_DIR := data/raw
SPLIT_DIR := data/raw_split
SPLIT_MATCH := falcons-vs-natus-vincere-m3-mirage

DUST2_DEMO := $(RAW_DIR)/mouz-vs-spirit-m1-dust2.dem
MIRAGE_DEMO := $(RAW_DIR)/mouz-vs-spirit-m2-mirage.dem
PARSE_FLAGS = $(if $(filter 1,$(FORCE)),--force,)

RSCRIPT := Rscript
LATEXMK := latexmk
REPORT_DIR := reports
REPORT_TEX := $(REPORT_DIR)/data_mining_report.tex
REPORT_PDF := $(REPORT_DIR)/data_mining_report.pdf
PRESENTATION_TEX := $(REPORT_DIR)/data_mining_presentation.tex
PRESENTATION_PDF := $(REPORT_DIR)/data_mining_presentation.pdf
REVIEW_TEX := $(REPORT_DIR)/Peer_Review_of_G16_by_G1.tex
REVIEW_PDF := $(REPORT_DIR)/Peer_Review_of_G16_by_G1.pdf
NOTES_TEX := $(REPORT_DIR)/data_mining_presentation_speaker_notes.tex
NOTES_PDF := $(REPORT_DIR)/data_mining_presentation_speaker_notes.pdf
LATEX_TEX := $(REPORT_TEX) $(PRESENTATION_TEX) $(REVIEW_TEX) $(NOTES_TEX)
LATEX_PDF := $(REPORT_PDF) $(PRESENTATION_PDF) $(REVIEW_PDF) $(NOTES_PDF)
LATEXMK_FLAGS := -pdf -cd -interaction=nonstopmode -halt-on-error
LATEXMK_CLEAN := -bibtex -e '$$clean_ext .= " nav snm vrb"'

# Load environment variables from .env file if it exists
ifneq (,$(wildcard .env))
    include .env
    export
endif

# --- Phony targets --------------------------------------------------------------
.PHONY: all help setup setup-r snapshot-r prune-r download-demos
.PHONY: analysis eda check-eda
.PHONY: parse parse-all parse-dust2 parse-mirage
.PHONY: pylint shlint rlint lint
.PHONY: overleaf-import report presentation speaker-notes review latex clean-report
.PHONY: clean-report-aux
.PHONY: clean check-env smoke-test

# --- Default ------------------------------------------------------------------
.DEFAULT_GOAL := help

all: setup parse
	@echo ""
	@echo "=== Full pipeline complete. ==="

help:
	@echo ""
	@echo "  make all                      Run setup and extract missing baseline matches"
	@echo "  make setup                    Install Python dependencies"
	@echo "  make setup-r                  Restore R packages and check Zstandard support"
	@echo "  make snapshot-r               Record the R packages in renv.lock"
	@echo "  make prune-r                  Sync the R packages with renv.lock, removing"
	@echo "                                unrecorded ones"
	@echo "  make download-demos           Download and verify all manifest demos"
	@echo "  make parse                    Extract baseline demos, skipping existing matches"
	@echo "  make parse-all                Extract missing normal matches,"
	@echo "                                then the split match"
	@echo "                                  Add FORCE=1 to re-extract existing matches"
	@echo "  make parse-dust2              Parse the Dust2 demo"
	@echo "  make parse-mirage             Parse the Mirage demo"
	@echo "  make analysis                 Rebuild the analysis tables in data/analysis/"
	@echo "  make eda                      Write EDA figures and render Quarto PDFs"
	@echo "  make check-eda                Verify Quarto and LaTeX availability"
	@echo "  make pylint                   Lint & format Python code"
	@echo "  make shlint                   Lint & format shell scripts"
	@echo "  make rlint                    Lint & format R code"
	@echo "  make lint                     Run pylint, shlint & rlint"
	@echo "  make check-env                Verify Python environment and baseline datasets"
	@echo "  make smoke-test               Verify demos and compare parser output"
	@echo "  make overleaf-import ZIP=...  Replace reports/ with an Overleaf export,"
	@echo "                                keeping the PDFs"
	@echo "  make report                   Compile the LaTeX report"
	@echo "  make presentation             Compile the Beamer presentation"
	@echo "  make speaker-notes            Compile the speaker notes of the presentation"
	@echo "  make review                   Compile the peer review of group 16"
	@echo "  make latex                    Compile the report, the presentation, its speaker"
	@echo "                                notes and the review"
	@echo "  make clean-report-aux         Remove LaTeX temporary files, keeping the PDFs"
	@echo "  make clean-report             Remove all generated LaTeX files, including the PDFs"
	@echo "  make clean                    Remove generated caches and LaTeX temporary files"
	@echo "  make help                     Show this message"
	@echo ""

# --- Setup -------------------------------------------------------------------
setup:
	@echo "==> Setting up Python environment"
	uv sync --locked

setup-r:
	@echo "==> Restoring R packages with renv"
	$(RSCRIPT) -e "renv::restore(prompt = FALSE)"
	@echo "==> Checking Arrow Zstandard support"
	$(RSCRIPT) \
		-e 'zstd <- arrow::codec_is_available("zstd")' \
		-e 'if (!zstd) stop("Arrow lacks Zstandard support; see README.md")'

# Each Rscript call is a fresh R session, so status() reads the new renv.lock.
snapshot-r:
	@echo "==> Recording R packages in renv.lock"
	$(RSCRIPT) -e 'renv::snapshot(prompt = FALSE)'
	$(RSCRIPT) -e 'renv::status()'

# renv never prompts under Rscript, so the confirmation is asked here.
prune-r:
	@echo "==> Project library compared with renv.lock"
	@$(RSCRIPT) -e 'renv::status()'
	@printf 'Remove the packages not in renv.lock? [y/N] '; read ans; \
		[ "$$ans" = y ] || { echo "Aborted."; exit 1; }
	$(RSCRIPT) -e 'renv::restore(clean = TRUE, prompt = FALSE)'

download-demos:
	uv run --no-sync python -B scripts/download_demos.py

# --- Demo parsing -------------------------------------------------------------
# Match folders contain 17 Parquet tables in data/processed/.
# Existing matches, including the split match, are skipped unless FORCE=1.

parse:
	uv run --no-sync python -B scripts/extract_awpy.py \
		--input "$(DUST2_DEMO)" \
		--output data/processed \
		$(PARSE_FLAGS)
	uv run --no-sync python -B scripts/extract_awpy.py \
		--input "$(MIRAGE_DEMO)" \
		--output data/processed \
		$(PARSE_FLAGS)

parse-all:
	uv run --no-sync python -B scripts/extract_awpy.py \
		--input "$(RAW_DIR)" \
		--output data/processed \
		$(PARSE_FLAGS)
	uv run --no-sync python -B scripts/recover_split_match.py \
		--p1 "$(SPLIT_DIR)/$(SPLIT_MATCH)-p1.dem" \
		--p2 "$(SPLIT_DIR)/$(SPLIT_MATCH)-p2.dem" \
		--output data/processed \
		$(PARSE_FLAGS)

parse-dust2:
	uv run --no-sync python -B scripts/extract_awpy.py \
		--input "$(DUST2_DEMO)" \
		--output data/processed \
		$(PARSE_FLAGS)

parse-mirage:
	uv run --no-sync python -B scripts/extract_awpy.py \
		--input "$(MIRAGE_DEMO)" \
		--output data/processed \
		$(PARSE_FLAGS)

# --- Analysis -------------------------------------------------------------------
# Analysis tables are built in Python from data/processed/; EDA figures in R.

analysis:
	uv run --no-sync python -B scripts/build_analysis_tables.py

# Quarto can manage TinyTeX outside PATH; consult its JSON diagnostics if needed.
check-eda:
	@command -v quarto >/dev/null 2>&1 || { \
		echo "Error: Quarto is not on PATH. See README.md." >&2; \
		exit 1; \
	}
	@if ! pdflatex --version >/dev/null 2>&1; then \
		check_file=$$(mktemp) || exit 1; \
		trap 'rm -f "$${check_file}"' 0; \
		quarto check install --output "$${check_file}" && \
		$(RSCRIPT) \
			-e 'p <- jsonlite::fromJSON(commandArgs(TRUE)[1])$$latex$$path' \
			-e 'stopifnot(is.character(p), length(p) == 1L, !is.na(p), nzchar(p))' \
			-e 'engine <- "pdflatex"' \
			-e 'if (.Platform$$OS.type == "windows") engine <- "pdflatex.exe"' \
			-e 'exe <- file.path(p, engine)' \
			-e 'status <- system2(exe, "--version", stdout = FALSE, stderr = FALSE)' \
			-e 'stopifnot(status == 0L)' \
			"$${check_file}" || { \
				echo "Error: no working pdflatex; see README.md." >&2; \
				exit 1; \
			}; \
	fi
	@echo "Quarto and LaTeX: OK"

eda: check-eda
	$(RSCRIPT) R/winstreaks.R
	$(RSCRIPT) R/eda_figures.R
# --- Quarto reports (run from repo root; PDFs moved to reports/eda/) ---
	quarto render R/round_states_qmd_1.qmd --execute-dir .
	quarto render R/cs2_combined_analysis_final.qmd --execute-dir .
	mkdir -p reports/eda
	mv R/round_states_qmd_1.pdf R/cs2_combined_analysis_final.pdf reports/eda/
# ----------------

# --- Lint & format Python -----------------------------------------------------
pylint:
	@echo "==> Linting & formatting Python code"
	@uv run ruff check --select I --fix .
	@uv run black --line-length=88 --preview --enable-unstable-feature=string_processing .
	@uv run ruff check . --fix

# --- Lint & format shell scripts ----------------------------------------------
shlint:
	@echo "==> Linting & formatting shell scripts"
	@find . \( -path './.venv' -o -path './.git' \) -prune -o \
		-type f -name '*.sh' -exec shellcheck {} +
	@find . \( -path './.venv' -o -path './.git' \) -prune -o \
		-type f -name '*.sh' \
		-exec shfmt -ln=bash -s -i 2 -bn -ci -sr -w {} +

# --- Lint & format R code -----------------------------------------------------
# lintr's settings and excluded folders are in .lintr; styler excludes the same
# folders.
rlint:
	@echo "==> Linting & formatting R code"
	@$(RSCRIPT) -e 'styler::style_dir(".", filetype = c("R", "Rmd", "qmd"),' \
		-e '  exclude_dirs = c("renv", "data", "notebooks"))'
	@$(RSCRIPT) -e 'lintr::lint_dir(".", pattern = "(?i)[.](r|rmd|qmd)$$")'

# --- Grouped dev tasks ---------------------------------------------------------
check-env:
	uv run --no-sync python -B scripts/verify.py check-env

smoke-test:
	uv run --no-sync python -B scripts/verify.py smoke-test

# Lint and also format (!) all supported languages (modifies files).
lint: pylint shlint rlint
	@echo "==> Linting and formatting complete"

# --- Overleaf import ----------------------------------------------------------
# The report is written in Overleaf. Its Git sync needs a paid plan, so the
# sources are pulled in from a zip export (Menu > Download > Source). Files
# deleted in Overleaf are deleted here too; the compiled PDFs are kept.
overleaf-import:
	@test -n "$(ZIP)" || { echo "Usage: make overleaf-import ZIP=path/to/export.zip"; exit 1; }
	@test -f "$(ZIP)" || { echo "No such file: $(ZIP)"; exit 1; }
	@echo "==> Importing $(ZIP) into $(REPORT_DIR)/"
	mkdir -p $(REPORT_DIR)
	find $(REPORT_DIR) -mindepth 1 $(foreach f,$(LATEX_PDF),! -name '$(notdir $(f))') -delete
	unzip -q -o "$(ZIP)" -d $(REPORT_DIR)
	@echo "==> Imported. Review the changes with: git status $(REPORT_DIR)"

# --- LaTeX documents ---------------------------------------------------------
# Compile a LaTeX document: $(1) is the source, $(2) the document's name and $(3) the PDF. A
# document whose source is still empty is skipped with a note, so make latex builds the others.
define latexmk-build
	@if [ -s $(1) ]; then \
		echo "$(LATEXMK) $(LATEXMK_FLAGS) $(1)"; \
		$(LATEXMK) $(LATEXMK_FLAGS) $(1) && echo "==> $(2) compiled: $(3)"; \
	else \
		echo "==> $(2) skipped: $(1) is empty"; \
	fi
endef

report:
	$(call latexmk-build,$(REPORT_TEX),Report,$(REPORT_PDF))

presentation:
	$(call latexmk-build,$(PRESENTATION_TEX),Presentation,$(PRESENTATION_PDF))

speaker-notes:
	$(call latexmk-build,$(NOTES_TEX),Speaker notes,$(NOTES_PDF))

review:
	$(call latexmk-build,$(REVIEW_TEX),Peer review,$(REVIEW_PDF))

latex: report presentation speaker-notes review

# -bibtex also removes .bbl files; Beamer adds .nav, .snm and .vrb files.
clean-report-aux:
	$(LATEXMK) -c -cd $(LATEXMK_CLEAN) $(wildcard $(LATEX_TEX))

clean-report:
	$(LATEXMK) -C -cd $(LATEXMK_CLEAN) $(wildcard $(LATEX_TEX))

# --- Clean -------------------------------------------------------------------
# Remove disposable caches and LaTeX temporary files without deleting environments, datasets, or
# the LaTeX PDFs.
clean: clean-report-aux
	@echo "==> Cleaning generated caches"
	@find . \( -name .git -o -name .venv \) -prune -o \
		-type d \( \
			-name __pycache__ -o \
			-name .pytest_cache -o \
			-name .mypy_cache -o \
			-name .ruff_cache -o \
			-name .ipynb_checkpoints \
		\) -prune -exec rm -rf -- {} +
	@rm -rf htmlcov .coverage .coverage.*
	@echo "==> Cleanup complete"
