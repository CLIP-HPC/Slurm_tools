#!/usr/bin/env bash
#
# Test the CBE job_submit.lua plugin by submitting jobs with sbatch and checking
# whether slurmctld accepts or rejects them as expected.
# The plugin logic is also tested without a cluster by tests/job_submit_test.lua.
#
# All batch jobs are submitted with --hold, so they will never run,
# and every job submitted by this script is cancelled when the script exits.
#
# Usage: test_job_submit.sh [-l] [-i] [-v] [-f job_submit.lua] [-h]
#   -l  Only list the partitions and check them against job_submit.lua (no jobs are submitted)
#   -i  Also run interactive tests with salloc (these may allocate nodes briefly)
#   -v  Verbose: print the sbatch output for every test (default: only for failed tests)
#   -f  The job_submit.lua file with the policy settings
#       (default: job_submit.lua next to this script, otherwise /etc/slurm/job_submit.lua)
#   -h  Print this help
#
# The partition names are taken from "scontrol show partitions", and each partition is matched
# with the "partitions" table in job_submit.lua, where "g" matches the partitions g and g_*.
# The policy settings (memory floors, QOS names, reservations) are read from job_submit.lua.
#
# Environment variables may override the automatic choices, for example:
#   ACCOUNT=myaccount P_GPU=g ./test_job_submit.sh
# Variables: ACCOUNT P_CPU P_HIGHMEM P_GPU GPU_TYPE
#
# NOTE: Run this script as a normal user: job_submit.lua does not check any jobs submitted by root.

JOB_NAME="test_job_submit"
LIST_ONLY=0
INTERACTIVE=0
VERBOSE=0
LUA_FILE=""

usage() {
	sed -n '3,26p' "$0" | sed 's/^# \{0,1\}//'
	exit "${1:-0}"
}

while getopts "livf:h" opt; do
	case $opt in
		l) LIST_ONLY=1 ;;
		i) INTERACTIVE=1 ;;
		v) VERBOSE=1 ;;
		f) LUA_FILE=$OPTARG ;;
		h) usage 0 ;;
		*) usage 1 ;;
	esac
done

if [ "$(id -u)" -eq 0 ]; then
	echo "ERROR: Do not run this script as root: job_submit.lua does not check jobs submitted by root" >&2
	exit 1
fi

#
# Read the "partitions" table and the policy settings from job_submit.lua
#
if [ -z "$LUA_FILE" ]; then
	LUA_FILE="$(dirname "$0")/job_submit.lua"
	[ -f "$LUA_FILE" ] || LUA_FILE=/etc/slurm/job_submit.lua
fi
if [ ! -f "$LUA_FILE" ]; then
	echo "ERROR: Cannot find the file $LUA_FILE" >&2
	exit 1
fi
# Each line of PATTERNS is: "pattern has_gpus", such as "g true"
mapfile -t PATTERNS < <(sed -En '/^(local )?partitions *= *\{/,/^\}/p' "$LUA_FILE" | grep -v '^[[:space:]]*--' |
	sed -En 's/.*partition="([^"]+)".*has_gpus=(true|false).*/\1 \2/p')
