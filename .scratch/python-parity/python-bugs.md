
## Ticket 11: `read_rdb` returns shifted or corrupted data for rows it should reject

- **Python:** `dataretrieval/rdb.py`, `read_rdb`, the `pd.read_csv(... names=fields, delimiter="\t")` call at the pinned `main` commit 40407228.
- **Reproduction** (pandas, `read_rdb` logic as written):
  - `"a\tb\n5s\t5s\n1\t2\t3\n"` returns `a=2, b=3` with index `1`. A row with more fields than the header makes pandas take the first field as the index, so every value moves one column left and no error is raised.
  - `"a\tb\n5s\t5s\n1\t2\n# c\t3\n"` returns a data row `a="# c"`, because only the leading comment block is skipped; a `#` line after the header is read as data and turns `a` into text.
  - `'name\tn\n10s\t3n\nLITTLE "X" CREEK\t1\n'` goes through pandas' CSV quoting. A station name with an unbalanced quote swallows the following rows or raises `ParserError: EOF inside string`.
- **Impact:** wrong values in the wrong columns, or rows lost, with no warning. NWIS-style RDB has no quoting and no later comments, so these are rare in the rating files but possible in any RDB.
- **Julia fix:** `_read_rdb` (src/rdb.jl) throws an `ArgumentError` naming the row for a row with more non-empty fields than the header, skips `#` lines and blank lines anywhere, and reads quotes as text.

## Ticket 04: an unresolvable home directory makes the config file a path relative to the working directory

- **Python:** `dataretrieval/_configuration_core.py`, `_default_home_path` (line ~611) at the pinned `main` commit 40407228. Found by reading the code; not run here (the reference checkout's dependencies are not installed).
- **Reproduction:** run in a container with no passwd entry and no `HOME`, so `Path.home()` raises. The function returns `Path("~") / ".dataretrieval" / "config.toml"`, a relative path. `_load_file` then calls `path.stat()` on it, which resolves against the working directory. If that directory holds a directory named `~` (a usual result of a quoted `mkdir "~"` or an unexpanded `~` in a script) with `.dataretrieval/config.toml` inside, that file is read, including any `api_key` in it.
- **Impact:** the wrong configuration file is applied, or a stray file's key is sent. Rare, and it needs a no-home environment plus a stray directory, but the docstring promises the file layer is "inert" in this case.
- **Julia fix:** `_load_file` returns "no file" for any path that starts with `~`. The report still shows the `~/.dataretrieval/config.toml` name, as in Python. `test/config_tests.jl` has a case with a `~` directory in the working directory.

## Ticket 06: `format_datetime` overwrites the caller's time-zone column, so a second call loses every time

- **Python:** `dataretrieval/utils.py`, `format_datetime`, the line `df[tz_field] = df[tz_field].map(tz)` at the pinned `main` commit 40407228. The frame is changed in place and returned.
- **Reproduction:** `df = pd.DataFrame({"d": ["2018-01-24"], "t": ["10:30"], "z": ["EST"]})`, then `format_datetime(df, "d", "t", "z")` twice. The first call returns `2018-01-24 15:30:00+00:00` and leaves `df["z"]` as `"-0500"`. The second call maps `"-0500"` through the table, which has no such key, so `datetime` is `NaT` and it warns "1 incomplete dates found".
- **Impact:** the caller's zone column is silently replaced by offsets. Running a notebook cell twice, or passing a frame to two functions, turns every time into `NaT`. The first result is right, so nothing flags it.
- **Julia fix:** `_format_datetime` (src/time.jl) returns a copy and leaves the caller's columns alone. `test/time_tests.jl` calls it twice on one frame and checks both answers match.
