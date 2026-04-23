# mgt.sh — Java Application Orchestrator

## Purpose

`mgt.sh` is a pure-bash orchestrator that launches Java applications (via batch scripts),
optionally waits for each to report a configurable success string in its log, and supports
both local and remote execution over SSH.

## File structure

```
mgt3/
├── mgt.sh                  # main orchestrator
├── orchestrator.conf       # configuration (servers, paths, timeouts)
├── launch_list.txt         # ordered list of scripts to run
└── .state/
    └── launched.log        # global dedup tracker (CMD names only)
```

## `orchestrator.conf` format

```ini
# Local settings
LOCAL_SCRIPTS_DIR=/opt/scripts
LOG_FILE=log.txt
LOG_TIMEOUT=120
DEFAULT_SUCCESS_TEXT=started successfully
SKIP_MISSING_SCRIPT=0        # 0=abort if script not found, 1=skip and continue

# Server: SERV1
SERV1_HOST=192.168.1.10
SERV1_USER=deploy
SERV1_SSH_KEY=/home/user/.ssh/id_rsa
SERV1_SCRIPTS_DIR=/opt/scripts

# Server: SERV2
SERV2_HOST=10.0.0.5
SERV2_USER=appuser
SERV2_SSH_KEY=/home/user/.ssh/id_rsa
SERV2_SCRIPTS_DIR=/apps/scripts
```

## `launch_list.txt` format

Key=value pairs, one entry per line. Comments (`#`) and blank lines are ignored.

```
SERVER=LOCAL,SCRIPT=batch1.sh,WAIT_LOG=1,ABORT_ON_TIMEOUT=1,APP_PATTERN=MyApp,SUCCESS_TEXT=MyApp is ready
SERVER=SERV1,SCRIPT=batch2.sh,WAIT_LOG=1,APP_PATTERN=OrderService
SERVER=SERV2,SCRIPT=batch3.sh
SERVER=SERV1,SCRIPT=ALL,WAIT_LOG=1,ABORT_ON_TIMEOUT=1,APP_PATTERN=DefaultApp
```

| Key                | Default                    | Description                                                  |
|--------------------|----------------------------|--------------------------------------------------------------|
| `SERVER`           | required                   | `LOCAL` or a server alias defined in conf                    |
| `SCRIPT`           | required                   | Script filename or `ALL`                                     |
| `WAIT_LOG`         | `0`                        | `1` = wait for `SUCCESS_TEXT` in the Java log before continuing |
| `ABORT_ON_TIMEOUT` | `0`                        | `1` = abort all remaining entries if this one times out      |
| `APP_PATTERN`      | —                          | grep pattern to identify the Java process (required if `WAIT_LOG=1`) |
| `SUCCESS_TEXT`     | `DEFAULT_SUCCESS_TEXT`     | Per-script override of the log success string                |

## `ALL` behaviour

- Lists all `.sh` scripts in the target server's `SCRIPTS_DIR`
- Skips any script already in `.state/launched.log` — **globally**, regardless of which server ran it
- Processes remaining scripts in alphabetical order
- `WAIT_LOG`, `ABORT_ON_TIMEOUT`, `APP_PATTERN`, `SUCCESS_TEXT` apply to every script launched by `ALL`

## Missing script behaviour (`SKIP_MISSING_SCRIPT`)

Checked before every launch (local `test -f`, or remote `ssh test -f`):

| `SKIP_MISSING_SCRIPT` | Effect |
|---|---|
| `0` (default) | `[ERROR]` + abort orchestrator |
| `1` | `[WARN]` + skip, continue to next entry |

## Log watching logic (when `WAIT_LOG=1`)

1. Launch batch script (locally or via SSH)
2. Record script name in `.state/launched.log`
3. Poll `ps aux | grep java | grep APP_PATTERN` every 2s, up to 15 attempts (30s max), until Java process appears
4. Extract `--logpath` value from the Java process cmdline (`ps -o args=`)
5. `tail -F <logpath>/LOG_FILE | grep -m1 "SUCCESS_TEXT"` wrapped with `timeout LOG_TIMEOUT`
6. On success → `[OK]`; on timeout → `[WARN]` or `[ERROR]+abort` per `ABORT_ON_TIMEOUT`

## Remote execution

All remote operations use `ssh -i SSH_KEY -o BatchMode=yes USER@HOST`:

| Operation | Command |
|---|---|
| Launch script | `ssh ... "nohup bash SCRIPTS_DIR/script >/dev/null 2>&1 &"` |
| Check script exists | `ssh ... "test -f SCRIPTS_DIR/script"` |
| Find Java PID | `ssh ... "ps aux | grep java | grep PATTERN | grep -v grep | awk '{print $2}'"` |
| Extract `--logpath` | `ssh ... "ps -o args= -p PID | grep -oP '(?<=--logpath )\\S+'"` |
| Watch log | `timeout N ssh ... "tail -F logpath/LOG_FILE | grep -m1 'SUCCESS_TEXT'"` |
| List scripts (`ALL`) | `ssh ... "find SCRIPTS_DIR -maxdepth 1 -name '*.sh' -exec basename {} \\; | sort"` |

## Constraints

- 100% bash — no Python
- SSH always key-based (`-i KEY`, `BatchMode=yes`) — no password / sshpass
- All code and output in English
- Colored output: `[OK]` green, `[WARN]` yellow, `[ERROR]` red
- Each log line prefixed with `[SERVER] [script.sh]` for traceability
- `WAIT_LOG` and `ABORT_ON_TIMEOUT` default to `0` when omitted
