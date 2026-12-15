#!/bin/sh
# tests/run.sh -- run restic-job and the rpcd backend against a real restic, in a scratch dir.
#
#   ./tests/run.sh            run every test
#   WORK=/path ./tests/run.sh run in a different scratch directory (default $TMPDIR or /tmp)
#   KEEP=1 ./tests/run.sh     do not delete the scratch directory afterwards
#
# This runs the SHIPPED files, not copies with the assertions rewritten. Exactly two constants
# are substituted in the copy of root/usr/sbin/restic-job, because they only exist on OpenWrt:
#
#   `. /lib/functions.sh`     -> a stub library implementing config_get/config_list_foreach/...
#                                over an /etc/config-style file (no uci on a development host)
#   `LOG_DIR=/var/log/restic` -> $WORK/log (an unprivileged user cannot create /var/log/restic)
#
# The harness asserts that those are the ONLY differences, so a future change to the runner
# cannot quietly drift away from what is tested. Everything else -- restic calls, state files,
# exit codes, notify/pre_command, umask -- is the real code against the real restic.
#
# Requires: restic, python3, sh. shellcheck is used when installed.
#
# shellcheck disable=SC2329
# The rc.common hooks the tests stub (running/start/stop/enable/disable) and the callbacks the
# init script's functions pass around are called by sourced code, not from a literal call site.
set -eu

SRC=$(cd "$(dirname "$0")/.." && pwd)
# Default under TMPDIR when one is set: a harness that points TMPDIR inside a per-run root
# then gets the scratch directory there, and two runs cannot collide in a shared /tmp.
WORK=${WORK:-${TMPDIR:-/tmp}/luci-app-restic-test}
KEEP=${KEEP:-0}

rm -rf "$WORK"
mkdir -p "$WORK/bin" "$WORK/lib" "$WORK/log" "$WORK/cases"
T=$WORK
PATH="$T/bin:$PATH"
export PATH

