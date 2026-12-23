# 17: Spike: choose a Parquet reader

**What to build:** The maintainer has a recommendation, backed by measurements, for the package that reads the USGS daily and continuous Parquet files.

**Blocked by:** 01 (Offline test harness and parity manifest)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Parquet2, Parquet and DuckDB are each tried on real daily, continuous current and continuous historical files.
- [ ] For each: whether it reads the files, whether types and times are right, time, memory, install size, and whether rows can be filtered while reading.
- [ ] Row counts and values agree with a second reader.
- [ ] The write-up recommends one, says whether it should be a package extension, and is approved by the maintainer before ticket 18 starts.

## Notes

Needs a decision from the maintainer. Throwaway code: merge the write-up, not the prototype. Prefer an extension, since Python also makes this dependency optional.
