# Activate the project-specific R environment.
source("renv/activate.R")

# Keep interactive command history local to the project.
if (interactive()) {
  local({
    history_file <- file.path(getwd(), ".Rhistory")
    Sys.setenv(R_HISTFILE = history_file)

    # RStudio manages history through its project settings.
    if (Sys.getenv("RSTUDIO") != "1") {
      if (file.exists(history_file)) {
        try(utils::loadhistory(history_file), silent = TRUE)
      }

      assign(".Last", function() {
        try(utils::savehistory(history_file), silent = TRUE)
      }, envir = .GlobalEnv)
    }
  })
}
