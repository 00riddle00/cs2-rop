# Test-set extraction: step 1 complete (2026-12-09)

Step 1 (extract Mirage/Dust2 demos from the .rar archives as <name>_test.dem): DONE, 42 of 42
(21 Mirage, 21 Dust2; sizes checked against the archives; list in done_demos.txt).
Step 2 (awpy parse -> data/processed_test/) and step 3 (analysis tables -> data/analysis_test/,
*_test filenames): not started.

Resume step 1 (repeat until it prints DONE; each run stops itself after ~135 s):
  uv venv ~/venv-rar --python 3.13 && uv pip install --python ~/venv-rar/bin/python unrar-cffi
  ~/venv-rar/bin/python demos/testdemos/.work/extract_test_demos.py 135
  (the script reads archives from ~/mnt/cs2-rop/demos/testdemos; on Windows change 'src' to the repo path)

Step 2:  uv run python -B scripts/extract_awpy.py --input demos/testdemos --output data/processed_test
Step 3:  uv run python -B scripts/build_analysis_tables.py --input data/processed_test --output data/analysis_test
         then rename rounds.* / round_states.* / processed_summary.csv with a _test suffix.
