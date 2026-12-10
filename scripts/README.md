# Part 2: Bash scripts

Both scripts were run and tested in a Linux sandbox. Run the commands below from the **project root**. First make them executable once: `chmod +x scripts/*.sh`.

Requirements: `bash`, `curl`, `awk`, `ps`, `df` (all standard on Ubuntu and Amazon Linux).

## Task 1: `system-health-monitor.sh`

Checks CPU, memory, disk and processes. Prints each result, writes the same lines with a timestamp to a log file, and raises `[ALERT]` when a value is above its threshold.

| Option | Meaning | Default |
|--------|---------|---------|
| `-c` | CPU threshold % | 80 |
| `-m` | Memory threshold % | 80 |
| `-d` | Disk threshold % | 80 |
| `-p` | Max number of processes | 500 |
| `-P` | Path of the file system to check | `/` |
| `-l` | Log file | `./system-health.log` |
| `-i` | Repeat every N seconds | run once |
| `-n` | Number of runs (with `-i`) | forever |

The same settings can be given as environment variables (`CPU_THRESHOLD=90 ./scripts/system-health-monitor.sh`).

Exit codes: `0` healthy, `1` an alert was raised, `2` error (bad option, unreadable file). This makes it usable from cron or CI.

```bash
./scripts/system-health-monitor.sh                            # one check
./scripts/system-health-monitor.sh -i 10 -n 3                 # three checks, 10 s apart
./scripts/system-health-monitor.sh -m 1                       # force a memory alert for testing
./scripts/system-health-monitor.sh -l /tmp/health.log         # custom log file
cat system-health.log
```

Example output (from a real run):
```
2026-12-10 10:23:41 [OK] CPU usage is 0% (threshold 80%)
2026-12-10 10:23:41 [OK] Memory usage is 4% (threshold 80%)
2026-12-10 10:23:41 [OK] Disk usage (/) is 17% (threshold 80%)
2026-12-10 10:23:41 [OK] Running processes is 74 (threshold 500)
2026-12-10 10:23:41 [SUMMARY] System healthy
```
I also ran it with 8 CPU-burning `yes` processes and it reported `[ALERT] CPU usage is 100%, above the threshold of 80%` and exit code 1.

### How it works, line by line (by section)
- `set -u -o pipefail`: stop on use of an undefined variable and make a pipeline fail if any part fails.
- Settings block: `${CPU_THRESHOLD:-80}` means "use the variable if set, otherwise 80".
- `getopts`: reads the `-c -m ...` options. `usage()` prints help.
- `log()`: builds `timestamp [LEVEL] message`, prints it and appends it to `$LOG_FILE`.
- Validation: thresholds must be whole numbers, `/proc` files must be readable, the disk path must exist, the log file must be writable. Otherwise it prints an error and exits with code 2.
- `get_cpu_usage`: reads the first line of `/proc/stat` (cumulative CPU time counters) twice, one second apart. Usage = (busy time difference) / (total time difference) x 100. A single reading would only give the average since boot.
- `get_mem_usage`: `(MemTotal - MemAvailable) / MemTotal` from `/proc/meminfo`. `MemAvailable` is used because Linux fills "free" memory with cache that can be released.
- `get_disk_usage`: `df -P` prints one line per file system; `awk` takes the `Use%` column and removes the `%`.
- `get_proc_count`: counts lines from `ps -e`.
- `check_metric`: compares a value with its threshold, logs `ALERT` or `OK`, and counts alerts.
- `run_check`: runs all checks, also lists zombie processes and the top 5 CPU users, then returns 0 or 1.
- Main: with no `-i` it runs once; otherwise it loops, sleeping between runs, and exits with the worst result. `trap` makes Ctrl+C exit cleanly.

Run it every 5 minutes with cron: `crontab -e`, then add  
`*/5 * * * * /full/path/scripts/system-health-monitor.sh -l /var/log/system-health.log`

## Task 2: `application-health-checker.sh`

Checks a URL, decides UP or DOWN from the HTTP status code, measures response time and logs each result.

| Option | Meaning | Default |
|--------|---------|---------|
| `-u` | URL (required, `http://` or `https://`) | - |
| `-i` | Seconds between checks | check once |
| `-n` | Number of checks, 0 = forever | 1 (forever if `-i` is given alone) |
| `-t` | Timeout in seconds | 10 |
| `-l` | Log file | `./app-health.log` |
| `-e` | Status codes that count as UP (`200,301` or `2xx`) | `2xx,3xx` |
| `-k` | Accept self-signed TLS certificates | off |

UP means the status code is in the expected list. DOWN means any other code, timeout, refused connection, DNS error or TLS error, each with a plain-English reason. Exit code `0` if all checks were UP, `1` if any was DOWN, `2` for wrong usage.

### Testing examples (all of these were run)
Start something to test against, for example Wisecow in Docker (`docker run -d -p 8080:4499 wisecow:local`), then:
```bash
./scripts/application-health-checker.sh -u http://localhost:8080
# 2026-12-10 10:24:00 | UP | http://localhost:8080 | HTTP 200 | 13ms | status 200 is healthy

./scripts/application-health-checker.sh -u http://localhost:8080 -i 5 -n 3      # repeated checks
./scripts/application-health-checker.sh -u https://wisecow.local -k             # self-signed HTTPS

# Failure cases
./scripts/application-health-checker.sh -u http://localhost:9                   # connection refused
./scripts/application-health-checker.sh -u http://no-such-host.invalid          # DNS failure
./scripts/application-health-checker.sh -u http://localhost:8081/missing        # 404 => DOWN (python3 -m http.server 8081)
./scripts/application-health-checker.sh -u http://localhost:8081/missing -e 404 # 404 treated as UP
./scripts/application-health-checker.sh -u http://localhost:8082 -t 2           # timeout after 2 s on a slow server
cat app-health.log
```

### How it works
- `curl -s -o /dev/null -w '%{http_code} %{time_total}'` throws the body away and prints only the status code and total time in seconds. `--max-time` limits the whole request.
- If `curl` itself fails (exit code not 0), the status is DOWN, and `curl_reason` translates codes such as 6 (DNS), 7 (refused), 28 (timeout), 35/60 (TLS).
- `is_expected` supports exact codes and classes like `2xx`.
- The time is converted to milliseconds with `awk`.
- A loop repeats checks with `sleep`; at the end it prints a summary.

Note: Wisecow answers one request at a time, so do not run checks every fraction of a second against it; 5 seconds or more is fine.
