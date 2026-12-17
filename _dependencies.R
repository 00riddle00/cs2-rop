# Packages the project needs that renv's code scan cannot detect, so that
# renv::snapshot() keeps them in renv.lock. Not meant to be run.
library(glmnet)  # used through caret (method = "glmnet")
library(here)    # repo-relative paths (planned)
library(lintr)   # make rlint
library(pROC)    # used by caret for ROC AUC
library(styler)  # make rlint
