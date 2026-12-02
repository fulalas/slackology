# slackology

Compares Slackware packages with the newest upstream versions known to [Repology](https://repology.org).

## How it works

1. Reads the package list: slackware64-current's `FILE_LIST` (default), a local listing (`-f`), or your installed packages (`-i`).
2. Downloads Repology's data for the Slackware repo once (about 13 requests) and checks every package locally. The data is cached for 24h in `~/.cache/slackology`.
3. Packages in `repologyNames.map` get one request each. Packages outside the Slackware data are shown as `skipped`, unless you pass `-e` (always on with `-p`).

Statuses: `uptodate`, `outdated`, `legacy` (older branch), `newer` (ahead of Repology), `norelease`/`snapshot` (no upstream release to compare), `nottracked`, `skipped`, `failed`.

## Requirements

`bash` 5+, `curl`, `jq`.

## Usage

```bash
./slackology.sh            # check slackware64-current
./slackology.sh -i         # check installed packages
./slackology.sh -p glibc   # check one package
```

See `./slackology.sh -h` for all options.

## Files

| File | Purpose |
|------|---------|
| `slackology.sh` | The script. |
| `repologyNames.map` | Fixes for packages Repology links to the wrong project (e.g. `cairo` → `cairo-graphics-library`). |