RESTIC_TEST_LIB=$T/lib/functions.sh
RESTIC_TEST_CONFIG=$T/config
RESTIC_TEST_SYSLOG=$T/syslog
export RESTIC_TEST_LIB RESTIC_TEST_CONFIG RESTIC_TEST_SYSLOG

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'ok    %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*"; }
is() { # label expected actual
	if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected [$2], got [$3])"; fi
}
has() { # label haystack needle
	case $2 in *"$3"*) pass "$1" ;; *) fail "$1 (no [$3] in [$2])" ;; esac
}
not_has() { # label haystack needle
	case $2 in *"$3"*) fail "$1 (found [$3] in [$2])" ;; *) pass "$1" ;; esac
}
file_has() { # label file needle
	if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1 (no [$3] in ${2#"$SRC"/})"; fi
}

# ---- stubs ---------------------------------------------------------------------------------

cat > "$RESTIC_TEST_LIB" <<'STUB'
# Minimal stand-in for OpenWrt's /lib/functions.sh -- only the calls restic-job makes.
_config_rows() { # section option
	awk -v s="$1" -v o="$2" '
		/^[ \t]*config[ \t]/ { name=$3; gsub(/[\047"]/, "", name); sec=name; next }
		$1 == "option" || $1 == "list" {
			if (sec != s || $2 != o) next
			line = $0
			sub(/^[ \t]*(option|list)[ \t]+[^ \t]+[ \t]+/, "", line)
			gsub(/^[\047"]|[\047"]$/, "", line)
			print line
		}
	' "$RESTIC_TEST_CONFIG"
}
_config_sections() { # type
	awk -v t="$1" '
		/^[ \t]*config[ \t]/ { name=$3; gsub(/[\047"]/, "", name); if ($2 == t) print name }
	' "$RESTIC_TEST_CONFIG"
}
_config_type() { # section
	awk -v n="$1" '
		/^[ \t]*config[ \t]/ { name=$3; gsub(/[\047"]/, "", name); if (name == n) print $2 }
	' "$RESTIC_TEST_CONFIG" | head -1
}
config_load() { :; }
config_get() {
	_cg_var=$1 _cg_sec=$2 _cg_opt=$3 _cg_def=${4-}
	_cg_val=$(_config_rows "$_cg_sec" "$_cg_opt" | head -1)
	[ -n "$_cg_val" ] || _cg_val=$_cg_def
	eval "$_cg_var=\$_cg_val"
}
config_get_bool() {
	config_get "$@"
	eval "_cgb_val=\$$1"
	case $_cgb_val in
		1|on|true|yes|enabled) eval "$1=1" ;;
		*) eval "$1=0" ;;
	esac
}
config_list_foreach() {
	_clf_sec=$1 _clf_opt=$2 _clf_fn=$3
	_clf_vals=$(_config_rows "$_clf_sec" "$_clf_opt")
	_clf_ifs=$IFS
	IFS='
'
	for _clf_v in $_clf_vals; do
		IFS=$_clf_ifs
		"$_clf_fn" "$_clf_v"
		IFS='
'
	done
	IFS=$_clf_ifs
}
config_foreach() {
	_cf_fn=$1 _cf_type=$2
	for _cf_s in $(_config_sections "$_cf_type"); do "$_cf_fn" "$_cf_s"; done
}
STUB

cat > "$T/bin/uci" <<'STUB'
#!/bin/sh
# Just enough of `uci -q get` for restic-job and luci.restic.
key=""
while [ $# -gt 0 ]; do
	case $1 in
		-q) shift ;;
		get) shift; key=${1:-}; shift ;;
		*) shift ;;
	esac
done
[ -n "$key" ] || exit 1
. "$RESTIC_TEST_LIB"
pkg=${key%%.*}
rest=${key#*.}
[ "$pkg" = restic ] || exit 1
case $rest in
	*.*)
		sec=${rest%%.*}
		opt=${rest#*.}
		v=$(_config_rows "$sec" "$opt" | head -1)
		[ -n "$v" ] || exit 1
		printf '%s\n' "$v"
		;;
	*)
		_config_type "$rest"
		;;
esac
STUB

cat > "$T/bin/logger" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$RESTIC_TEST_SYSLOG"
STUB

# Just enough of OpenWrt's jsonfilter for the tests: -i FILE or stdin, -e '@' or '@.key' (one
# level, which is all the rpcd script asks for). Exits 1 on invalid JSON or a missing key, as
# the real one does -- so `status` and `log`/`run` are exercised the way they run on the router.
cat > "$T/bin/jsonfilter" <<'STUB'
#!/usr/bin/env python3
import json, sys

path = None
expr = None
args = sys.argv[1:]
i = 0
while i < len(args):
	a = args[i]
	if a == "-i" and i + 1 < len(args):
		path = args[i + 1]; i += 2
	elif a == "-e" and i + 1 < len(args):
		expr = args[i + 1]; i += 2
	else:
		i += 1

raw = open(path, "rb").read() if path else sys.stdin.buffer.read()
try:
	doc = json.loads(raw)
except Exception:
	sys.exit(1)

cur = doc
rest = (expr or "@")[1:] if (expr or "@").startswith("@") else (expr or "@")
if rest:
	for part in rest.lstrip(".").split("."):
		if isinstance(cur, dict) and part in cur:
			cur = cur[part]
		else:
			sys.exit(1)
if cur is None:
	sys.exit(1)
if isinstance(cur, bool):
	print("true" if cur else "false")
elif isinstance(cur, (dict, list)):
	print(json.dumps(cur))
else:
	print(cur)
STUB

# Just enough of `apk info -e -v luci-app-restic` for the version line: with
# RESTIC_TEST_PKG_VERSION set it prints the package-version line apk prints, else exits 1.
cat > "$T/bin/apk" <<'STUB'
#!/bin/sh
if [ "${1:-}" = "info" ] && [ "${RESTIC_TEST_PKG_VERSION:-}" != "" ]; then
	printf 'luci-app-restic-%s-r1\n' "$RESTIC_TEST_PKG_VERSION"
	exit 0
fi
exit 1
STUB

chmod +x "$T/bin/uci" "$T/bin/logger" "$T/bin/jsonfilter" "$T/bin/apk"

# ---- the runner under test ----------------------------------------------------------------

sed -e "s#^\. /lib/functions\.sh#. $RESTIC_TEST_LIB#" \
    -e "s#^LOG_DIR=/var/log/restic#LOG_DIR=$T/log#" \
    "$SRC/root/usr/sbin/restic-job" > "$T/restic-job"
chmod +x "$T/restic-job"

diff "$SRC/root/usr/sbin/restic-job" "$T/restic-job" | grep -c '^[<>]' > "$T/patch-lines" || true
is "harness patches exactly the two OpenWrt-only constants" 4 "$(cat "$T/patch-lines")"

# The rpcd backend has one OpenWrt-only constant: its log directory. The copy used by the log
# tests differs from the shipped file in that line only, asserted here.
sed -e "s#^LOG_DIR=/var/log/restic#LOG_DIR=$T/log#" "$SRC/root/usr/libexec/rpcd/luci.restic" > "$T/luci.restic"
chmod +x "$T/luci.restic"
diff "$SRC/root/usr/libexec/rpcd/luci.restic" "$T/luci.restic" | grep -c '^[<>]' > "$T/rpcd-patch-lines" || true
is "harness patches exactly one OpenWrt-only constant in the rpcd copy" 2 "$(cat "$T/rpcd-patch-lines")"

# ---- helpers ------------------------------------------------------------------------------

case_dir=""
new_case() { # name
	case_dir=$T/cases/$1
	rm -rf "$case_dir"
	mkdir -p "$case_dir/src"
	printf 'payload for %s\n' "$1" > "$case_dir/src/file"
	# A throwaway per-case password. Never printed; nothing here is a real credential.
	printf 'scratch-%s-%s-%s\n' "$1" "$(date +%s)" "$$" > "$case_dir/pw"
	chmod 600 "$case_dir/pw"
	: > "$case_dir/env"
	chmod 600 "$case_dir/env"
	RESTIC_PASSWORD_FILE=$case_dir/pw
	RESTIC_REPOSITORY=$case_dir/repo
	RESTIC_TEST_CONFIG=$case_dir/config
	RESTIC_CACHE_DIR=$case_dir/cache
	export RESTIC_PASSWORD_FILE RESTIC_REPOSITORY RESTIC_TEST_CONFIG RESTIC_CACHE_DIR
	: > "$RESTIC_TEST_SYSLOG"
}

write_config() { # writes $case_dir/config from stdin
	cat > "$RESTIC_TEST_CONFIG"
}

# config_job <section> <path> <tag> <keep_last> [extra job lines...]
config_job() {
	{
		printf "config restic 'globals'\n"
		printf "\toption enabled '1'\n"
		printf "\toption repository '%s'\n" "$RESTIC_REPOSITORY"
		printf "\toption password_file '%s'\n" "$RESTIC_PASSWORD_FILE"
		printf "\toption env_file '%s'\n" "$case_dir/env"
		printf "\toption cache_dir '%s'\n" "$case_dir/cache"
		printf "\toption state_dir '%s'\n" "$case_dir/state"
		printf "\toption notify_command '%s'\n" "${NOTIFY_CMD:-}"
		printf "\nconfig job '%s'\n" "$1"
		printf "\toption enabled '1'\n"
		printf "\tlist path '%s'\n" "$2"
		printf "\toption tag '%s'\n" "$3"
		printf "\toption keep_last '%s'\n" "$4"
		printf "\toption schedule '30 2 * * *'\n"
		shift 4
		for line in "$@"; do printf '\t%s\n' "$line"; done
	}
}

run_job() { # args...; sets RC
	set +e
	"$T/restic-job" "$@" > "$case_dir/out" 2>&1
	RC=$?
	set -e
}

state() { # field [file]
	python3 - "$2" "$1" <<'PY'
import json, sys
path, field = sys.argv[1], sys.argv[2]
try:
	with open(path) as fh:
		print(json.load(fh).get(field, ""))
except Exception:
		print("__UNREADABLE__")
PY
}

mode() { # path -> octal permission bits, e.g. 600
	python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$1"
}

real_restic() { command -v restic >/dev/null 2>&1 || { printf 'restic is not installed\n' >&2; exit 1; }; }
python3 -c 'import json' 2>/dev/null || { printf 'python3 is required\n' >&2; exit 1; }

# Sources the init script and calls reload_service with rc.common's start/stop/running and
# enable/disable replaced by stubs that record what was asked for. That is the path a Settings
# apply (and procd's reload trigger) takes, so it is what decides whether the scheduler is in
# the boot sequence; stubbing those functions is what lets it run without procd on the host.
run_reload_service() { # actions file; sets RC
	set +e
	(
		actions=$1
		# shellcheck source=/dev/null
		. "$RESTIC_TEST_LIB"
		# shellcheck source=/dev/null
		. "$SRC/root/etc/init.d/restic-backup"
		CRONDIR=$case_dir/crontabs
		CRONTAB=$CRONDIR/root
		running() { echo "running" >> "$actions"; return 1; }
		start() { echo "start" >> "$actions"; }
		stop() { echo "stop" >> "$actions"; }
		enable() { echo "enable" >> "$actions"; }
		disable() { echo "disable" >> "$actions"; }
		: > "$actions"
		reload_service
	) > "$WORK/reload_service.out" 2>&1
	RC=$?
	set -e
}

run_sync_cron() { # crondir; sets RC. Sources the init script and calls sync_cron on a scratch dir.
	set +e
	(
		# shellcheck source=/dev/null
		. "$RESTIC_TEST_LIB"
		# shellcheck source=/dev/null
		. "$SRC/root/etc/init.d/restic-backup"
		CRONDIR=$1
		# Read by sync_cron in the file sourced above; shellcheck cannot see through the source.
		# shellcheck disable=SC2034
		CRONTAB=$CRONDIR/root
		sync_cron
	) > "$WORK/sync_cron.out" 2>&1
	RC=$?
	set -e
}

# ---- static checks ------------------------------------------------------------------------

for f in "$SRC/root/usr/sbin/restic-job" "$SRC/root/usr/libexec/rpcd/luci.restic" \
         "$SRC/root/usr/bin/luci-app-restic-feed" \
         "$SRC/root/etc/init.d/restic-backup" "$SRC/root/etc/init.d/luci-app-restic-reinstall" \
         "$SRC/root/etc/uci-defaults/40_luci-app-restic" \
         "$SRC/install.sh" "$SRC/uninstall.sh"; do
	[ -f "$f" ] || { fail "missing $f"; continue; }
	if sh -n "$f" 2>"$T/sh-n.err"; then pass "sh -n ${f#"$SRC"/}"; else fail "sh -n ${f#"$SRC"/}: $(cat "$T/sh-n.err")"; fi
done

if command -v shellcheck >/dev/null 2>&1; then
	# The scripts under root/ run under BusyBox ash on the router, which is dash-like:
	# `local` is supported there and flagged by -s sh, so those files are checked as dash.
	# install.sh and uninstall.sh are plain POSIX sh.
	for f in "$SRC/root/usr/sbin/restic-job" "$SRC/root/usr/libexec/rpcd/luci.restic" \
	         "$SRC/root/usr/bin/luci-app-restic-feed" \
	         "$SRC/root/etc/init.d/restic-backup" "$SRC/root/etc/init.d/luci-app-restic-reinstall" \
	         "$SRC/root/etc/uci-defaults/40_luci-app-restic" \
	         "$SRC/install.sh" "$SRC/uninstall.sh"; do
		case $f in
			*/root/*) dialect='dash' ;;
			*)        dialect='sh' ;;
		esac
		if shellcheck -s "$dialect" "$f" > "$T/shellcheck.out" 2>&1; then
			pass "shellcheck ${f#"$SRC"/}"
		else
			fail "shellcheck ${f#"$SRC"/}: $(tr '\n' ' ' < "$T/shellcheck.out" | cut -c1-400)"
		fi
	done
fi

if command -v node >/dev/null 2>&1; then
	# LuCI loads each view as a function body, so a top-level `return view.extend(…)` is valid.
	for f in "$SRC"/htdocs/luci-static/resources/view/restic/*.js; do
		if node -e 'const fs = require("fs");
			try { new Function(fs.readFileSync(process.argv[1], "utf8")); }
			catch (e) { console.error(e.message); process.exit(1); }' "$f" > "$T/node.out" 2>&1; then
			pass "node parses ${f#"$SRC"/}"
		else
			fail "node parses ${f#"$SRC"/}: $(cat "$T/node.out")"
		fi
	done
fi

# ---- M1: an install starts the scheduler it configures ------------------------------------
#
# The init script, procd and rc.common are not available on a development host, so these are
# static assertions about the pieces whose absence caused the bug: the ACL grant the settings
# page needs, the reload (not just sync_cron) call, and the enable/reload in both install paths.

acl=$SRC/root/usr/share/rpcd/acl.d/luci-app-restic.json
is "the rpcd ACL is valid JSON" ok "$(python3 -c 'import json,sys; json.load(open(sys.argv[1])); print("ok")' "$acl" 2>/dev/null || echo broken)"
is "the control role may exec the init script" yes "$(python3 - "$acl" <<'PY'
import json, sys
role = json.load(open(sys.argv[1]))["luci-app-restic-control"]["write"]
grant = role.get("file", {}).get("/etc/init.d/restic-backup", [])
print("yes" if "exec" in grant and "list" in grant else "no")
PY
)"

file_has "settings.js reloads the scheduler" \
	"$SRC/htdocs/luci-static/resources/view/restic/settings.js" "/etc/init.d/restic-backup', [ 'reload' ]"
file_has "uci-defaults enables the scheduler" \
	"$SRC/root/etc/uci-defaults/40_luci-app-restic" "/etc/init.d/restic-backup enable"
file_has "uci-defaults starts the scheduler" \
	"$SRC/root/etc/uci-defaults/40_luci-app-restic" "/etc/init.d/restic-backup reload"
file_has "install.sh enables the scheduler" "$SRC/install.sh" "/etc/init.d/restic-backup enable"
file_has "install.sh starts the scheduler" "$SRC/install.sh" "/etc/init.d/restic-backup reload"
file_has "README tells the reader to enable the scheduler" "$SRC/README.md" "/etc/init.d/restic-backup enable"

file_has "install.sh installs the uci-defaults script" "$SRC/install.sh" "etc/uci-defaults/40_luci-app-restic"
file_has "install.sh runs the uci-defaults script" "$SRC/install.sh" "/etc/uci-defaults/40_luci-app-restic"
file_has "uninstall.sh removes the uci-defaults script" "$SRC/uninstall.sh" "/etc/uci-defaults/40_luci-app-restic"

# ---- baseline -----------------------------------------------------------------------------

real_restic

new_case baseline
config_job system "$case_dir/src" system "" | write_config
restic init -q
run_job backup system
is "a backup of an existing repository exits 0" 0 "$RC"
is "  and is recorded ok" ok "$(state status "$case_dir/state/system.json")"
is "  and creates one snapshot" 1 "$(restic snapshots --json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
is "  and reports it finished" "1" "$(python3 -c 'import json,sys; print(1 if json.load(open(sys.argv[1]))["finished"] else 0)' "$case_dir/state/system.json")"

# ---- M2: a scheduled run never creates a repository; init is the only path -----------------

new_case missing-repo
RESTIC_REPOSITORY=$case_dir/not-there
export RESTIC_REPOSITORY
config_job system "$case_dir/src" system "" | write_config
run_job backup system
is "a backup with no repository exits 1" 1 "$RC"
is "  and is recorded fail" fail "$(state status "$case_dir/state/system.json")"
has "  and says the repository is missing" "$(state message "$case_dir/state/system.json")" "repository not found"
has "  and tells the operator to initialise it" "$(state message "$case_dir/state/system.json")" "restic-job init"
is "  and does NOT create a repository" no "$([ -e "$case_dir/not-there/config" ] && echo yes || echo no)"
is "  and does not even create the directory" no "$([ -e "$case_dir/not-there" ] && echo yes || echo no)"

# The exact shape of the bug: an empty directory is an unmounted mount point, and restic
# reports "does not exist" for it (exit 10) just as it does for a path that is not there.
new_case empty-mountpoint
mkdir -p "$case_dir/mnt-usb"
RESTIC_REPOSITORY=$case_dir/mnt-usb
export RESTIC_REPOSITORY
config_job system "$case_dir/src" system "" | write_config
run_job backup system
is "a backup over an empty mount point exits 1" 1 "$RC"
is "  and writes no repository into it" no "$([ -e "$case_dir/mnt-usb/config" ] && echo yes || echo no)"
has "  and says the repository is missing" "$(state message "$case_dir/state/system.json")" "repository not found"

new_case check-no-repo
RESTIC_REPOSITORY=$case_dir/not-there
export RESTIC_REPOSITORY
{
	config_job system "$case_dir/src" system ""
	printf "\nconfig check 'integrity'\n\toption enabled '1'\n\toption schedule '10 3 * * 1'\n"
} | write_config
run_job check
is "a check with no repository exits 1" 1 "$RC"
is "  and is recorded fail" fail "$(state status "$case_dir/state/check.json")"
is "  and does NOT initialise an empty repository" no "$([ -e "$case_dir/not-there/config" ] && echo yes || echo no)"

new_case init-action
RESTIC_REPOSITORY=$case_dir/repo
export RESTIC_REPOSITORY
config_job system "$case_dir/src" system "" | write_config
run_job init
is "restic-job init exits 0" 0 "$RC"
is "  and is recorded ok" ok "$(state status "$case_dir/state/init.json")"
has "  and says it created the repository" "$(state message "$case_dir/state/init.json")" "repository created"
is "  and the repository exists" yes "$([ -e "$case_dir/repo/config" ] && echo yes || echo no)"
run_job init
is "restic-job init is idempotent" 0 "$RC"
has "  and reports an existing repository" "$(state message "$case_dir/state/init.json")" "already exists"
run_job backup system
is "  and a backup after init succeeds" 0 "$RC"
is "  and creates one snapshot" 1 "$(restic snapshots --json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"

is "init is an rpcd write method the ACL grants" yes "$(python3 - "$SRC/root/usr/share/rpcd/acl.d/luci-app-restic.json" <<'PY'
import json, sys
role = json.load(open(sys.argv[1]))["luci-app-restic-control"]
print("yes" if "init" in role["write"]["ubus"]["luci.restic"] else "no")
PY
)"
is "the rpcd list method advertises init" yes "$(sh "$SRC/root/usr/libexec/rpcd/luci.restic" list | python3 -c 'import json,sys; print("yes" if "init" in json.load(sys.stdin) else "no")')"

# ---- S6: notify_command may be a command line ---------------------------------------------

new_case notify-args
cat > "$case_dir/hook" <<'HOOK'
#!/bin/sh
printf '%s\n' "$*" >> "$NOTIFY_OUT"
HOOK
chmod +x "$case_dir/hook"
NOTIFY_OUT=$case_dir/notified
export NOTIFY_OUT
NOTIFY_CMD="$case_dir/hook --verbose"
export NOTIFY_CMD
config_job system "$case_dir/src" system "" | write_config
restic init -q
run_job backup system
is "a hook with arguments does not fail the job" ok "$(state status "$case_dir/state/system.json")"
has "  and the hook is called with its own argument" "$(cat "$case_dir/notified" 2>/dev/null || echo '')" "--verbose backup ok"

new_case notify-bare
cat > "$case_dir/hook" <<'HOOK'
#!/bin/sh
printf '%s\n' "$*" >> "$NOTIFY_OUT"
HOOK
chmod +x "$case_dir/hook"
NOTIFY_OUT=$case_dir/notified
export NOTIFY_OUT
NOTIFY_CMD=$case_dir/hook
export NOTIFY_CMD
config_job system "$case_dir/src" system "" | write_config
restic init -q
run_job backup system
has "a bare hook path still works" "$(cat "$case_dir/notified" 2>/dev/null || echo '')" "backup ok"

new_case notify-failure
cat > "$case_dir/hook" <<'HOOK'
#!/bin/sh
exit 7
HOOK
chmod +x "$case_dir/hook"
NOTIFY_CMD=$case_dir/hook
export NOTIFY_CMD
config_job hookjob "$case_dir/src" hookjob "" | write_config
restic init -q
run_job backup hookjob
is "a failing hook does not fail the job" 0 "$RC"
is "  and the job stays ok" ok "$(state status "$case_dir/state/hookjob.json")"
has "  and the failure is logged" "$(cat "$T/log/hookjob.log")" "notify_command"

# ---- S2: a keep_* value of 0 means "not set", not "keep none" ----------------------------

new_case keep-zero-only
config_job keepzero "$case_dir/src" keepzero "0" | write_config
restic init -q
run_job backup keepzero
is "keep_last 0 does not fail the job" 0 "$RC"
is "  and the job is recorded ok" ok "$(state status "$case_dir/state/keepzero.json")"
has "  and retention is skipped, not attempted" "$(cat "$T/log/keepzero.log")" "no retention policy set"
is "  and the snapshot is kept" 1 "$(restic snapshots --json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"

new_case keep-zero-with-other
config_job keepzero2 "$case_dir/src" keepzero2 "" "option keep_daily '0'" "option keep_last '2'" | write_config
restic init -q
restic backup -q "$case_dir/src"
run_job backup keepzero2
is "keep_daily 0 with keep_last 2 succeeds" 0 "$RC"
is "  and the job is recorded ok" ok "$(state status "$case_dir/state/keepzero2.json")"

# ---- S1: retention is scoped to the job's tag ---------------------------------------------

new_case forget-scope
{
	config_job alpha "$case_dir/src" alpha "5"
	printf "\nconfig job 'beta'\n\toption enabled '1'\n\tlist path '%s'\n\toption tag 'beta'\n\toption keep_last '1'\n\toption schedule '0 3 * * *'\n" "$case_dir/src"
} | write_config
restic init -q
run_job backup alpha
run_job backup alpha
run_job backup beta
run_job backup beta
is "the second job keeps one of its own snapshots" 1 \
	"$(restic snapshots --json --tag beta | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
is "a retention pass for one job leaves the other job's snapshots alone" 2 \
	"$(restic snapshots --json --tag alpha | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"

# ---- S4: state and logs are root-only -----------------------------------------------------

new_case file-modes
config_job modes "$case_dir/src" modes "" | write_config
mkdir -p "$case_dir/state"
chmod 755 "$case_dir/state"    # as an earlier version or the uci-defaults created it
restic init -q
run_job backup modes
is "the state file is 0600" 600 "$(mode "$case_dir/state/modes.json")"
is "the state directory is 0700, even when it already existed as 0755" 700 "$(mode "$case_dir/state")"
is "the log file is 0600" 600 "$(mode "$T/log/modes.log")"
is "the log directory is 0700" 700 "$(mode "$T/log")"

# ---- S5: a credential file readable by more than root is reported ------------------------

new_case perms-tight
config_job permsok "$case_dir/src" permsok "" | write_config
restic init -q
run_job backup permsok
is "a 0600 password file produces no warning" 0 "$(state message "$case_dir/state/permsok.json" | grep -c WARNING || true)"
not_has "  and the log has no warning" "$(cat "$T/log/permsok.log")" "WARNING"

new_case perms-loose
config_job permsloose "$case_dir/src" permsloose "" | write_config
chmod 644 "$case_dir/pw"
restic init -q
run_job backup permsloose
is "a 0644 password file does not stop the backup" 0 "$RC"
is "  and the job is still ok" ok "$(state status "$case_dir/state/permsloose.json")"
has "  and the Detail column carries the warning" "$(state message "$case_dir/state/permsloose.json")" "not 600"
has "  and the mode is named" "$(state message "$case_dir/state/permsloose.json")" "644"
has "  and the log carries the warning" "$(cat "$T/log/permsloose.log")" "WARNING"

new_case perms-loose-env
config_job permsenv "$case_dir/src" permsenv "" | write_config
printf '# backend credentials would go here\n' > "$case_dir/env"
chmod 644 "$case_dir/env"
restic init -q
run_job backup permsenv
has "a 0644 env file is reported by name" "$(state message "$case_dir/state/permsenv.json")" "env is mode 644"

# ---- S7: the crontab is replaced atomically ----------------------------------------------
#
# sync_cron is plain shell around config_get, so it can run here by sourcing the init script
# (rc.common is only needed to dispatch `start`/`reload`, not to call the function).

new_case crontab
config_job cronjob "$case_dir/src" cronjob "1" | write_config
mkdir -p "$case_dir/crontabs"
run_sync_cron "$case_dir/crontabs"
is "sync_cron exits 0" 0 "$RC"
is "  and writes a 0600 crontab" 600 "$(mode "$case_dir/crontabs/root")"
has "  and the job line is there" "$(cat "$case_dir/crontabs/root")" "30 2 * * * /usr/sbin/restic-job backup cronjob"
is "  and leaves no temporary file behind" no "$([ -e "$case_dir/crontabs/root.new" ] && echo yes || echo no)"

before=$(sha256sum "$case_dir/crontabs/root" | cut -d' ' -f1)
mkdir "$case_dir/crontabs/root.new"    # makes the write fail, as a full filesystem would
run_sync_cron "$case_dir/crontabs"
is "a failed write reports failure" 1 "$RC"
is "  and the previous crontab is untouched" "$before" "$(sha256sum "$case_dir/crontabs/root" | cut -d' ' -f1)"
has "  and says so" "$(cat "$WORK/sync_cron.out")" "the previous schedule is unchanged"
rmdir "$case_dir/crontabs/root.new"

# ---- S3: a failure before the directories exist is still reported ------------------------
#
# The state directory is made uncreatable (a regular file where its parent should be), which is
# what a full overlay, a read-only filesystem or a vanished mount looks like from here. Before
# the trap was armed before the mkdir, this aborted with no syslog line, no state file and no
# notify, and the page kept the previous run's "ok".

new_case state-dir-broken
config_job brokenstate "$case_dir/src" brokenstate "" | write_config
restic init -q
printf 'not a directory\n' > "$case_dir/blocker"
sed -i "s#option state_dir '.*'#option state_dir '$case_dir/blocker/state'#" "$RESTIC_TEST_CONFIG"
: > "$RESTIC_TEST_SYSLOG"
run_job backup brokenstate
is "a run whose state directory cannot be created exits 1" 1 "$RC"
has "  and the abort reaches syslog" "$(cat "$RESTIC_TEST_SYSLOG")" "aborted with exit 1"
is "  and no half-created state directory is left" no "$([ -e "$case_dir/blocker/state" ] && echo yes || echo no)"

# ---- S8: concurrent runs of one job publish complete state files ------------------------

new_case concurrent-state
config_job conc "$case_dir/src" conc "" | write_config
restic init -q
i=1
while [ "$i" -le 6 ]; do
	"$T/restic-job" backup conc > "$case_dir/out.$i" 2>&1 &
	i=$((i + 1))
done
wait
is "the state file is valid JSON after concurrent runs" ok \
	"$(python3 -c 'import json,sys; json.load(open(sys.argv[1])); print("ok")' "$case_dir/state/conc.json" 2>/dev/null || echo broken)"
is "no temporary state file is left behind" 0 "$(find "$case_dir/state" -name '*.tmp' | wc -l)"

# ---- S10: restic's warnings on stderr do not corrupt the snapshots payload ---------------

new_case snapshots-stderr
config_job snapjob "$case_dir/src" snapjob "" | write_config
restic init -q
restic backup -q "$case_dir/src"
mkdir -p "$case_dir/bin"
real=$(command -v restic)
{
	printf '#!/bin/sh\n'
	printf 'echo "warning: a harmless warning on stderr" >&2\n'
	printf 'exec %s "$@"\n' "$real"
} > "$case_dir/bin/restic"
chmod +x "$case_dir/bin/restic"
out=$(PATH="$case_dir/bin:$PATH" sh "$SRC/root/usr/libexec/rpcd/luci.restic" call snapshots)
is "snapshots stays valid JSON when restic warns on stderr" "valid:none:1" \
	"$(printf '%s' "$out" | python3 -c '
import json, sys
raw = sys.stdin.read()
try:
	d = json.loads(raw)
except Exception:
	print("invalid")
else:
	print("valid:%s:%d" % ("none" if not d.get("error") else "error", len(d.get("snapshots") or [])))')"
not_has "  and the warning is not spliced into the payload" "$out" "warning:"

{
	printf '#!/bin/sh\n'
	printf 'echo "Fatal: cannot reach repository" >&2\n'
	printf 'exit 1\n'
} > "$case_dir/bin/restic"
out=$(PATH="$case_dir/bin:$PATH" sh "$SRC/root/usr/libexec/rpcd/luci.restic" call snapshots)
is "  and a failing restic is reported as data, not as broken JSON" "valid:error:0" \
	"$(printf '%s' "$out" | python3 -c '
import json, sys
raw = sys.stdin.read()
try:
	d = json.loads(raw)
except Exception:
	print("invalid")
else:
	print("valid:%s:%d" % ("none" if not d.get("error") else "error", len(d.get("snapshots") or [])))')"
has "  and the failure text is kept" "$out" "cannot reach repository"

# ---- S9: a broken credentials file is reported, not fatal inside the shell ----------------

new_case env-syntax
config_job envbad "$case_dir/src" envbad "" | write_config
printf 'AWS_SECRET_ACCESS_KEY="unterminated\n' > "$case_dir/env"
chmod 600 "$case_dir/env"
restic init -q
run_job backup envbad
is "a credentials file with a syntax error fails the job" 1 "$RC"
has "  and the message names the file" "$(state message "$case_dir/state/envbad.json")" "has a shell syntax error"

new_case env-syntax-rpcd
config_job envbadr "$case_dir/src" envbadr "" | write_config
printf 'AWS_SECRET_ACCESS_KEY="unterminated\n' > "$case_dir/env"
chmod 600 "$case_dir/env"
restic init -q
out=$(sh "$SRC/root/usr/libexec/rpcd/luci.restic" call snapshots)
is "the rpcd snapshots call still returns JSON" "valid:error" \
	"$(printf '%s' "$out" | python3 -c '
import json, sys
try:
	d = json.loads(sys.stdin.read())
except Exception:
	print("invalid")
else:
	print("valid:%s" % ("error" if d.get("error") else "none"))')"
has "  and the error names the credentials file" "$out" "shell syntax error"

# ---- S11: --purge removes the right things and never an arbitrary path --------------------

sd_line=$(grep -n 'uci -q get restic.globals.state_dir' "$SRC/uninstall.sh" | head -1 | cut -d: -f1)
rm_line=$(grep -n 'rm -f /etc/config/restic' "$SRC/uninstall.sh" | head -1 | cut -d: -f1)
is "uninstall.sh reads state_dir before removing the config" yes \
	"$(if [ -n "$sd_line" ] && [ -n "$rm_line" ] && [ "$sd_line" -lt "$rm_line" ]; then echo yes; else echo no; fi)"
file_has "uninstall.sh refuses to rm -rf an unexpected state_dir" \
	"$SRC/uninstall.sh" "not removing state_dir"

# ---- S13: /etc/config/restic is a conffile -------------------------------------------------

file_has "the Makefile declares /etc/config/restic a conffile" "$SRC/Makefile" "define Package/luci-app-restic/conffiles"
is "  and the conffile path is right" yes \
	"$(grep -A2 'define Package/luci-app-restic/conffiles' "$SRC/Makefile" | grep -qx '/etc/config/restic' && echo yes || echo no)"

new_case backup-wrong-password
config_job wrongpw "$case_dir/src" wrongpw "" | write_config
restic init -q
printf 'not-the-password\n' > "$case_dir/pw"
run_job backup wrongpw
is "a backup with a wrong password fails" 1 "$RC"
has "  and is not mistaken for a missing repository" "$(state message "$case_dir/state/wrongpw.json")" "wrong repository password"
not_has "  and does not mention initialising" "$(state message "$case_dir/state/wrongpw.json")" "restic-job init"

new_case init-wrong-password
config_job wrongpw2 "$case_dir/src" wrongpw2 "" | write_config
restic init -q
printf 'not-the-password\n' > "$case_dir/pw"
run_job init
is "init with a wrong password fails" 1 "$RC"
has "  and says so" "$(state message "$case_dir/state/init.json")" "wrong repository password"

new_case unlock-action
config_job unlockjob "$case_dir/src" unlockjob "" | write_config
restic init -q
run_job unlock
is "unlock works on a healthy repository" 0 "$RC"
is "  and is recorded ok" ok "$(state status "$case_dir/state/unlock.json")"

# ---- M1 (Grok): enabling in the UI puts the scheduler in the boot sequence too -------------
#
# Saving Settings runs /etc/init.d/restic-backup reload. reload_service rewrites the crontab and
# starts crond for this boot, but only `enable` creates /etc/rc.d/S95restic-backup, and the
# install paths only call it when the flag is ALREADY 1 (the shipped config is 0). So a user who
# turns Enabled on and saves had backups until the next reboot and none after it.

new_case m1-enable
config_job m1job "$case_dir/src" m1job "" | write_config
run_reload_service "$case_dir/actions"
is "reload_service exits 0 when enabled" 0 "$RC"
has "  and enables the service for boot" "$(cat "$case_dir/actions")" "enable"
has "  and starts crond for this boot" "$(cat "$case_dir/actions")" "start"

new_case m1-disable
{
	config_job m1off "$case_dir/src" m1off ""
} | sed "s/^\toption enabled '1'/\toption enabled '0'/" | write_config
run_reload_service "$case_dir/actions"
is "reload_service exits 0 when disabled" 0 "$RC"
has "  and removes the boot link" "$(cat "$case_dir/actions")" "disable"
has "  and stops crond" "$(cat "$case_dir/actions")" "stop"

# ---- M2 (Grok): restic's stderr goes to a private temp dir, not a predictable /tmp name -------
#
# The shipped snapshots method redirected stderr to /tmp/luci.restic.snap.$$ -- a name any local
# account can compute and create first. A symlink planted there makes root truncate whatever it
# points at (the repository password is the obvious target); the same path then holds restic's
# stderr, which names the repository, at the ambient umask.

new_case m2-stderr-symlink
config_job snapjob "$case_dir/src" snapjob "" | write_config
restic init -q
restic backup -q "$case_dir/src"
mkdir -p "$case_dir/tmp"
sentinel=$case_dir/sentinel
printf 'do not truncate me\n' > "$sentinel"
# The wrapper records its PID and plants the symlink at the predictable name for it, then execs
# the rpcd script: exec keeps the PID, so the script's $$ is the number the symlink was made for.
cat > "$case_dir/attack.sh" <<'ATTACK'
#!/bin/sh
printf '%s\n' "$$" > "$PIDFILE"
ln -s "$SENTINEL" "/tmp/luci.restic.snap.$$"
exec sh "$RPCD" call snapshots
ATTACK
chmod +x "$case_dir/attack.sh"
out=$(PIDFILE=$case_dir/pid SENTINEL=$sentinel RPCD="$SRC/root/usr/libexec/rpcd/luci.restic" \
	TMPDIR=$case_dir/tmp PATH="$T/bin:$PATH" sh "$case_dir/attack.sh" 2>&1 || true)
pid=$(cat "$case_dir/pid")
is "a planted symlink cannot make snapshots truncate its target" "do not truncate me" "$(cat "$sentinel")"
is "  and the predictable /tmp name is not touched" no "$([ -L "/tmp/luci.restic.snap.$pid" ] && echo no || echo yes)"
is "  and the temporary directory is cleaned up" 0 "$(find "$case_dir/tmp" -mindepth 1 2>/dev/null | wc -l)"
is "  and snapshots still returns valid JSON" "valid:1" \
	"$(printf '%s' "$out" | python3 -c '
import json, sys
raw = sys.stdin.read()
try:
	d = json.loads(raw)
except Exception:
	print("invalid")
else:
	print("valid:%d" % len(d.get("snapshots") or []))')"
rm -f "/tmp/luci.restic.snap.$pid"

# ---- M3 (Grok): rpcd's JSON body arrives with NO trailing newline ---------------------------
#
# rpcd writes the call's JSON to the script's stdin and closes the pipe without a newline.
# `read -r input || input=''` then threw the text away, because read returns non-zero at EOF even
# after storing what it got. So Log and Run now always took the empty-job branch: no backup ever
# started from the page and no log ever came back, while status/snapshots/check/init/unlock
# (which do not read input) still worked. Confirmed live on the router.

new_case m3-no-newline
config_job system "$case_dir/src" system "" | write_config
rpcd_out() { # method json -> stdout, piped without a trailing newline
	printf '%s' "$2" | sh "$SRC/root/usr/libexec/rpcd/luci.restic" call "$1" 2>/dev/null || true
}
out=$(rpcd_out log '{"job":"system"}')
not_has "log without a trailing newline is not thrown away as an invalid name" "$out" "invalid job name"
has "  and reaches the log lookup" "$out" "no log yet for this job"

out=$(rpcd_out log '{"job":"../../etc/passwd"}')
has "log still refuses a traversal name when there is no newline" "$out" "invalid job name"

out=$(rpcd_out run '{"job":"nosuch"}')
has "run without a trailing newline reaches the job check" "$out" "no such backup job"
not_has "  and is not the empty-name refusal" "$out" "invalid job name"

out=$(rpcd_out run '{"job":"../../etc/passwd"}')
has "run still refuses a traversal name when there is no newline" "$out" "invalid job name"

out=$(rpcd_out run '{"job":"system"}')
has "run with a configured job and no trailing newline starts it" "$out" '"started":true'

# ---- S1 (Grok): one unreadable state file must not blank every job ---------------------------
#
# status splices every state file's raw text into one jobs array. A file that is not valid JSON
# (a leftover from a crash, a hand edit, a full disk) then makes the whole response invalid, so
# the Overview poll fails for every job and the page shows nothing at all.

new_case s1-corrupt-state
config_job goodjob "$case_dir/src" goodjob "" | write_config
mkdir -p "$case_dir/state"
printf '{"job":"goodjob","action":"backup","status":"ok","message":"fine","started":100,"finished":200}\n' > "$case_dir/state/goodjob.json"
printf 'this is not json\n' > "$case_dir/state/broken.json"
out=$(sh "$SRC/root/usr/libexec/rpcd/luci.restic" call status 2>/dev/null || true)
is "status stays valid JSON with one unreadable state file" "valid:2:ok:fail" \
	"$(printf '%s' "$out" | python3 -c '
import json, sys
raw = sys.stdin.read()
try:
	d = json.loads(raw)
except Exception:
	print("invalid")
else:
	jobs = {j.get("job"): j.get("status") for j in d.get("jobs", [])}
	print("valid:%d:%s:%s" % (len(d.get("jobs", [])), jobs.get("goodjob"), jobs.get("broken")))')"
has "  and the bad file is named in its placeholder message" "$out" "unreadable state file"

# ---- S2/S1 (Grok, Claude review): uninstall --purge and the state directory --------------------
#
# S2: the allowlist is a case pattern on the value as written. `/tmp/..` normalises to `/` and
# `/etc/restic/..` to `/etc`, and both matched (/tmp/* and /etc/restic) before the removal.
# S1 (Claude review): the purge then did `rm -rf` on the whole state_dir -- a state_dir of
# /etc/restic deleted the repository password and env files, and /mnt/<disk> a whole disk. The
# package only ever writes <job>.json there, so the purge deletes "$sd"/*.json and then tries
# rmdir, which keeps the directory (and anything else in it) when it is not empty.
#
# rm and rmdir are stubbed so the branch can be observed without touching the host: every call
# is logged, and the stubs only perform real work inside the test's own directories -- a fake
# /etc/restic tree under the case dir, and a scratch state_dir under /tmp for the "other file
# kept" case.

new_case uninstall-purge
mkdir -p "$case_dir/bin"
# The real binaries are resolved NOW, before the stub directory is put first on PATH, and the
# stubs call them by that absolute path -- `command rm` would find the stub again and recurse
# until the process table is full. STUB_GUARD makes a nested call fail fast instead of looping.
REAL_RM=$(command -v rm)
REAL_RMDIR=$(command -v rmdir)
case $REAL_RM in /*) ;; *) fail "cannot find the real rm"; exit 1 ;; esac
case $REAL_RMDIR in /*) ;; *) fail "cannot find the real rmdir"; exit 1 ;; esac
export REAL_RM REAL_RMDIR
cat > "$case_dir/bin/rm" <<'STUB'
#!/bin/sh
if [ -n "${STUB_GUARD:-}" ]; then echo "rm stub recursed" >&2; exit 99; fi
{
	printf 'rm'
	for a in "$@"; do printf ' [%s]' "$a"; done
	printf '\n'
} >> "$RM_LOG"
flags=""
for a in "$@"; do
	case $a in
		-f|-r|-rf|-fr) flags="$flags $a"; continue ;;
	esac
	case $a in
		/etc/restic|/etc/restic/*) t="$FAKE/etc/restic${a#/etc/restic}" ;;
		"$ALLOW"/*) t="$a" ;;
		*) continue ;;
	esac
	# shellcheck disable=SC2086
	STUB_GUARD=1 "$REAL_RM" $flags $t 2>/dev/null || true
done
exit 0
STUB
cat > "$case_dir/bin/rmdir" <<'STUB'
#!/bin/sh
if [ -n "${STUB_GUARD:-}" ]; then echo "rmdir stub recursed" >&2; exit 99; fi
{
	printf 'rmdir'
	for a in "$@"; do printf ' [%s]' "$a"; done
	printf '\n'
} >> "$RM_LOG"
rc=0
for a in "$@"; do
	case $a in
		/etc/restic|/etc/restic/*) STUB_GUARD=1 "$REAL_RMDIR" "$FAKE/etc/restic${a#/etc/restic}" 2>/dev/null || rc=$? ;;
		"$ALLOW"|"$ALLOW"/*) STUB_GUARD=1 "$REAL_RMDIR" "$a" 2>/dev/null || rc=$? ;;
	esac
done
exit $rc
STUB
chmod +x "$case_dir/bin/rm" "$case_dir/bin/rmdir"
RM_LOG=$case_dir/rm.log
export RM_LOG
FAKE=$case_dir/fake-root
ALLOW=$case_dir/none
export FAKE ALLOW

run_uninstall() { # state_dir value
	{
		printf "config restic 'globals'\n"
		printf "\toption enabled '0'\n"
		printf "\toption state_dir '%s'\n" "$1"
	} > "$RESTIC_TEST_CONFIG"
	: > "$RM_LOG"
	PATH="$case_dir/bin:$T/bin:$PATH" sh "$SRC/uninstall.sh" --purge > "$case_dir/out" 2>&1 || true
}

# S2: a '..' component, or a path outside the allowlist, is refused with no removal call at all.
for bad in '/tmp/..' '/etc/restic/..' '/etc/restic/../../etc' '/mnt/usb/../../etc' '/tmp/../etc' '/etc/passwd' '/'; do
	run_uninstall "$bad"
	if grep -qF -- "[$bad]" "$RM_LOG" || ! grep -qF "not removing state_dir" "$case_dir/out"; then
		fail "uninstall refuses state_dir '$bad' (calls: $(tr '\n' ';' < "$RM_LOG"))"
	else
		pass "uninstall refuses state_dir '$bad'"
	fi
done

# An allowed state_dir: no recursive rm on it; only its *.json files and an rmdir.
for good in '/etc/restic/state' '/var/lib/restic-state' '/tmp/restic-state'; do
	run_uninstall "$good"
	if grep -qF -- "[-rf] [$good]" "$RM_LOG"; then
		fail "uninstall does not rm -rf an allowed state_dir '$good'"
	elif grep -qF -- "rm [-f] [$good/*.json]" "$RM_LOG" && grep -qF -- "rmdir [$good]" "$RM_LOG"; then
		pass "uninstall removes only *.json and rmdir's an allowed state_dir '$good'"
	else
		fail "uninstall removes only *.json and rmdir's an allowed state_dir '$good' (calls: $(tr '\n' ';' < "$RM_LOG"))"
	fi
done

# S1 (Claude review): with state_dir=/etc/restic the password and env files survive; only the
# job state json goes, and the non-empty directory is kept.
mkdir -p "$FAKE/etc/restic"
printf 'scratch-password-not-a-secret\n' > "$FAKE/etc/restic/password"
printf 'KEY=value\n' > "$FAKE/etc/restic/env"
printf '{"job":"system","action":"backup","status":"ok","message":"","started":0,"finished":0}\n' > "$FAKE/etc/restic/system.json"
chmod 600 "$FAKE/etc/restic/password" "$FAKE/etc/restic/env"
run_uninstall '/etc/restic'
is "state_dir=/etc/restic keeps the password file" yes "$([ -f "$FAKE/etc/restic/password" ] && echo yes || echo no)"
is "  and keeps the env file" yes "$([ -f "$FAKE/etc/restic/env" ] && echo yes || echo no)"
is "  and removes the job state file" no "$([ -e "$FAKE/etc/restic/system.json" ] && echo yes || echo no)"
is "  and keeps the directory itself" yes "$([ -d "$FAKE/etc/restic" ] && echo yes || echo no)"
not_has "  and never runs a recursive rm on it" "$(cat "$RM_LOG")" "[-rf] [/etc/restic]"
has "  and says the directory is kept" "$(cat "$case_dir/out")" "directory kept"

# S1: a state_dir that holds another file keeps that file and the folder. It lives under /tmp
# (the allowlist requires it), so a real rm/rmdir runs against it through the stub and the
# non-empty rmdir really fails.
s1_state=$(mktemp -d /tmp/restic-s1.XXXXXX)
ALLOW=$s1_state
export ALLOW
printf '{"job":"system","action":"backup","status":"ok","message":"","started":0,"finished":0}\n' > "$s1_state/system.json"
printf 'not ours\n' > "$s1_state/notes.txt"
chmod 600 "$s1_state/system.json"
run_uninstall "$s1_state"
is "a state_dir with another file keeps that file" "not ours" "$(cat "$s1_state/notes.txt" 2>/dev/null || echo MISSING)"
is "  and keeps the directory" yes "$([ -d "$s1_state" ] && echo yes || echo no)"
is "  and still removes the job state file" no "$([ -e "$s1_state/system.json" ] && echo yes || echo no)"
not_has "  and no recursive rm is run on it" "$(cat "$RM_LOG")" "[-rf] [$s1_state]"
has "  and says the directory is kept" "$(cat "$case_dir/out")" "directory kept"
ALLOW=$case_dir/none
export ALLOW
rm -rf "$s1_state"

# ---- S3 (Grok): the notify placeholder must be a command that works with the contract --------
#
# The runner calls the hook as `sh -c "<notify> \"$1\" \"$2\" \"$3\"" restic-notify <action>
# <status> <message>`, so three words are appended to the configured command line. A bare
# `curl -fsS -d @- https://ntfy.sh/topic` therefore receives "backup", "ok" and the message as
# EXTRA URLs, and `-d @-` reads the caller's stdin rather than the message. The placeholder the
# settings page offers has to be an example that consumes the three arguments.

new_case s3-notify-example
mkdir -p "$case_dir/bin"
cat > "$case_dir/bin/curl" <<'STUB'
#!/bin/sh
{
	printf 'curl'
	for a in "$@"; do printf ' [%s]' "$a"; done
	printf '\n'
} >> "$CURL_LOG"
cat > "$CURL_STDIN"
exit 0
STUB
chmod +x "$case_dir/bin/curl"
CURL_LOG=$case_dir/curl.log
CURL_STDIN=$case_dir/curl.stdin
export CURL_LOG CURL_STDIN
example=$(python3 - "$SRC/htdocs/luci-static/resources/view/restic/settings.js" <<'PYX'
import re, sys
src = open(sys.argv[1]).read()
m = re.search(r"form\.Value, 'notify_command'[\s\S]*?o\.placeholder = '((?:[^'\\]|\\.)*)';", src)
if not m:
	sys.exit(1)
print(m.group(1).replace("\\'", "'"))
PYX
)
is "the notify placeholder can be read from the settings page" no "$([ -n "$example" ] && echo no || echo yes)"
# The example has to consume the three appended words somehow; one that does not would hand
# them to a real command as extra arguments -- so it is not run at all in that case.
consumes=no
# The patterns have to match the literal characters $1, $2, ... so the single quotes are on purpose.
# shellcheck disable=SC2016
case $example in
	*'$1'*|*'$2'*|*'$3'*|*'$@'*|*'$*'*) consumes=yes ;;
esac
is "the notify placeholder example consumes the result arguments" yes "$consumes"
if [ "$consumes" = yes ]; then
	NOTIFY_CMD=$example
	export NOTIFY_CMD
	config_job notifyex "$case_dir/src" notifyex "" | write_config
	restic init -q
	set +e
	PATH="$case_dir/bin:$PATH" "$T/restic-job" backup notifyex > "$case_dir/out" 2>&1
	RC=$?
	set -e
	is "  and the example runs as a hook and succeeds" 0 "$RC"
	is "  and curl gets only its own flags and one URL, no result words" \
		"curl [-fsS] [-d] [@-] [https://ntfy.sh/topic]" "$(cat "$CURL_LOG" 2>/dev/null || echo '')"
	has "  and the job result is the body curl posts" "$(cat "$CURL_STDIN" 2>/dev/null || echo '')" "backup and retention completed"
else
	fail "  and the example runs as a hook and succeeds (not executed: it would pass the result words as arguments)"
	fail "  and curl gets only its own flags and one URL, no result words"
	fail "  and the job result is the body curl posts"
fi

# ---- S4 (Grok): files created before the umask fix are tightened too -------------------------
#
# umask 077 only applies to files CREATED from then on. The log is appended to, and appending
# does not change a file's mode, so a 0644 log from an earlier version stays world-readable --
# restic's error text in it names the repository. The 1.3.0->1.3.1 migration copies old state
# files with cp -p, which keeps their mode as well.

new_case s4-old-log
config_job oldlog "$case_dir/src" oldlog "" | write_config
restic init -q
: > "$T/log/oldlog.log"
chmod 644 "$T/log/oldlog.log"
run_job backup oldlog
is "a backup with a pre-existing 0644 log exits 0" 0 "$RC"
is "  and the old log is tightened to 0600" 600 "$(mode "$T/log/oldlog.log")"
file_has "the state migration tightens files it copies" \
	"$SRC/root/etc/uci-defaults/40_luci-app-restic" "chmod 600"

# ---- S5 (Grok): uninstall removes the boot link that enable created ---------------------------
#
# `enable` creates /etc/rc.d/S95restic-backup (and K10...); uninstall stopped the scheduler and
# deleted /etc/init.d/restic-backup without disabling it, so the dangling link made every boot
# try to start a removed script. /etc cannot be exercised on a development host, so this is a
# static check of the order and of both ways the link is removed.

dis_line=$(grep -n '/etc/init.d/restic-backup disable' "$SRC/uninstall.sh" | head -1 | cut -d: -f1)
loop_line=$(grep -n 'for f in /www/luci-static' "$SRC/uninstall.sh" | head -1 | cut -d: -f1)
is "uninstall.sh disables the service before removing it" yes \
	"$(if [ -n "$dis_line" ] && [ -n "$loop_line" ] && [ "$dis_line" -lt "$loop_line" ]; then echo yes; else echo no; fi)"
file_has "uninstall.sh removes any leftover rc.d links" "$SRC/uninstall.sh" "/etc/rc.d/S??restic-backup"

# ---- N1 (Grok): the Enabled help no longer describes the system crontab ----------------------

not_has "the Enabled help no longer says it installs into the system crontab" \
	"$(cat "$SRC/htdocs/luci-static/resources/view/restic/settings.js")" \
	"Installs the schedules below into the system crontab"
file_has "  and names this package's own scheduler" \
	"$SRC/htdocs/luci-static/resources/view/restic/settings.js" "own backup scheduler"
file_has "  and names its crontab path" \
	"$SRC/htdocs/luci-static/resources/view/restic/settings.js" "/etc/restic/crontabs/root"

# ---- N2 (Grok): a failing run also carries the loose-credential warning ---------------------
#
# S5 appended the warning to the success message only. A run that failed for another reason kept
# its failure as the state message, so the Detail column never mentioned that the password file
# was still 0644 -- only the log did, which is the place nobody is looking.

new_case n2-warn-on-failure
RESTIC_REPOSITORY=$case_dir/not-there
export RESTIC_REPOSITORY
config_job warnfail "$case_dir/src" warnfail "" | write_config
chmod 644 "$case_dir/pw"
run_job backup warnfail
is "a failing job with a loose password file exits 1" 1 "$RC"
has "  and still says the repository is missing" "$(state message "$case_dir/state/warnfail.json")" "repository not found"
has "  and the state message carries the credential warning too" "$(state message "$case_dir/state/warnfail.json")" "not 600"

# ---- README: a command-line uci commit after a reboot needs a reload --------------------------

file_has "README says a uci commit on the command line needs a reload after a reboot" "$SRC/README.md" "uci commit"
file_has "  and names the reload command" "$SRC/README.md" "/etc/init.d/restic-backup reload"

# ---- 1.3.3: the Log dialog keeps newlines, quotes, backslashes and control characters --------
#
# json_escape() ended with `tr -d '\n'` (and deleted every other control character), so the
# whole log reached the dialog as one line: "restic check --read-data-subset=5%using temporary
# cache in ...create exclusive lock for repositoryload indexes". Seen in 1.3.2.

new_case log-json-escape
config_job logjob "$case_dir/src" logjob "" | write_config
mkdir -p "$T/log"
{
	printf 'restic check --read-data-subset=5%%\n'
	printf 'using temporary cache in /tmp/restic-cache\n'
	printf 'line with "quotes" and a \\back\\slash and a\ttab\n'
	printf 'bell\a and separator\037 end\n'
} > "$T/log/logjob.log"
printf '%s' '{"job":"logjob","lines":50}' | sh "$T/luci.restic" call log > "$case_dir/log.json"
is "log passes newlines, quotes, backslashes and control chars through JSON intact" ok \
	"$(python3 - "$case_dir/log.json" "$T/log/logjob.log" <<'PY'
import json, sys
raw = open(sys.argv[1], "r", encoding="utf-8", errors="replace").read()
path = sys.argv[2]
try:
	d = json.loads(raw)
except Exception:
	print("invalid json")
	sys.exit(0)
want = open(path, "rb").read().decode("utf-8", "replace")
if want.endswith("\n"):
	want = want[:-1]
got = d.get("lines", "")
problems = []
if d.get("error"):
	problems.append("error=" + str(d["error"]))
if got != want:
	problems.append("lines differ")
if "\\u0007" not in raw or "\\u001f" not in raw:
	problems.append("control chars not escaped as \\u00XX")
if any(ord(c) < 32 and c != "\n" for c in raw):
	problems.append("raw control char in payload")
print("ok" if not problems else "; ".join(problems))
PY
)"

# ---- 1.3.3: the Overview shows this package's version beside restic's ------------------------
#
# The version comes from the installed package at run time (apk info -e -v luci-app-restic), read
# by the rpcd status method, and the Overview renders "luci-app-restic <ver> · restic ...". It must
# not be hard-coded in the JS.

status_field() { # field
	python3 -c 'import json, sys
try:
	d = json.load(sys.stdin)
except Exception:
	print("__BAD_JSON__")
	raise SystemExit
print(d.get(sys.argv[1], "__MISSING__"))' "$1"
}

new_case version-line
config_job verjob "$case_dir/src" verjob "" | write_config
RESTIC_TEST_PKG_VERSION=1.3.3
export RESTIC_TEST_PKG_VERSION
out=$(sh "$SRC/root/usr/libexec/rpcd/luci.restic" call status 2>/dev/null || true)
is "status reports the installed package version from apk" 1.3.3 \
	"$(printf '%s' "$out" | status_field package_version)"
RESTIC_TEST_PKG_VERSION=
export RESTIC_TEST_PKG_VERSION
out=$(sh "$SRC/root/usr/libexec/rpcd/luci.restic" call status 2>/dev/null || true)
is "  and leaves it empty when apk does not report the package" "" \
	"$(printf '%s' "$out" | status_field package_version)"
is "the Overview reads st.package_version and renders it beside restic on one line" ok \
	"$(python3 - "$SRC/htdocs/luci-static/resources/view/restic/overview.js" <<'PY'
import sys
src = open(sys.argv[1]).read()
problems = []
if "st.package_version" not in src:
	problems.append("does not use st.package_version")
if "'luci-app-restic '" not in src:
	problems.append("does not name the package")
if "\u00b7" not in src:
	problems.append("no middle-dot separator")
print("ok" if not problems else "; ".join(problems))
PY
)"

# ---- pipes: no lock-holding command piped into an early-exiting reader ------------------------
#
# `restic ... | head -1` once left two stale repository locks behind: head exits after one
# line, restic takes SIGPIPE and dies before releasing its repository lock, and the pipeline
# still reports the reader's success. The same holds for apk/opkg/git. Readers must consume all
# their input (sed -n 1p), or the command must write to a file first.

bad_pipes=0
bad_report=""
for f in "$SRC/root/usr/libexec/rpcd/luci.restic" "$SRC/root/usr/sbin/restic-job" \
         "$SRC/root/usr/bin/luci-app-restic-feed" \
         "$SRC/root/etc/init.d/restic-backup" "$SRC/root/etc/init.d/luci-app-restic-reinstall" \
         "$SRC/root/etc/uci-defaults/40_luci-app-restic" \
         "$SRC/install.sh" "$SRC/uninstall.sh" "$SRC/build.sh" "$SRC"/scripts/*.sh; do
	hits=$(awk '
		/^[ \t]*#/ { next }
		/(^|[^A-Za-z0-9_])(restic|apk|opkg|git)([^A-Za-z0-9_]|$)/ &&
		/\|[ \t]*(head|grep[ \t]+-[A-Za-z]*[qm])/ {
			print FILENAME ":" FNR ": " $0
		}
	' "$f")
	if [ -n "$hits" ]; then
		bad_pipes=1
		bad_report="$bad_report
$hits"
	fi
done
is "no restic/apk/opkg/git output is piped into head or grep -q/-m" 0 "$bad_pipes"
[ "$bad_pipes" = 0 ] || printf '%s\n' "$bad_report"

# ---- 1.4.0: the post-upgrade reinstall hook ------------------------------------------------
#
# /etc/init.d/luci-app-restic-reinstall runs at boot (S99). When the packages are present it
# must do nothing; when a sysupgrade removed them it waits for the feed with backoff (bounded,
# logged), uses the feed URL file and the private keys dir explicitly (--repository and
# --keys-dir), and restores the scheduler. apk, logger and sleep are stubbed to observe all of
# that without network or waiting.

new_case reinstall-hook
mkdir -p "$case_dir/bin"
cat > "$case_dir/bin/apk" <<'STUB'
#!/bin/sh
printf 'apk %s\n' "$*" >> "$APK_LOG"
case "$1" in
	info)
		[ "${APK_PRESENT:-1}" = 1 ] || exit 1
		exit 0
		;;
	update)
		n=$(grep -c '^apk update ' "$APK_LOG" || true)
		[ "$n" -le "${APK_UPDATE_FAILS:-0}" ] && exit 1
		exit 0
		;;
	add) exit 0 ;;
esac
exit 0
STUB
cat > "$case_dir/bin/logger" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$LOG_LOG"
STUB
cat > "$case_dir/bin/sleep" <<'STUB'
#!/bin/sh
printf 'sleep %s\n' "$1" >> "$CALLS_LOG"
STUB
chmod +x "$case_dir/bin/apk" "$case_dir/bin/logger" "$case_dir/bin/sleep"
APK_LOG=$case_dir/apk.log
LOG_LOG=$case_dir/logger.log
CALLS_LOG=$case_dir/calls.log
export APK_LOG LOG_LOG CALLS_LOG

RESTIC_REINSTALL_LOCK_DIR=$case_dir/reinstall.lock
export RESTIC_REINSTALL_LOCK_DIR
FEED_FILE=$case_dir/feed
printf 'https://feed.example/luci-app-restic/packages.adb\n' > "$FEED_FILE"
KEY_DIR=$case_dir/apk-keys
mkdir -p "$KEY_DIR"
cp "$SRC/root/etc/restic/apk-keys/luci-app-restic.pem" "$KEY_DIR/luci-app-restic.pem"
OFFICIAL_KEYS=$case_dir/official-keys
mkdir -p "$OFFICIAL_KEYS"
printf 'official key\n' > "$OFFICIAL_KEYS/openwrt-25.12.pem"
RESTIC_FEED_FILE=$FEED_FILE
RESTIC_APK_KEYS_DIR=$KEY_DIR
RESTIC_KEY_SOURCE_DIRS=$OFFICIAL_KEYS
export RESTIC_FEED_FILE RESTIC_APK_KEYS_DIR RESTIC_KEY_SOURCE_DIRS

run_hook_start() { # APK_PRESENT / APK_UPDATE_FAILS exported by the caller; sets RC
	: > "$APK_LOG"
	: > "$LOG_LOG"
	: > "$CALLS_LOG"
	set +e
	(
		# shellcheck disable=SC2030
		PATH="${HOOK_PATH:-$case_dir/bin:$PATH}"
		# shellcheck source=/dev/null
		. "$SRC/root/etc/init.d/luci-app-restic-reinstall"
		restore_scheduler() { echo "restore_scheduler" >> "$CALLS_LOG"; }
		start
	) > "$case_dir/out" 2>&1
	RC=$?
	set -e
}

APK_PRESENT=1 APK_UPDATE_FAILS=0
export APK_PRESENT APK_UPDATE_FAILS
run_hook_start
is "hook with both packages present exits 0" 0 "$RC"
is "  and runs no apk update or add" 0 "$(grep -cE '^apk (update|add)' "$APK_LOG" || true)"
is "  and leaves the scheduler alone" 0 "$(grep -c restore_scheduler "$CALLS_LOG" || true)"
has "  and logs that there is nothing to do" "$(cat "$LOG_LOG")" "nothing to do"

printf 'retired official key\n' > "$KEY_DIR/retired-old.pem"
APK_PRESENT=0 APK_UPDATE_FAILS=2
export APK_PRESENT APK_UPDATE_FAILS
run_hook_start
is "hook reinstalls when the upgrade removed the packages" 0 "$RC"
is "  making three apk update attempts" 3 "$(grep -c '^apk update ' "$APK_LOG" || true)"
has "  with the feed URL from the feed file and the private keys dir" "$(cat "$APK_LOG")" \
	"apk update --repository https://feed.example/luci-app-restic/packages.adb --keys-dir $KEY_DIR"
is "  and backing off 5s then 10s between them" "sleep 5
sleep 10" "$(grep '^sleep ' "$CALLS_LOG")"
has "  and installing restic and luci-app-restic from the feed" "$(cat "$APK_LOG")" \
	"apk add --repository https://feed.example/luci-app-restic/packages.adb --keys-dir $KEY_DIR restic luci-app-restic"
is "  and copying the official keys into the private keys dir" yes \
	"$([ -f "$KEY_DIR/openwrt-25.12.pem" ] && echo yes || echo no)"
is "  and removing retired keys while refreshing the official copies" no \
	"$([ -e "$KEY_DIR/retired-old.pem" ] && echo yes || echo no)"
has "  and restoring the scheduler" "$(cat "$CALLS_LOG")" "restore_scheduler"
has "  and logging the install" "$(cat "$LOG_LOG")" "installed restic and luci-app-restic"
has "  and its closing log says the crontab and state dir were regenerated" "$(cat "$LOG_LOG")" "regenerated"
not_has "  and no longer claims /etc/restic was left untouched" "$(cat "$LOG_LOG")" "and /etc/restic were left untouched"

APK_PRESENT=0 APK_UPDATE_FAILS=99
export APK_PRESENT APK_UPDATE_FAILS
run_hook_start
is "hook gives up when the feed never answers" 1 "$RC"
is "  after 5 attempts" 5 "$(grep -c '^apk update ' "$APK_LOG" || true)"
is "  sleeping 5, 10, 20 and 40 seconds, never in a tight loop" "sleep 5
sleep 10
sleep 20
sleep 40" "$(grep '^sleep ' "$CALLS_LOG")"
not_has "  and never runs apk add" "$(cat "$APK_LOG")" "apk add"
is "  and leaves the scheduler alone" 0 "$(grep -c restore_scheduler "$CALLS_LOG" || true)"
has "  and logs that it gave up" "$(cat "$LOG_LOG")" "giving up"

# A second instance while one holds the lock does nothing (two concurrent apk transactions
# collide on apk's database lock).
APK_PRESENT=0 APK_UPDATE_FAILS=0
export APK_PRESENT APK_UPDATE_FAILS
mkdir -p "$RESTIC_REINSTALL_LOCK_DIR"
run_hook_start
is "a hook that finds the lock taken exits 0" 0 "$RC"
is "  and runs no apk update or add" 0 "$(grep -cE '^apk (update|add)' "$APK_LOG" || true)"
has "  and logs that another instance is running" "$(cat "$LOG_LOG")" "another reinstall is already running"
rmdir "$RESTIC_REINSTALL_LOCK_DIR"

# S2: without apk the hook returns at once -- no retry loop, no sleeps, no lock left behind.
mkdir -p "$case_dir/bin-noapk"
cp "$case_dir/bin/logger" "$case_dir/bin/sleep" "$case_dir/bin-noapk/"
chmod +x "$case_dir/bin-noapk/logger" "$case_dir/bin-noapk/sleep"
APK_PRESENT=0 APK_UPDATE_FAILS=0
export APK_PRESENT APK_UPDATE_FAILS
HOOK_PATH="$case_dir/bin-noapk:/usr/bin:/bin"
export HOOK_PATH
rm -rf "$RESTIC_REINSTALL_LOCK_DIR"
run_hook_start
unset HOOK_PATH
is "hook without apk returns 0" 0 "$RC"
is "  and does not sleep or retry" "" "$(cat "$CALLS_LOG")"
is "  and leaves no lock behind" no "$([ -e "$RESTIC_REINSTALL_LOCK_DIR" ] && echo yes || echo no)"
has "  and logs that apk is not present" "$(cat "$LOG_LOG")" "apk is not present"

# A missing feed URL file fails fast instead of looping through apk retries.
RESTIC_FEED_FILE=$case_dir/no-such-feed
export RESTIC_FEED_FILE
APK_PRESENT=0 APK_UPDATE_FAILS=0
export APK_PRESENT APK_UPDATE_FAILS
run_hook_start
is "hook with a missing feed URL file exits 1" 1 "$RC"
is "  and runs no apk update or add" 0 "$(grep -cE '^apk (update|add)' "$APK_LOG" || true)"
is "  and does not sleep" "" "$(cat "$CALLS_LOG")"
has "  and names the missing feed URL file" "$(cat "$LOG_LOG")" "feed URL file"
RESTIC_FEED_FILE=$FEED_FILE
export RESTIC_FEED_FILE

# M: a symlinked private keys dir must not be followed or emptied.
mkdir -p "$case_dir/decoy-keys"
printf 'decoy\n' > "$case_dir/decoy-keys/decoy.pem"
cp "$SRC/root/etc/restic/apk-keys/luci-app-restic.pem" "$case_dir/decoy-keys/luci-app-restic.pem"
ln -s decoy-keys "$case_dir/keys-link"
RESTIC_APK_KEYS_DIR=$case_dir/keys-link
export RESTIC_APK_KEYS_DIR
APK_PRESENT=0 APK_UPDATE_FAILS=0
export APK_PRESENT APK_UPDATE_FAILS
run_hook_start
RESTIC_APK_KEYS_DIR=$KEY_DIR
export RESTIC_APK_KEYS_DIR
is "hook refuses a symlinked private keys dir" 1 "$RC"
is "  and leaves the symlink target's decoy files intact" yes \
	"$([ -f "$case_dir/decoy-keys/decoy.pem" ] && [ -f "$case_dir/decoy-keys/luci-app-restic.pem" ] && [ ! -e "$case_dir/decoy-keys/openwrt-25.12.pem" ] && echo yes || echo no)"
has "  and logs why it refused" "$(cat "$LOG_LOG")" "symlink or not a directory"
is "  and makes no apk update or add" 0 "$(grep -cE '^apk (update|add)' "$APK_LOG" || true)"

# ---- 1.4.0: sysupgrade.conf keep lines, private keys dir and uninstall cleanup -------------
#
# Runs the shipped helper against a fake root so the exact add/idempotency/refresh/remove
# behaviour is exercised without touching /etc.

helper_root=$T/cases/helper-root
rm -rf "$helper_root"
mkdir -p "$helper_root/etc/apk/keys" "$helper_root/etc/apk/repositories.d" \
         "$helper_root/lib/apk/keys" "$helper_root/etc/restic/apk-keys" \
         "$helper_root/etc/restic/state" "$helper_root/etc/config" \
         "$helper_root/etc/init.d" "$helper_root/etc/rc.d" \
         "$helper_root/usr/share/luci-app-restic"
printf 'official key\n' > "$helper_root/etc/apk/keys/openwrt-25.12.pem"
printf 'official build key\n' > "$helper_root/lib/apk/keys/build.pem"
printf 'stale global copy\n' > "$helper_root/etc/apk/keys/luci-app-restic.pem"
cp "$SRC/root/etc/restic/apk-keys/luci-app-restic.pem" \
   "$helper_root/etc/restic/apk-keys/luci-app-restic.pem"
own_key_sha=$(sha256sum "$helper_root/etc/restic/apk-keys/luci-app-restic.pem" | cut -d' ' -f1)
printf '/etc/rc.local\n# user line\n' > "$helper_root/etc/sysupgrade.conf"
printf 'config\n' > "$helper_root/etc/config/restic"
printf 'pw\n' > "$helper_root/etc/restic/password"
printf 'env\n' > "$helper_root/etc/restic/env"
printf '{}\n' > "$helper_root/etc/restic/state/system.json"
printf 'feed\n' > "$helper_root/usr/share/luci-app-restic/feed"
printf 'old feed list\n' > "$helper_root/etc/apk/repositories.d/luci-app-restic.list"
printf 'hook\n' > "$helper_root/etc/init.d/luci-app-restic-reinstall"
ln -s ../init.d/luci-app-restic-reinstall "$helper_root/etc/rc.d/S99luci-app-restic-reinstall"

run_sysupgrade_helper() { # command
	LUCI_APP_RESTIC_ROOT="$helper_root" \
		sh "$SRC/root/usr/bin/luci-app-restic-feed" "$1"
}

run_sysupgrade_helper add
sg=$helper_root/etc/sysupgrade.conf
is "helper add keeps existing sysupgrade.conf lines" yes "$(grep -qxF '/etc/rc.local' "$sg" && echo yes || echo no)"
is "  and keeps comments" yes "$(grep -qxF '# user line' "$sg" && echo yes || echo no)"
is "  and has /etc/restic/ exactly once" 1 "$(grep -cxF '/etc/restic/' "$sg" || true)"
is "  and adds the hook once" 1 "$(grep -cxF '/etc/init.d/luci-app-restic-reinstall' "$sg" || true)"
is "  and adds the hook rc.d link once" 1 "$(grep -cxF '/etc/rc.d/S99luci-app-restic-reinstall' "$sg" || true)"
is "  and adds the feed URL file once" 1 "$(grep -cxF '/usr/share/luci-app-restic/feed' "$sg" || true)"
is "  and wraps its lines in a marked block" yes \
	"$(grep -qxF '# BEGIN luci-app-restic' "$sg" && grep -qxF '# END luci-app-restic' "$sg" && echo yes || echo no)"
sg_sha=$(sha256sum "$sg" | cut -d' ' -f1)
run_sysupgrade_helper add
is "helper add is idempotent: a second install changes nothing" "$sg_sha" "$(sha256sum "$sg" | cut -d' ' -f1)"

printf 'retired official key\n' > "$helper_root/etc/restic/apk-keys/retired-24.10.pem"
run_sysupgrade_helper refresh-keys
is "helper refresh-keys copies the official keys into the private dir" yes \
	"$([ -f "$helper_root/etc/restic/apk-keys/openwrt-25.12.pem" ] && [ -f "$helper_root/etc/restic/apk-keys/build.pem" ] && echo yes || echo no)"
is "  and removes a retired key from the private dir" no \
	"$([ -e "$helper_root/etc/restic/apk-keys/retired-24.10.pem" ] && echo yes || echo no)"
is "  and leaves our own public key unchanged" "$own_key_sha" \
	"$(sha256sum "$helper_root/etc/restic/apk-keys/luci-app-restic.pem" | cut -d' ' -f1)"
is "  and does not overwrite it with a stale global copy" no \
	"$(grep -qF 'stale global copy' "$helper_root/etc/restic/apk-keys/luci-app-restic.pem" && echo yes || echo no)"

# S2: the update subcommand refreshes keys first, then calls apk with both explicit options.
mkdir -p "$case_dir/update-bin"
cat > "$case_dir/update-bin/apk" <<'STUB'
#!/bin/sh
printf 'apk %s\n' "$*" >> "$UPDATE_APK_LOG"
exit 0
STUB
chmod +x "$case_dir/update-bin/apk"
UPDATE_APK_LOG=$case_dir/update-apk.log
export UPDATE_APK_LOG
printf 'https://feed.example/luci-app-restic/packages.adb\n' > "$helper_root/usr/share/luci-app-restic/feed"
printf 'retired again\n' > "$helper_root/etc/restic/apk-keys/retired-again.pem"
: > "$UPDATE_APK_LOG"
set +e
# shellcheck disable=SC2031
env PATH="$case_dir/update-bin:$PATH" LUCI_APP_RESTIC_ROOT="$helper_root" \
	sh "$SRC/root/usr/bin/luci-app-restic-feed" update > "$case_dir/update.out" 2>&1
RC=$?
set -e
is "helper update exits 0" 0 "$RC"
is "  and removes a retired key before updating" no \
	"$([ -e "$helper_root/etc/restic/apk-keys/retired-again.pem" ] && echo yes || echo no)"
is "  and calls apk with the private keys dir, feed URL and -u for both packages" \
	"apk --keys-dir $helper_root/etc/restic/apk-keys --repository https://feed.example/luci-app-restic/packages.adb add -u luci-app-restic restic" \
	"$(cat "$UPDATE_APK_LOG")"

run_sysupgrade_helper remove
is "helper remove takes the keep lines out of sysupgrade.conf" no \
	"$(grep -qE '^/(etc/restic/|usr/share/luci-app-restic/feed|etc/(init\.d/luci-app-restic-reinstall|rc\.d/S99luci-app-restic-reinstall))$' "$sg" && echo yes || echo no)"
is "  and removes our block markers" no \
	"$(grep -qE '^# (BEGIN|END) luci-app-restic$' "$sg" && echo yes || echo no)"
is "  and leaves the user's own lines in sysupgrade.conf" yes \
	"$(grep -qxF '/etc/rc.local' "$sg" && grep -qxF '# user line' "$sg" && echo yes || echo no)"
is "  and removes the private keys dir (ours plus official copies)" no \
	"$([ -e "$helper_root/etc/restic/apk-keys" ] && echo yes || echo no)"
is "  and removes an old global key" no \
	"$([ -e "$helper_root/etc/apk/keys/luci-app-restic.pem" ] && echo yes || echo no)"
is "  and removes an old repositories.d feed list" no \
	"$([ -e "$helper_root/etc/apk/repositories.d/luci-app-restic.list" ] && echo yes || echo no)"
is "  and removes the feed URL file" no \
	"$([ -e "$helper_root/usr/share/luci-app-restic/feed" ] && echo yes || echo no)"
is "  and removes the reinstall hook rc.d link" no \
	"$([ -e "$helper_root/etc/rc.d/S99luci-app-restic-reinstall" ] && echo yes || echo no)"
is "  and leaves /etc/config/restic alone" yes \
	"$([ -f "$helper_root/etc/config/restic" ] && echo yes || echo no)"
is "  and leaves the credentials in /etc/restic alone" yes \
	"$([ -f "$helper_root/etc/restic/password" ] && [ -f "$helper_root/etc/restic/env" ] && echo yes || echo no)"
is "  and leaves job state in /etc/restic/state alone" yes \
	"$([ -f "$helper_root/etc/restic/state/system.json" ] && echo yes || echo no)"

# S3: an administrator's own /etc/restic/ line survives install then uninstall.
printf '# admin comment\n/etc/restic/\n/var/backups\n' > "$sg"
run_sysupgrade_helper add
is "install leaves an admin's own /etc/restic/ line as the only copy" 1 "$(grep -cxF '/etc/restic/' "$sg" || true)"
is "  and still adds our other keep lines" 1 "$(grep -cxF '/usr/share/luci-app-restic/feed' "$sg" || true)"
run_sysupgrade_helper remove
is "uninstall leaves the admin's own /etc/restic/ line" 1 "$(grep -cxF '/etc/restic/' "$sg" || true)"
is "  and leaves the admin's other lines" yes \
	"$(grep -qxF '# admin comment' "$sg" && grep -qxF '/var/backups' "$sg" && echo yes || echo no)"
is "  and removes only our keep lines and markers" no \
	"$(grep -qE '^/(usr/share/luci-app-restic/feed|etc/(init\.d/luci-app-restic-reinstall|rc\.d/S99luci-app-restic-reinstall))$|^# (BEGIN|END) luci-app-restic$' "$sg" && echo yes || echo no)"

# M: a symlinked private keys dir must not be followed by refresh or removed by remove.
sym_root=$T/cases/symlink-root
decoy=$T/cases/decoy-keys
rm -rf "$sym_root" "$decoy"
mkdir -p "$sym_root/etc/restic" "$sym_root/etc/apk/keys" \
         "$sym_root/usr/share/luci-app-restic" "$decoy"
printf 'decoy\n' > "$decoy/decoy.pem"
printf 'ours\n' > "$decoy/luci-app-restic.pem"
printf 'official\n' > "$sym_root/etc/apk/keys/openwrt-25.12.pem"
printf 'feed\n' > "$sym_root/usr/share/luci-app-restic/feed"
printf '/etc/rc.local\n' > "$sym_root/etc/sysupgrade.conf"
ln -s "$decoy" "$sym_root/etc/restic/apk-keys"
set +e
sym_out=$(LUCI_APP_RESTIC_ROOT="$sym_root" \
	sh "$SRC/root/usr/bin/luci-app-restic-feed" refresh-keys 2>&1)
RC=$?
set -e
is "helper refresh-keys refuses a symlinked private keys dir" 1 "$RC"
has "  and logs why" "$sym_out" "symlink or not a directory"
is "  and leaves the symlink target's decoy files intact" yes \
	"$([ -f "$decoy/decoy.pem" ] && [ -f "$decoy/luci-app-restic.pem" ] && [ ! -e "$decoy/openwrt-25.12.pem" ] && echo yes || echo no)"
set +e
sym_out=$(LUCI_APP_RESTIC_ROOT="$sym_root" \
	sh "$SRC/root/usr/bin/luci-app-restic-feed" remove 2>&1)
RC=$?
set -e
has "helper remove refuses a symlinked private keys dir" "$sym_out" "not removing"
has "  and says it is a symlink or not a directory" "$sym_out" "symlink or not a directory"
is "  and leaves the symlink and its target's files intact" yes \
	"$([ -L "$sym_root/etc/restic/apk-keys" ] && [ -f "$decoy/decoy.pem" ] && [ -f "$decoy/luci-app-restic.pem" ] && [ ! -e "$decoy/openwrt-25.12.pem" ] && echo yes || echo no)"

# Nit: an unmatched BEGIN must leave /etc/sysupgrade.conf unchanged and be logged.
printf '# admin first\n# BEGIN luci-app-restic\n/etc/restic/\n/after-the-begin\n' > "$sg"
malformed_sha=$(sha256sum "$sg" | cut -d' ' -f1)
set +e
malformed_out=$(run_sysupgrade_helper remove 2>&1)
RC=$?
set -e
is "helper remove refuses an unmatched BEGIN block" 1 "$RC"
is "  and leaves sysupgrade.conf byte-for-byte unchanged" "$malformed_sha" \
	"$(sha256sum "$sg" | cut -d' ' -f1)"
has "  and logs the malformed block" "$malformed_out" "malformed sysupgrade.conf block"
is "  and keeps lines that followed the unmatched BEGIN" yes \
	"$(grep -qxF '/after-the-begin' "$sg" && echo yes || echo no)"

# ---- 1.4.0: package feed files, private keys, sysupgrade wiring and docs -------------------

file_has "the hook is enabled at install" "$SRC/root/etc/uci-defaults/40_luci-app-restic" "/etc/init.d/luci-app-restic-reinstall enable"
file_has "keep.d lists /etc/restic/ (credentials, state, private keys)" "$SRC/root/lib/upgrade/keep.d/luci-app-restic" "/etc/restic/"
file_has "keep.d lists the feed URL file" "$SRC/root/lib/upgrade/keep.d/luci-app-restic" "/usr/share/luci-app-restic/feed"
file_has "keep.d lists the hook script" "$SRC/root/lib/upgrade/keep.d/luci-app-restic" "/etc/init.d/luci-app-restic-reinstall"
file_has "keep.d lists the hook's rc.d link" "$SRC/root/lib/upgrade/keep.d/luci-app-restic" "/etc/rc.d/S99luci-app-restic-reinstall"
not_has "keep.d no longer lists a repositories.d feed list" "$(cat "$SRC/root/lib/upgrade/keep.d/luci-app-restic")" "/etc/apk/repositories.d/"
not_has "keep.d no longer lists a global /etc/apk/keys key" "$(cat "$SRC/root/lib/upgrade/keep.d/luci-app-restic")" "/etc/apk/keys/"
file_has "the package ships the feed URL file" "$SRC/root/usr/share/luci-app-restic/feed" "farmall856.github.io/luci-app-restic/packages.adb"
is "  and does not ship a repositories.d feed list" no "$([ -e "$SRC/root/etc/apk/repositories.d/luci-app-restic.list" ] && echo yes || echo no)"
is "the package ships the public signing key in the private keys dir" yes \
	"$([ -s "$SRC/root/etc/restic/apk-keys/luci-app-restic.pem" ] && echo yes || echo no)"
is "  and no longer ships it in /etc/apk/keys" no \
	"$([ -e "$SRC/root/etc/apk/keys/luci-app-restic.pem" ] && echo yes || echo no)"
file_has "uci-defaults removes a legacy repositories.d feed list" \
	"$SRC/root/etc/uci-defaults/40_luci-app-restic" "repositories.d/luci-app-restic.list"
file_has "uci-defaults removes a legacy global key" \
	"$SRC/root/etc/uci-defaults/40_luci-app-restic" "/etc/apk/keys/luci-app-restic.pem"
file_has "uci-defaults refreshes the private keys dir" \
	"$SRC/root/etc/uci-defaults/40_luci-app-restic" "refresh-keys"
file_has "uci-defaults adds the sysupgrade.conf keep lines" \
	"$SRC/root/etc/uci-defaults/40_luci-app-restic" "luci-app-restic-feed add"
file_has "the hook reads the feed URL file" \
	"$SRC/root/etc/init.d/luci-app-restic-reinstall" "/usr/share/luci-app-restic/feed"
file_has "  and passes --repository" \
	"$SRC/root/etc/init.d/luci-app-restic-reinstall" "--repository"
file_has "  and passes --keys-dir" \
	"$SRC/root/etc/init.d/luci-app-restic-reinstall" "--keys-dir"
file_has "the Makefile has a postrm that removes only our marked sysupgrade block" "$SRC/Makefile" "Package/luci-app-restic/postrm"
file_has "  and recognises our begin marker" "$SRC/Makefile" "# BEGIN luci-app-restic"
file_has "  and recognises our end marker" "$SRC/Makefile" "# END luci-app-restic"
file_has "  and refuses to rm -rf a symlinked keys dir" "$SRC/Makefile" "[ -L /etc/restic/apk-keys ]"
file_has "  and removes the private keys dir" "$SRC/Makefile" "rm -rf /etc/restic/apk-keys"
file_has "  and logs a malformed sysupgrade.conf block without editing it" "$SRC/Makefile" "malformed sysupgrade.conf block"
file_has "  and removes the feed URL file" "$SRC/Makefile" "rm -f /usr/share/luci-app-restic/feed"
file_has "uninstall.sh calls the helper remove" "$SRC/uninstall.sh" "luci-app-restic-feed remove"
file_has "  and guards against a symlinked keys dir" "$SRC/uninstall.sh" "[ -L /etc/restic/apk-keys ]"
file_has "  and removes the feed URL file" "$SRC/uninstall.sh" "/usr/share/luci-app-restic/feed"
is "  and never rm -rf's the whole /etc/restic dir" no \
	"$(grep -qE 'rm -rf /etc/restic([[:space:]]|$)' "$SRC/uninstall.sh" && echo yes || echo no)"
file_has "README documents the feed update command" "$SRC/README.md" "luci-app-restic-feed update"
file_has "  with the private keys dir" "$SRC/README.md" "--keys-dir /etc/restic/apk-keys"
file_has "README documents the one-command owut upgrade" "$SRC/README.md" "owut upgrade --remove luci-app-restic,restic"
not_has "README no longer moves a feed list out of repositories.d" "$SRC/README.md" "mv /etc/apk/repositories.d/luci-app-restic.list"
file_has "the Overview page shows the update command" \
	"$SRC/htdocs/luci-static/resources/view/restic/overview.js" \
	"luci-app-restic-feed update"
not_has "  and no longer shows a bare apk add -u command without refreshing keys" \
	"$(cat "$SRC/htdocs/luci-static/resources/view/restic/overview.js")" "apk add -u --repository"
file_has "the feed helper has the update subcommand" "$SRC/root/usr/bin/luci-app-restic-feed" "update_packages"
file_has "  and passes the private keys dir and feed URL to apk" \
	"$SRC/root/usr/bin/luci-app-restic-feed" \
	"apk --keys-dir \"\$KEY_DIR\" --repository \"\$url\" add -u luci-app-restic restic"
file_has "install.sh installs the helper" "$SRC/install.sh" "usr/bin/luci-app-restic-feed"
file_has "install.sh installs the feed URL file" "$SRC/install.sh" "usr/share/luci-app-restic/feed"
file_has "uninstall.sh removes the helper" "$SRC/uninstall.sh" "/usr/bin/luci-app-restic-feed"
file_has "build.sh signs the apk with the stable key" "$SRC/build.sh" "adbsign --sign-key"
file_has "build-feed.sh builds the signed index" "$SRC/scripts/build-feed.sh" "mkndx --sign-key"

# ---- summary ------------------------------------------------------------------------------

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" != 0 ]; then
	printf 'scratch kept in %s\n' "$T"
	exit 1
fi
[ "$KEEP" = 1 ] || rm -rf "$T"
exit 0