if [ ${#PATTERNS[@]} -eq 0 ]; then
	echo "ERROR: No partitions table found in $LUA_FILE" >&2
	exit 1
fi

# Print the value of a numeric setting such as "local maxargc=10" or "min_mem_per_node=204800," in job_submit.lua
lua_setting() {
	sed -En "s/^[[:space:]]*(local[[:space:]]+)?$1[[:space:]]*=[[:space:]]*([0-9]+).*/\2/p" "$LUA_FILE" | head -1
}
# Print the value of a string setting such as 'default_qos="short"' in job_submit.lua
lua_string() {
	sed -En "s/^[[:space:]]*(local[[:space:]]+)?$1[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\2/p" "$LUA_FILE" | head -1
}
MAXARGC=$(lua_setting maxargc)			# Limits of the job script arguments in check_arg_list()
MAXARGLEN=$(lua_setting maxarglen)
DEFAULT_QOS=$(lua_string default_qos)
INTERACTIVE_QOS=$(lua_string qos)		# interactive.qos
INTERACTIVE_MAX_TIME=$(lua_setting interactive_max_time)
HIGHMEM_PATTERN=$(lua_string partition)		# highmem.partition
HIGHMEM_MIN_MEM=$(lua_setting min_mem_per_node)	# MB
HIGHMEM_INTERACTIVE_MIN_MEM=$(lua_setting interactive_min_mem_per_node)
HIGHMEM_CORES=$(lua_setting cores_per_node)
for var in DEFAULT_QOS INTERACTIVE_QOS INTERACTIVE_MAX_TIME HIGHMEM_PATTERN HIGHMEM_MIN_MEM \
	HIGHMEM_INTERACTIVE_MIN_MEM HIGHMEM_CORES; do
	if [ -z "${!var}" ]; then
		echo "ERROR: The setting for $var was not found in $LUA_FILE" >&2
		exit 1
	fi
done

# Print "pattern has_gpus" for a partition name (the name itself, or a pattern followed by "_",
# as in partition_matches() in job_submit.lua), or return 1 if the partition is not listed in job_submit.lua
pattern_of() {
	local line pat
	for line in "${PATTERNS[@]}"; do
		pat=${line%% *}
		if [[ $1 == "$pat" || $1 == "${pat}_"* ]]; then
			echo "$line"
			return 0
		fi
	done
	return 1
}

#
# Read the partitions from slurmctld
#
declare -A STATE
ALL_PARTITIONS=()
DEFAULT_PARTITION=""
while read -r line; do
	name=$(grep -oP 'PartitionName=\K[^ ]+' <<< "$line")
	[ -z "$name" ] && continue
	ALL_PARTITIONS+=("$name")
	STATE[$name]=$(grep -oP ' State=\K[^ ]+' <<< "$line")
	grep -q ' Default=YES' <<< "$line" && DEFAULT_PARTITION=$name
done < <(scontrol show partitions --oneliner)
if [ ${#ALL_PARTITIONS[@]} -eq 0 ]; then
	echo "ERROR: No partitions found by: scontrol show partitions" >&2
	exit 1
fi

#
# Select a partition for each kind of test, preferring the shortest partition name (g rather than g_long).
# Environment variables override these choices.
#
shorter() { [ -z "$1" ] || [ ${#2} -lt ${#1} ]; }
cpu="" highmem="" gpu=""
for p in "${ALL_PARTITIONS[@]}"; do
	line=$(pattern_of "$p") || continue
	read -r pat has_gpus <<< "$line"
	[ "${STATE[$p]}" = UP ] || continue
	if [ "$has_gpus" = true ]; then
		shorter "$gpu" "$p" && gpu=$p
	elif [ "$pat" = "$HIGHMEM_PATTERN" ]; then
		shorter "$highmem" "$p" && highmem=$p
	else
		shorter "$cpu" "$p" && cpu=$p
	fi
done
P_CPU=${P_CPU:-$cpu}
P_HIGHMEM=${P_HIGHMEM:-$highmem}
P_GPU=${P_GPU:-$gpu}
# A GPU type (such as nvidia_b200 in "gpu:nvidia_b200:4(S:0-1)") from the GRES of the P_GPU nodes
if [ -z "${GPU_TYPE+set}" ] && [ -n "$P_GPU" ]; then
	GPU_TYPE=$(sinfo -h -p "$P_GPU" -o %G | sed -En 's/.*gpu:([A-Za-z][^:,(]*):[0-9].*/\1/p' | head -1)
fi
# The interactive reservations in job_submit.lua (interactive.reservations), such as c="interactive"
RESV_CPU=$(lua_string "$P_CPU")
RESV_GPU=$(lua_string "$P_GPU")

#
# Test framework
#
TMPDIR_TEST=$(mktemp -d)
SCRIPT="$TMPDIR_TEST/job.sh"
printf '#!/bin/bash\nhostname\n' > "$SCRIPT"
STDERR="$TMPDIR_TEST/stderr"
: > "$STDERR"

JOBS=()		# Job IDs submitted by this script
TEST_NO=0	# Test number: job names are ${JOB_NAME}_${TEST_NO} so that slurmctld.log lines can be identified
REJECTED=()	# "number|job name|description" of the tests where a job was rejected as expected
NPASS=0
NFAIL=0
NSKIP=0
NWARN=0

cleanup() {
	if [ ${#JOBS[@]} -gt 0 ]; then
		scancel "${JOBS[@]}" 2>/dev/null
	fi
	if [ $INTERACTIVE -eq 1 ]; then
		scancel --user="$USER" --name="${JOB_NAME}_interactive" 2>/dev/null
	fi
	rm -rf "$TMPDIR_TEST"
}
trap cleanup EXIT

pass() {
	NPASS=$((NPASS + 1))
	echo "PASS: $1"
	[ $VERBOSE -eq 1 ] && sed 's/^/      | /' "$STDERR"
}

fail() {
	NFAIL=$((NFAIL + 1))
	echo "FAIL: $1"
	sed 's/^/      | /' "$STDERR"
}

warn() {
	NWARN=$((NWARN + 1))
	echo "WARNING: $1"
	sed 's/^/      | /' "$STDERR"
}

skip() {
	NSKIP=$((NSKIP + 1))
	echo "SKIP: $1"
}

# Usage: have "description" VARIABLE... returns 1 (and prints SKIP) if any of the variables is empty
have() {
	local desc=$1 var
	shift
	for var in "$@"; do
		if [ -z "${!var}" ]; then
			skip "$desc (no value for $var)"
			return 1
		fi
	done
	return 0
}

# Start a new numbered test
next_test() {
	TEST_NO=$((TEST_NO + 1))
	: > "$STDERR"
}

# Submit a held job.  Usage: submit [sbatch options...] [-- script arguments...]
# Sets RC (sbatch exit code), JOBID (empty if the job was rejected) and NAME (the job name used).
submit() {
	local opts=() args=()
	NAME="${JOB_NAME}_${TEST_NO}"
	while [ $# -gt 0 ]; do
		if [ "$1" = "--" ]; then
			shift
			args=("$@")
			break
		fi
		case $1 in
			-J) NAME=$2 ;;			# The test gives its own job name
			--job-name=*) NAME=${1#*=} ;;
		esac
		opts+=("$1")
		shift
	done
	local out
	# Our job name is given first, so that a -J option in the test overrides it
	out=$(sbatch --hold --parsable --job-name="${JOB_NAME}_${TEST_NO}" ${ACCOUNT:+--account="$ACCOUNT"} \
		"${opts[@]}" "$SCRIPT" "${args[@]}" 2>"$STDERR")
	RC=$?
	JOBID=""
	if [ $RC -eq 0 ]; then
		JOBID=${out%%;*}	# --parsable prints "jobid" or "jobid;cluster"
		JOBS+=("$JOBID")
		echo "(job $JOBID)" >> "$STDERR"
	fi
}

# Usage: expect accept|reject "description" [sbatch options...] [-- script arguments...]
expect() {
	local want=$1 desc="$2"
	shift 2
	next_test
	submit "$@"
	if { [ "$want" = accept ] && [ $RC -eq 0 ]; } || { [ "$want" = reject ] && [ $RC -ne 0 ]; }; then
		pass "[$TEST_NO] $desc"
		[ "$want" = reject ] && REJECTED+=("$TEST_NO|$NAME|$desc")
	else
		fail "[$TEST_NO] $desc (expected $want, sbatch exit code $RC)"
	fi
}

# Usage: expect_field FIELD VALUE "description" [sbatch options...]
# The job must be accepted, and "scontrol show job" must show FIELD=VALUE (for example QOS=c_short)
expect_field() {
	local field=$1 want=$2 desc="$3"
	shift 3
	next_test
	submit "$@"
	if [ $RC -ne 0 ]; then
		fail "[$TEST_NO] $desc (expected accept with $field=$want, sbatch exit code $RC)"
		return
	fi
	local value
	value=$(scontrol show job "$JOBID" | grep -oP "(^| )$field=\K[^ ]+" | head -1)
	if [ "$value" = "$want" ]; then
		pass "[$TEST_NO] $desc"
	else
		fail "[$TEST_NO] $desc (expected $field=$want, got $field=$value)"
	fi
}

# Usage: expect_message accept|reject yes|no "pattern" "description" [sbatch options...]
# The job must be accepted or rejected, and sbatch must (yes) or must not (no) print a line matching the pattern
expect_message() {
	local want=$1 printed=$2 pattern=$3 desc="$4" found=no
	shift 4
	next_test
	submit "$@"
	grep -qE -- "$pattern" "$STDERR" && found=yes
	if { [ "$want" = accept ] && [ $RC -ne 0 ]; } || { [ "$want" = reject ] && [ $RC -eq 0 ]; }; then
		fail "[$TEST_NO] $desc (expected $want, sbatch exit code $RC)"
	elif [ "$found" != "$printed" ]; then
		fail "[$TEST_NO] $desc (message \"$pattern\" printed: $found, expected: $printed)"
	else
		pass "[$TEST_NO] $desc"
		[ "$want" = reject ] && REJECTED+=("$TEST_NO|$NAME|$desc")
	fi
}

# Usage: expect_modify accept|reject "description" scontrol-update-arguments...
# Submits a held job with the sbatch options in the array MODIFY_JOB (default: a job in P_CPU)
# and modifies it with "scontrol update job=JOBID ..."
expect_modify() {
	local want=$1 desc="$2"
	shift 2
	next_test
	if [ ${#MODIFY_JOB[@]} -eq 0 ]; then
		MODIFY_JOB=(-p "$P_CPU" -n 1 -t 60)
	fi
	submit "${MODIFY_JOB[@]}"
	if [ $RC -ne 0 ]; then
		fail "[$TEST_NO] $desc (could not submit the job to be modified)"
		return
	fi
	scontrol update job="$JOBID" "$@" 2>>"$STDERR"
	RC=$?
	if { [ "$want" = accept ] && [ $RC -eq 0 ]; } || { [ "$want" = reject ] && [ $RC -ne 0 ]; }; then
		pass "[$TEST_NO] $desc"
	else
		fail "[$TEST_NO] $desc (expected $want, scontrol exit code $RC)"
	fi
}

section() {
	echo
	echo "=== $1 ==="
}

#
# 0. Compare the partitions in slurmctld with the partitions table in job_submit.lua
#
section "0. Partitions in slurmctld compared to $LUA_FILE"
printf "%-20s %-6s %-10s %-8s\n" Partition State Pattern has_gpus
for p in "${ALL_PARTITIONS[@]}"; do
	if line=$(pattern_of "$p"); then
		read -r pat has_gpus <<< "$line"
	else
		pat="UNLISTED" has_gpus="-"
	fi
	printf "%-20s %-6s %-10s %-8s\n" "$p" "${STATE[$p]}" "$pat" "$has_gpus"
done
echo
for p in "${ALL_PARTITIONS[@]}"; do
	: > "$STDERR"
	# Partitions which are not listed in job_submit.lua (such as grid) have no GPU or memory policy
	line=$(pattern_of "$p") || continue
	read -r pat has_gpus <<< "$line"
	# Does any node of the partition have GPUs (for example "gpu:nvidia_b200:4(S:0-1)")?
	node_gpus=false
	sinfo -h -p "$p" -o %G | grep -q 'gpu' && node_gpus=true
	if [ "$node_gpus" = "$has_gpus" ]; then
		pass "Partition $p: has_gpus=$has_gpus matches the nodes"
	else
		sinfo -h -p "$p" -o '%N %G' | sed 's/^/sinfo: /' > "$STDERR"
		fail "Partition $p: has_gpus=$has_gpus in pattern $pat does not match the nodes"
	fi
done

echo
echo "Selected partitions for the tests:"
echo "  P_CPU=$P_CPU  P_HIGHMEM=$P_HIGHMEM  P_GPU=$P_GPU  GPU_TYPE=$GPU_TYPE  default partition=$DEFAULT_PARTITION"
echo "Settings in job_submit.lua:"
echo "  default_qos=$DEFAULT_QOS  interactive QOS=$INTERACTIVE_QOS  interactive_max_time=$INTERACTIVE_MAX_TIME minutes"
echo "  interactive reservations: $P_CPU=${RESV_CPU:-(none)}  $P_GPU=${RESV_GPU:-(none)}"
echo "  $HIGHMEM_PATTERN: min_mem_per_node=$HIGHMEM_MIN_MEM MB (interactive $HIGHMEM_INTERACTIVE_MIN_MEM MB), $HIGHMEM_CORES cores per node"
echo "  maxargc=${MAXARGC:-(not found)} maxarglen=${MAXARGLEN:-(not found)}"

if [ $LIST_ONLY -eq 1 ]; then
	echo
	echo "Summary: $NPASS passed, $NFAIL failed, $NWARN warnings"
	[ $NFAIL -eq 0 ]
	exit
fi
if [ -z "$P_CPU" ]; then
	echo "ERROR: No CPU partition in state UP was found for the tests" >&2
	exit 1
fi

# Remember the size of slurmctld.log (if we can read it) so that we can find the log lines of this test run
LOGFILE=$(scontrol show config | grep -oP '^SlurmctldLogFile\s*=\s*\K\S+')
LOG_OFFSET=""
if [ -n "$LOGFILE" ] && [ -r "$LOGFILE" ]; then
	LOG_OFFSET=$(stat -c %s "$LOGFILE")
fi

section "Does the plugin run for sbatch --test-only?"
sbatch --test-only ${ACCOUNT:+--account="$ACCOUNT"} -p "$P_CPU" -n 1 --mem=0 "$SCRIPT" >"$STDERR" 2>&1
if grep -q "not allowed" "$STDERR"; then
	echo "INFO: Yes, job_submit.lua is called for --test-only"
else
	echo "INFO: No, job_submit.lua is NOT called for --test-only (use --hold for testing)"
fi

section "1. Partitions, QOS and time limit"
if have "No partition specified" DEFAULT_PARTITION; then
	expect_field Partition "$DEFAULT_PARTITION" "No partition specified: default partition" -n 1 -t 60
	expect_field QOS "${DEFAULT_PARTITION}_$DEFAULT_QOS" "No partition and no QOS specified: default QOS" -n 1 -t 60
fi
expect_field QOS "${P_CPU}_$DEFAULT_QOS" "No QOS specified in $P_CPU" -p "$P_CPU" -n 1 -t 60
expect_field QOS "${P_CPU}_$DEFAULT_QOS" "--qos=$DEFAULT_QOS gets the partition prefix" -p "$P_CPU" -n 1 -t 60 --qos="$DEFAULT_QOS"
expect_field QOS "${P_CPU}_$DEFAULT_QOS" "--qos=${P_CPU}_$DEFAULT_QOS is kept" -p "$P_CPU" -n 1 -t 60 --qos="${P_CPU}_$DEFAULT_QOS"
expect reject "Invalid partition" -p nonexistent_partition -n 1 -t 60
expect_message accept yes "No --time specified" "Warning without --time" -p "$P_CPU" -n 1
expect_message accept no "No --time specified" "No warning with --time" -p "$P_CPU" -n 1 -t 60

section "2. Interactive QOS and reservations (batch jobs with --qos=$INTERACTIVE_QOS)"
expect_field QOS "$INTERACTIVE_QOS" "--qos=$INTERACTIVE_QOS has no partition prefix" \
	-p "$P_CPU" -n 1 -t 60 --qos="$INTERACTIVE_QOS"
if have "Interactive reservation in $P_CPU" RESV_CPU; then
	expect_field Reservation "$RESV_CPU" "--qos=$INTERACTIVE_QOS in $P_CPU gets reservation $RESV_CPU" \
		-p "$P_CPU" -n 1 -t 60 --qos="$INTERACTIVE_QOS"
	expect_field QOS "$INTERACTIVE_QOS" "--reservation=$RESV_CPU gets QOS $INTERACTIVE_QOS" \
		-p "$P_CPU" -n 1 -t 60 --reservation="$RESV_CPU"
fi
if have "Interactive reservation in the GPU partition" P_GPU RESV_GPU; then
	expect_field Reservation "$RESV_GPU" "--qos=$INTERACTIVE_QOS in $P_GPU gets reservation $RESV_GPU" \
		-p "$P_GPU" -n 1 -t 60 --gpus=1 --qos="$INTERACTIVE_QOS"
fi

section "3. GPUs"
expect accept "-c 4 in CPU partition (tres_per_task without GPUs)" -p "$P_CPU" -n 1 -c 4 -t 60
if have "GPU partition tests" P_GPU; then
	expect reject "GPU partition $P_GPU without GPUs" -p "$P_GPU" -n 1 -t 60
	expect reject "Partitions $P_CPU,$P_GPU without GPUs" -p "$P_CPU,$P_GPU" -n 1 -t 60
	expect accept "--gres=gpu:1" -p "$P_GPU" -n 1 -t 60 --gres=gpu:1
	expect accept "--gpus=1" -p "$P_GPU" -n 1 -t 60 --gpus=1
	expect accept "--gpus-per-task=1 with -n 2" -p "$P_GPU" -n 2 -t 60 --gpus-per-task=1
	expect reject "--gpus-per-task=1 without --ntasks" -p "$P_GPU" -t 60 --gpus-per-task=1
	expect accept "--gres=gpu:1 -c 2 without --ntasks" -p "$P_GPU" -t 60 --gres=gpu:1 -c 2
	expect reject "--gres=gpu:0" -p "$P_GPU" -n 1 -t 60 --gres=gpu:0
	expect reject "--gpus=0" -p "$P_GPU" -n 1 -t 60 --gpus=0
	if [ -n "$GPU_TYPE" ]; then
		expect accept "--gres=gpu:$GPU_TYPE:1" -p "$P_GPU" -n 1 -t 60 --gres=gpu:"$GPU_TYPE":1
	fi
	expect accept "--mem=10G in GPU partition $P_GPU" -p "$P_GPU" -n 1 -t 60 --gpus=1 --mem=10G
	expect accept "--mem-per-gpu=10G in GPU partition $P_GPU" -p "$P_GPU" -n 1 -t 60 --gpus=1 --mem-per-gpu=10G
	expect reject "--exclusive in $P_GPU without GPUs" -p "$P_GPU" -n 1 -t 60 --exclusive
fi

section "4. Memory"
expect reject "--mem=0" -p "$P_CPU" -n 1 -t 60 --mem=0
expect reject "--mem-per-cpu=0" -p "$P_CPU" -n 1 -t 60 --mem-per-cpu=0
if have "--mem-per-gpu tests" P_GPU; then
	expect reject "--mem-per-gpu=0" -p "$P_GPU" -n 1 -t 60 --gpus=1 --mem-per-gpu=0
fi
expect_message accept yes "--exclusive allocates all memory" "--exclusive with --mem=8G: the memory request is ignored" \
	-p "$P_CPU" -n 1 -t 60 --exclusive --mem=8G
expect reject "--exclusive with --mem=0" -p "$P_CPU" -n 1 -t 60 --exclusive --mem=0
# The hint to use the high-memory partition: a single-node job with a high memory/core ratio
# which requests at least the memory floor of the high-memory partition
M=$HIGHMEM_MIN_MEM
expect_message accept yes "'$HIGHMEM_PATTERN' partition" "--mem=${M}M with 1 CPU in $P_CPU suggests $HIGHMEM_PATTERN" \
	-p "$P_CPU" -n 1 -t 60 --mem="${M}M"
expect_message accept no "'$HIGHMEM_PATTERN' partition" "--mem=8G with 1 CPU in $P_CPU does not suggest $HIGHMEM_PATTERN" \
	-p "$P_CPU" -n 1 -t 60 --mem=8G
if have "High-memory partition tests" P_HIGHMEM; then
	# Memory per CPU: the floor per node divided by the cores per node (rounded up for the accepted job)
	C=$(( (M + HIGHMEM_CORES - 1) / HIGHMEM_CORES ))
	MI=$HIGHMEM_INTERACTIVE_MIN_MEM
	expect reject "$P_HIGHMEM without --mem" -p "$P_HIGHMEM" -n 1 -t 60
	expect accept "$P_HIGHMEM with --mem=${M}M (the floor)" -p "$P_HIGHMEM" -n 1 -t 60 --mem="${M}M"
	expect_message reject yes "requested $((M / 2)) MB" "$P_HIGHMEM with --mem=$((M / 2))M" \
		-p "$P_HIGHMEM" -n 1 -t 60 --mem="$((M / 2))M"
	expect reject "$P_CPU,$P_HIGHMEM with --mem=$((M / 2))M" -p "$P_CPU,$P_HIGHMEM" -n 1 -t 60 --mem="$((M / 2))M"
	expect accept "$P_HIGHMEM with --mem-per-cpu=${C}M" -p "$P_HIGHMEM" -n 1 -t 60 --mem-per-cpu="${C}M"
	expect reject "$P_HIGHMEM with --mem-per-cpu=$((C / 2))M" -p "$P_HIGHMEM" -n 1 -t 60 --mem-per-cpu="$((C / 2))M"
	expect accept "$P_HIGHMEM with --exclusive and without --mem" -p "$P_HIGHMEM" -n 1 -t 60 --exclusive
	# Interactive sessions have a lower floor
	expect accept "$P_HIGHMEM with --qos=$INTERACTIVE_QOS and --mem=${MI}M (the interactive floor)" \
		-p "$P_HIGHMEM" -n 1 -t 60 --qos="$INTERACTIVE_QOS" --mem="${MI}M"
	expect reject "$P_HIGHMEM with --qos=$INTERACTIVE_QOS and --mem=$((MI / 2))M" \
		-p "$P_HIGHMEM" -n 1 -t 60 --qos="$INTERACTIVE_QOS" --mem="$((MI / 2))M"
	expect_message reject yes "memory per cpu of at least [0-9]+ MB" \
		"$P_HIGHMEM with --qos=$INTERACTIVE_QOS and --mem-per-cpu=$((MI / HIGHMEM_CORES / 2))M" \
		-p "$P_HIGHMEM" -n 1 -t 60 --qos="$INTERACTIVE_QOS" --mem-per-cpu="$((MI / HIGHMEM_CORES / 2))M"
fi

section "5. Job name and script arguments"
expect reject "Reserved job name MAINT" -p "$P_CPU" -n 1 -t 60 -J MAINT
# check_arg_list() in job_submit.lua: argc counts the job script as well as its arguments,
# so maxargc arguments means argc <= maxargc+1.  The argument length is the sum of (length + 1) of
# each argument, which must be <= maxarglen, so a single argument may have maxarglen-1 characters.
if [ -n "$MAXARGC" ]; then
	mapfile -t ARGS < <(seq 1 "$MAXARGC")
	expect accept "$MAXARGC script arguments (argc=$((MAXARGC + 1)))" -p "$P_CPU" -n 1 -t 60 -- "${ARGS[@]}"
	ARGS+=("$((MAXARGC + 1))")
	expect reject "$((MAXARGC + 1)) script arguments (argc=$((MAXARGC + 2)))" -p "$P_CPU" -n 1 -t 60 -- "${ARGS[@]}"
else
	skip "Number of script arguments (maxargc not found in $LUA_FILE)"
fi
# Linux limits a single command line argument to 128 kB (MAX_ARG_STRLEN)
if [ -n "$MAXARGLEN" ] && [ "$MAXARGLEN" -le 131072 ]; then
	# A string of N characters "x"
	xstring() { printf "%$1s" "" | tr ' ' x; }
	expect accept "Script argument of $((MAXARGLEN - 1)) characters (length=$MAXARGLEN)" \
		-p "$P_CPU" -n 1 -t 60 -- "$(xstring $((MAXARGLEN - 1)))"
	expect reject "Script argument of $MAXARGLEN characters (length=$((MAXARGLEN + 1)))" \
		-p "$P_CPU" -n 1 -t 60 -- "$(xstring "$MAXARGLEN")"
elif [ -n "$MAXARGLEN" ]; then
	skip "Length of script arguments (maxarglen=$MAXARGLEN exceeds the Linux limit of a single argument)"
else
	skip "Length of script arguments (maxarglen not found in $LUA_FILE)"
fi

section "6. Job modification"
if have "Change partition" P_HIGHMEM; then
	expect_modify reject "Change partition" partition="$P_HIGHMEM"
fi
expect_modify reject "Change number of nodes" numnodes=2
expect_modify reject "Change job name to MAINT" name=MAINT
expect_modify accept "Reduce time limit" timelimit=10
if have "Change the GPUs of a job in the GPU partition" P_GPU; then
	MODIFY_JOB=(-p "$P_GPU" -n 1 --gres=gpu:1 -t 60)
	expect_modify reject "Change GPUs to gpu:0 in GPU partition $P_GPU" TresPerNode=gres/gpu:0
	expect_modify accept "Reduce time limit in GPU partition $P_GPU" timelimit=10
	MODIFY_JOB=()
fi

if [ $INTERACTIVE -eq 1 ]; then
	section "7. Interactive jobs (QOS $INTERACTIVE_QOS, time limit $INTERACTIVE_MAX_TIME minutes)"
	# The plugin prints "time limit is set to N minutes" when it reduces the time limit
	salloc --no-shell --immediate=10 --job-name="${JOB_NAME}_interactive" ${ACCOUNT:+--account="$ACCOUNT"} \
		-p "$P_CPU" -n 1 -t 600 >"$STDERR" 2>&1
	if grep -q "time limit is set to $INTERACTIVE_MAX_TIME minutes" "$STDERR"; then
		pass "salloc -t 600 is limited to $INTERACTIVE_MAX_TIME minutes"
	else
		fail "salloc -t 600 is limited to $INTERACTIVE_MAX_TIME minutes"
	fi
	# If the allocation was granted, the job must have the interactive QOS
	JOBID=$(grep -oP 'Granted job allocation \K[0-9]+' "$STDERR" | head -1)
	if [ -n "$JOBID" ]; then
		qos=$(scontrol show job "$JOBID" | grep -oP '(^| )QOS=\K[^ ]+' | head -1)
		if [ "$qos" = "$INTERACTIVE_QOS" ]; then
			pass "salloc without --qos gets QOS $INTERACTIVE_QOS"
		else
			fail "salloc without --qos gets QOS $INTERACTIVE_QOS (got QOS=$qos)"
		fi
	else
		skip "salloc without --qos gets QOS $INTERACTIVE_QOS (no allocation was granted within 10 seconds)"
	fi
	scancel --user="$USER" --name="${JOB_NAME}_interactive" 2>/dev/null
fi

# Show the slurmctld.log lines of the rejected jobs.  Every job rejected by job_submit.lua logs a "BAD:" line
# with job_name=${JOB_NAME}_N, where N is the test number.  If there is no such line, the job was rejected
# by Slurm itself before or after job_submit.lua (or with a job name given by the test, such as MAINT),
# or by a check in job_submit.lua which does not log a BAD: line.
if [ ${#REJECTED[@]} -gt 0 ]; then
	section "slurmctld.log lines of the rejected jobs (these BAD: lines are expected)"
	if [ -n "$LOG_OFFSET" ]; then
		# Our own BAD: lines written since this test run started
		tail -c +$((LOG_OFFSET + 1)) "$LOGFILE" | grep "user $USER(.* BAD:" > "$STDERR"
		for test in "${REJECTED[@]}"; do
			IFS='|' read -r n name desc <<< "$test"
			echo "[$n] $desc"
			# Some log lines have text between the job name and BAD:, such as "job_name=X for 2 nodes ... BAD:"
			if grep -q "job_name=$name .*BAD:" "$STDERR"; then
				grep "job_name=$name .*BAD:" "$STDERR" | sed "s/.*job_name=$name /      | /"
			else
				echo "      | (no BAD: line with job_name=$name: rejected by Slurm itself, or the check does not log BAD:)"
			fi
		done
	else
		echo "Cannot read the slurmctld log file ${LOGFILE:-(unknown)}, on the slurmctld server you may run:"
		echo "  grep -E 'job_name=(${JOB_NAME}_[0-9]+|MAINT) .*BAD:' $LOGFILE"
		echo "The number N in job_name=${JOB_NAME}_N is the test number [N] above."
		echo "These BAD: lines are expected for the tests where a job was rejected:"
		for test in "${REJECTED[@]}"; do
			IFS='|' read -r n name desc <<< "$test"
			echo "  [$n] job_name=$name: $desc"
		done
	fi
fi

echo
echo "Summary: $NPASS passed, $NFAIL failed, $NSKIP skipped, $NWARN warnings"
[ $NFAIL -eq 0 ]
